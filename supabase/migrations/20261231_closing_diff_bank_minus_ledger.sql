-- The difference in the year-end checks becomes bank minus ledger, the sign the bank reconciliation sheet already uses:
-- + means that the bank holds more than the ledger. Until now it was ledger minus bank.
-- Only one line of private.year_close_checks changes (v_diff). Whether there is a difference, and so whether a note is
-- required, stays as it was.
-- A close request keeps the numbers it was made with, so no record is converted. If one with a difference exists when this
-- runs, it stops: that record would be read with the wrong sign.
-- Run after 20261230. Do not run 20261223 again (the old sign would return). Safe to rerun.
begin;

-- A close request already under way could store the old sign after the check below. So this waits for everyone who has read
-- the table (a request reads it before it computes), and new ones wait for this. After 5 seconds it gives up and changes
-- nothing: run it again.
set local lock_timeout = '5s';
lock table public.fiscal_year_closings in access exclusive mode;

do $$
begin
    if pg_catalog.pg_get_functiondef('private.year_close_checks(bigint)'::regprocedure) like '%v_balance - v_bank_end%'
       and exists (select 1 from public.fiscal_year_closings where balance_diff_krw <> 0) then
        raise exception '차액이 있는 마감 기록이 이미 있습니다. 장부 − 은행으로 저장된 기록이므로 먼저 확인해 주세요';
    end if;
end;
$$;

create or replace function private.year_close_checks(p_year bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    y public.fiscal_years;
    v_balance bigint;
    v_open integer;
    v_requests integer;
    v_missing integer;
    v_dup integer;
    v_unlinked integer;
    v_bank_rows integer;
    v_bank_end bigint;
    v_diff bigint;
begin
    select * into y from public.fiscal_years where id = p_year;
    if not found then
        raise exception '연도를 찾을 수 없습니다';
    end if;

    select coalesce(sum(case when t.kind = 'expense' then -t.amount else t.amount end), 0) into v_balance
    from public.transactions t
    where t.fiscal_year_id = p_year and t.status = 'approved' and t.action = 'record';

    -- CHK-01: draft/rejected of someone who left cannot be cleared by anyone, so they do not block
    select count(*) into v_open
    from public.transactions t
    where t.fiscal_year_id = p_year
      and t.status in ('draft', 'confirming', 'approving', 'rejected')
      and (t.status in ('confirming', 'approving')
           or exists (select 1 from public.memberships m
                      where m.fiscal_year_id = p_year and m.user_id = t.author_id and m.status = 'active'));
    -- CHK-02
    select count(*) into v_requests
    from public.change_requests r
    where r.fiscal_year_id = p_year and r.status in ('confirming', 'approving');
    -- CHK-03
    select count(*) into v_missing
    from public.transactions t
    where t.fiscal_year_id = p_year and t.status = 'approved' and t.action = 'record' and t.kind = 'expense'
      and t.evidence_path = ''
      and not exists (select 1 from public.transaction_evidences e where e.transaction_id = t.id);
    -- CHK-04: drafts and rejections are hard blocks (or abandoned), cancelled and replaced rows do not count
    select count(*) into v_dup
    from public.transactions t
    where t.fiscal_year_id = p_year and t.duplicate_suspect and t.status in ('confirming', 'approving', 'approved');
    select count(*) into v_unlinked
    from public.bank_rows b
    where b.org_id = y.org_id and b.transaction_id is null
      and (b.occurred_at at time zone 'Asia/Seoul')::date between y.starts_on and y.ends_on;
    -- CHK-05: the balance at the end of the year = the last bank row up to that day.
    -- Rows of one second imported before 20261222 got ids by amount, not file order, so the end of the second is read from
    -- the balance chain: the row no other row of that second follows (a follower's balance - in + out is this balance).
    -- shortcut: a same-second +X / -X loop has no chain end; it falls back to `id desc` (right for files imported since
    -- 20261222). Upgrade: backfill a reliable order for the old rows.
    select count(*) into v_bank_rows
    from public.bank_rows b
    where b.org_id = y.org_id and (b.occurred_at at time zone 'Asia/Seoul')::date <= y.ends_on;
    if v_bank_rows > 0 then
        select b.balance into v_bank_end
        from public.bank_rows b
        where b.org_id = y.org_id and (b.occurred_at at time zone 'Asia/Seoul')::date <= y.ends_on
        order by b.occurred_at desc,
                 (not exists (select 1 from public.bank_rows f
                              where f.org_id = b.org_id and f.occurred_at = b.occurred_at and f.id <> b.id
                                and f.balance - f.in_amount + f.out_amount = b.balance)) desc,
                 b.id desc
        limit 1;
        v_diff := v_bank_end - v_balance; -- + means that the bank holds more than the ledger
    end if;

    return jsonb_build_object(
        'year_id', p_year,
        'closing_balance_krw', v_balance,
        'chk01_open_transactions', v_open,
        'chk02_open_requests', v_requests,
        'chk06_balance_ok', v_balance between 0 and 100000000,
        'chk03_missing_evidence', v_missing,
        'chk04_duplicate_suspects', v_dup,
        'chk04_unlinked_bank_rows', v_unlinked,
        'bank_row_count', v_bank_rows,
        'bank_ending_balance_krw', v_bank_end,
        'balance_diff_krw', v_diff,
        'blocked', v_open > 0 or v_requests > 0 or v_balance not between 0 and 100000000,
        'note_required', v_missing + v_dup + v_unlinked > 0 or coalesce(v_diff, 0) <> 0);
end;
$$;
revoke all on function private.year_close_checks(bigint) from public, anon, authenticated;

commit;
