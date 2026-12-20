-- Bank import: rows get their ids in file order. 20261217's insert ... select had no ORDER BY, and its window function
-- (seq) leaves the rows sorted by (time, out, in, balance), so the rows of one second got ids by amount, not by their
-- place in the file. Only the ids of rows imported from now on follow the file: rows already stored keep theirs, so
-- code that needs the order of one second's rows reads it from the balance chain (balance - in + out), not from id.
-- Same signature and grants as before; only the body changes. Apply after 20261221_rls_initplan_and_indexes.sql. Safe to rerun.
begin;

-- Add a statement, oldest row first (the API returns it that way). Any officer of the open year. Refused whole when a
-- row is malformed or the balances do not chain: balance(i) = balance(i-1) - out(i) + in(i), times never going back.
-- Rows already stored are skipped. A file that touches nothing stored and does not continue it (the first balance
-- before is no stored balance, nor the last balance a stored balance before) is refused unless p_allow_gap: a month may
-- be missing. Returns {added, skipped}.
create or replace function public.import_bank_rows(p_org bigint, p_rows jsonb, p_allow_gap boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_line bigint;
    v_added bigint;
    v_n integer;
    v_had boolean;
    v_overlap bigint;
    v_first_ts timestamptz;
    v_first_before bigint;
    v_last_ts timestamptz;
    v_last_bal bigint;
begin
    perform pg_advisory_xact_lock(hashtextextended('campusflow.import_bank_rows:' || p_org, 0));
    if not exists (
        select 1 from public.fiscal_years y
        where y.org_id = p_org and y.status = 'open' and private.can_write_year(y.id)
    ) then
        raise exception '은행 거래내역을 가져올 권한이 없습니다';
    end if;
    if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 5000 then
        raise exception '거래내역은 1~5000건이어야 합니다';
    end if;
    -- Messages name the line, never a value: error text may reach server logs
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(e.r) <> 'object' order by e.n limit 1;
    if found then
        raise exception '%번째 줄이 올바르지 않습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where exists (select 1 from jsonb_object_keys(e.r) k
                  where k not in ('occurred_at', 'type_label', 'counterparty', 'remit_memo',
                                  'out_amount', 'in_amount', 'balance'))
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄에 알 수 없는 항목이 있습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where coalesce(e.r->>'occurred_at', '') !~
              '^20[0-9]{2}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$'
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 거래일시가 올바르지 않습니다', v_line;
    end if;
    -- the pattern allows 02-30; a separate pass, so the cast never sees a malformed string
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where substr(e.r->>'occurred_at', 9, 2)::int > extract(day from
              make_date(substr(e.r->>'occurred_at', 1, 4)::int, substr(e.r->>'occurred_at', 6, 2)::int, 1)
              + interval '1 month - 1 day')::int
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 거래일시가 올바르지 않습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where coalesce(e.r->>'out_amount', '') !~ '^[0-9]{1,12}$'
       or coalesce(e.r->>'in_amount', '') !~ '^[0-9]{1,12}$'
       or coalesce(e.r->>'balance', '') !~ '^[0-9]{1,12}$'
       -- the casts run only for rows whose three numbers already passed the pattern
       or (case when (e.r->>'out_amount') ~ '^[0-9]{1,12}$' and (e.r->>'in_amount') ~ '^[0-9]{1,12}$'
                then ((e.r->>'out_amount')::bigint > 0) = ((e.r->>'in_amount')::bigint > 0) end)
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 금액이 올바르지 않습니다(출금과 입금 중 하나만 0보다 커야 합니다)', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(coalesce(e.r->'type_label', '""')) <> 'string' or char_length(coalesce(e.r->>'type_label', '')) > 30
       or jsonb_typeof(coalesce(e.r->'counterparty', '""')) <> 'string' or char_length(coalesce(e.r->>'counterparty', '')) > 100
       or jsonb_typeof(coalesce(e.r->'remit_memo', '""')) <> 'string' or char_length(coalesce(e.r->>'remit_memo', '')) > 100
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 적요·보낸분·송금메모가 올바르지 않습니다', v_line;
    end if;
    select c.n into v_line from (
        select e.n,
               (e.r->>'balance')::bigint as bal, (e.r->>'in_amount')::bigint as i, (e.r->>'out_amount')::bigint as o,
               (e.r->>'occurred_at')::timestamp as ts,
               lag((e.r->>'balance')::bigint) over (order by e.n) as pbal,
               lag((e.r->>'occurred_at')::timestamp) over (order by e.n) as pts
        from jsonb_array_elements(p_rows) with ordinality e(r, n)) c
    where c.pbal is not null and (c.pbal - c.o + c.i <> c.bal or c.ts < c.pts)
    order by c.n limit 1;
    if found then
        raise exception '%번째 줄에서 잔액이 앞줄과 이어지지 않거나 시간 순서가 아닙니다', v_line;
    end if;

    v_n := jsonb_array_length(p_rows);
    select (r->>'occurred_at')::timestamp at time zone 'Asia/Seoul',
           (r->>'balance')::bigint - (r->>'in_amount')::bigint + (r->>'out_amount')::bigint
      into v_first_ts, v_first_before from jsonb_array_elements(p_rows) with ordinality e(r, n) where e.n = 1;
    select (r->>'occurred_at')::timestamp at time zone 'Asia/Seoul', (r->>'balance')::bigint
      into v_last_ts, v_last_bal from jsonb_array_elements(p_rows) with ordinality e(r, n) where e.n = v_n;
    select exists (select 1 from public.bank_rows where org_id = p_org) into v_had;
    select count(*) into v_overlap
    from jsonb_to_recordset(p_rows) b(occurred_at text, out_amount bigint, in_amount bigint, balance bigint)
    join public.bank_rows s on s.org_id = p_org and s.occurred_at = (b.occurred_at::timestamp at time zone 'Asia/Seoul')
        and s.out_amount = b.out_amount and s.in_amount = b.in_amount and s.balance = b.balance;
    if v_had and v_overlap = 0 and p_allow_gap is not true and not exists (
        select 1 from public.bank_rows s
        where s.org_id = p_org
          and ((s.balance = v_first_before and s.occurred_at <= v_first_ts)
               or (s.balance - s.in_amount + s.out_amount = v_last_bal and s.occurred_at >= v_last_ts))
    ) then
        raise exception '가져온 내역이 이미 있는 내역과 이어지지 않습니다(빠진 기간이 있을 수 있습니다)';
    end if;

    insert into public.bank_rows (org_id, occurred_at, seq, type_label, counterparty, remit_memo,
                                  out_amount, in_amount, balance, imported_by)
    select p_org, b.ts, b.seq, b.type_label, b.counterparty, b.remit_memo, b.o, b.i, b.bal, (select auth.uid())
    from (select (e.r->>'occurred_at')::timestamp at time zone 'Asia/Seoul' as ts,
                 btrim(coalesce(e.r->>'type_label', '')) as type_label,
                 btrim(coalesce(e.r->>'counterparty', '')) as counterparty,
                 btrim(coalesce(e.r->>'remit_memo', '')) as remit_memo,
                 (e.r->>'out_amount')::bigint as o, (e.r->>'in_amount')::bigint as i, (e.r->>'balance')::bigint as bal,
                 row_number() over (partition by (e.r->>'occurred_at')::timestamp, (e.r->>'out_amount')::bigint,
                                    (e.r->>'in_amount')::bigint, (e.r->>'balance')::bigint order by e.n) - 1 as seq,
                 e.n as n
          from jsonb_array_elements(p_rows) with ordinality e(r, n)) b
    -- ids are handed out in the order the rows arrive here; the window above sorts its rows by amount, so without this
    -- the rows of one second would get ids by amount instead of by their place in the file (oldest first)
    order by b.n
    on conflict (org_id, occurred_at, out_amount, in_amount, balance, seq) do nothing;
    get diagnostics v_added = row_count;
    return jsonb_build_object('added', v_added, 'skipped', v_n - v_added);
end;
$$;

revoke all on function public.import_bank_rows(bigint, jsonb, boolean) from public, anon;
grant execute on function public.import_bank_rows(bigint, jsonb, boolean) to authenticated;

commit;
