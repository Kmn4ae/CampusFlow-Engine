-- Step 6-2A: public (masked) settlement snapshots (20261224_settlement_public_view.sql).
--   1. The table: no direct writes for signed-in users, nothing for anon, constraints, one withdrawal and nothing else,
--      never deleted
--   2. publish_settlement_snapshot: who may (active 총무 / 학회장 / 부학회장 of that year), no session, every argument rule
--   3. Year states: open and closed publish, pending does not, a requested close (the 6-1 freeze) does not stop it
--   4. The masked content: exact numbers and rows for the whole year, a month, one day and an empty stretch; the order and
--      balances are those of engine/settlement_export.py (public mode); excluded rows and org isolation
--   5. PII sweep: names, memos, evidence paths and ids never appear in what anon receives
--   6. get_public_settlement: anon and authenticated read; wrong / null / malformed / withdrawn / expired slug all give NULL
--   7. revoke_settlement_snapshot: who may, once, at once
--   8. Who reads the table; the audit log
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261224:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql -f ../migrations/20261218_event_fees.sql -f ../migrations/20261219_refund_engine.sql \
--        -f ../migrations/20261220_pre_step6_hardening.sql -f ../migrations/20261221_rls_initplan_and_indexes.sql \
--        -f ../migrations/20261222_bank_import_order.sql -f ../migrations/20261223_fiscal_year_close_and_handover.sql \
--        -f ../migrations/20261224_settlement_public_view.sql -f public_settlement_test.sql
-- Fixture: dept-a 2025 closed (8 = 학회장), 2026 open (1 학회장, 2 총무, 3 부학회장, 9 임시 (can_confirm), 10 서기 (no flag)),
-- 2027 pending (6 총무); dept-b 2026 open (4 학회장, 5 총무, 7 부학회장); dept-c 2026 open (5 총무) with a requested close.
-- The ledger rows are inserted directly (as the owner): this file tests what a snapshot makes of approved rows.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 11) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C');
select private.seed_default_categories(id) from public.organizations;
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf);
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select id, r.name, r.ord, false, false, r.cf
from public.organizations, (values ('임시', 4, true), ('서기', 5, false)) r(name, ord, cf)
where slug = 'dept-a';
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at, cabinet_name)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end, case when y.year = 2026 then '제12대 다온' else '' end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-a' or y.year = 2026;

create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user int) returns void
language sql as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, y.id, r.id, pg_temp.u(p_user), 'operator'
    from public.organizations o
    join public.fiscal_years y on y.org_id = o.id and y.year = p_year
    join public.org_roles r on r.org_id = o.id and r.name = p_role
    where o.slug = p_slug;
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2026, '임시', 9),
       pg_temp.add_member('dept-a', 2026, '서기', 10), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-a', 2025, '학회장', 8),
       pg_temp.add_member('dept-b', 2026, '학회장', 4), pg_temp.add_member('dept-b', 2026, '총무', 5),
       pg_temp.add_member('dept-b', 2026, '부학회장', 7), pg_temp.add_member('dept-c', 2026, '총무', 5);
update public.memberships set created_at = '2026-01-01';

create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;
create function pg_temp.no_session() returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', '', true);
    set local role authenticated;
end $$;
create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id
   where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
create function pg_temp.fails(p_sql text, p_like text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        if (sqlstate || ': ' || sqlerrm) not like p_like then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_like;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_like;
end $$;

-- A ledger row, inserted directly as the owner. Category 'carryover' = the opening balance.
create function pg_temp.ins(p_slug text, p_year int, p_kind text, p_cat text, p_on date, p_amount bigint,
                            p_summary text, p_cp text, p_memo text, p_event text default null,
                            p_status text default 'approved', p_correction boolean default false,
                            p_action text default 'record', p_replaces bigint default null,
                            p_evidence text default '') returns bigint
language sql as $$
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, counterparty,
                                     memo, event_id, status, action, replaces_id, prior_year_correction, author_id,
                                     evidence_path, submitted_at)
    select y.org_id, y.id, p_kind,
           (select c.id from public.categories c where c.org_id = y.org_id and c.name = p_cat and c.kind = p_kind),
           p_on, p_amount, p_summary, p_cp, p_memo,
           (select e.id from public.events e where e.fiscal_year_id = y.id and e.name = p_event),
           p_status, p_action, p_replaces, p_correction, pg_temp.u(2), p_evidence, now()
    from public.fiscal_years y join public.organizations o on o.id = y.org_id
    where o.slug = p_slug and y.year = p_year
    returning id
$$;

insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, 'MT' from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);
-- dept-a 2026. Same-day rows: the expense has the lowest id on purpose (income must still come first).
--   a expense 식비 40,000 03-02 (MT, memo, evidence)   b income 학생회비 30,000 03-02   c income 지원금 100,000 03-02
--   d expense 환불 20,000 04-01                         e income 행사 참가비 10,000 04-05 (MT)
--   f expense 식비 7,000 dated 2025-12-20 = 전년도 정정  g expense 식비 1,500 05-01 = approved revision of a replaced row
--   carryover 500,000
select pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-03-02', 40000, '회식', '식당', '비밀메모-A', 'MT',
                   p_evidence => '00000000-0000-0000-0000-000000000002/evidence/secret-receipt.jpg');
select pg_temp.ins('dept-a', 2026, 'income', '학생회비', '2026-03-02', 30000, '홍길동 학생회비', '홍길동', '비밀메모-B');
select pg_temp.ins('dept-a', 2026, 'income', '학교·학과 지원금', '2026-03-02', 100000, '지원금', '학교', '');
select pg_temp.ins('dept-a', 2026, 'expense', '환불', '2026-04-01', 20000, '김철수 환불', '김철수', '비밀메모-D');
select pg_temp.ins('dept-a', 2026, 'income', '행사 참가비', '2026-04-05', 10000, '이영희 MT', '이영희', '', 'MT');
select pg_temp.ins('dept-a', 2026, 'expense', '식비', '2025-12-20', 7000, '정정 건', '문구점', '', p_correction => true);
select pg_temp.ins('dept-a', 2026, 'carryover', null, '2026-01-01', 500000, '이월', '', '');
do $$
declare
    orig bigint;
begin
    orig := pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-05-01', 1200, '원본 행', '업체', '', p_status => 'replaced');
    perform pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-05-01', 1500, '수정본 행', '업체', '', p_replaces => orig);
    -- never in a snapshot: not approved, or taken back
    perform pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-06-01', 99999, '임시저장 행', '아무개', '', p_status => 'draft');
    perform pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-06-02', 88888, '승인대기 행', '아무개', '', p_status => 'approving');
    perform pg_temp.ins('dept-a', 2026, 'income', '후원·기타', '2026-06-03', 77777, '취소 행', '아무개', '', p_status => 'cancelled');
    orig := pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-06-04', 5000, '취소된 원본', '아무개', '', p_status => 'voided');
    perform pg_temp.ins('dept-a', 2026, 'expense', '식비', '2026-06-04', 5000, '취소 요청 행', '아무개', '', p_action => 'void', p_replaces => orig);
end $$;
-- other years and organizations
select pg_temp.ins('dept-a', 2025, 'income', '학교·학과 지원금', '2025-05-05', 20000, '2025 지원', '교무처', '');
select pg_temp.ins('dept-b', 2026, 'expense', '식비', '2026-03-02', 1111, '다른 학과 지출', '다른 학과 식당', '다른 학과 메모');
select pg_temp.ins('dept-c', 2026, 'income', '학교·학과 지원금', '2026-03-02', 3000, '학과 C 지원', '학교', '');

create table pg_temp.snaps (name text primary key, id uuid, slug text);
create function pg_temp.publish(p_name text, p_user int, p_slug text, p_year int, p_from date, p_to date,
                                p_title text default '2026 결산', p_exp timestamptz default null) returns jsonb
language plpgsql as $$
declare r jsonb;
begin
    perform pg_temp.as_user(p_user);
    r := public.publish_settlement_snapshot(pg_temp.year_id(p_slug, p_year), p_from, p_to, p_title, p_exp);
    reset role;
    insert into pg_temp.snaps values (p_name, (r->>'id')::uuid, r->>'share_slug');
    return r;
end $$;
create function pg_temp.slug(p_name text) returns text language sql security definer as
$$ select slug from pg_temp.snaps where name = p_name $$;
create function pg_temp.sid(p_name text) returns uuid language sql security definer as
$$ select id from pg_temp.snaps where name = p_name $$;
create function pg_temp.pub(p_slug text) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    reset role;
    set local role anon;
    r := public.get_public_settlement(p_slug);
    reset role;
    return r;
end $$;

-- 2 + 4. The whole year, published by 총무: also the baseline for the content checks below
do $$
declare
    r jsonb;
    p jsonb;
begin
    r := pg_temp.publish('full', 2, 'dept-a', 2026, '2026-01-01', '2026-12-31');
    perform pg_temp.check(r ? 'id' and r ? 'share_slug' and r ? 'published_at' and r ? 'expires_at'
                          and (select count(*) from jsonb_object_keys(r)) = 4, 'the answer is id, share_slug, published_at, expires_at');
    perform pg_temp.check(r->>'share_slug' ~ '^[0-9a-f]{32}$', 'a 32 hex slug');
    perform pg_temp.check(r->'expires_at' = 'null'::jsonb, 'no expiry by default');
    p := pg_temp.pub(r->>'share_slug');
    perform pg_temp.check(p->>'title' = '2026 결산' and p->>'period_starts_on' = '2026-01-01' and p->>'period_ends_on' = '2026-12-31',
                          'title and period');
    perform pg_temp.check(p->'ledger' = '[
      {"no": 1, "date": "2025-12-20", "kind": "expense", "prior_year_correction": true, "category": "식비", "event": "",
       "counterparty": "문구점", "summary": "정정 건", "income": 0, "expense": 7000, "balance": 493000},
      {"no": 2, "date": "2026-03-02", "kind": "income", "prior_year_correction": false, "category": "학생회비", "event": "",
       "counterparty": "", "summary": "학생회비", "income": 30000, "expense": 0, "balance": 523000},
      {"no": 3, "date": "2026-03-02", "kind": "income", "prior_year_correction": false, "category": "학교·학과 지원금", "event": "",
       "counterparty": "", "summary": "지원금", "income": 100000, "expense": 0, "balance": 623000},
      {"no": 4, "date": "2026-03-02", "kind": "expense", "prior_year_correction": false, "category": "식비", "event": "MT",
       "counterparty": "식당", "summary": "회식", "income": 0, "expense": 40000, "balance": 583000},
      {"no": 5, "date": "2026-04-01", "kind": "expense", "prior_year_correction": false, "category": "환불", "event": "",
       "counterparty": "", "summary": "환불", "income": 0, "expense": 20000, "balance": 563000},
      {"no": 6, "date": "2026-04-05", "kind": "income", "prior_year_correction": false, "category": "행사 참가비", "event": "MT",
       "counterparty": "", "summary": "행사 참가비", "income": 10000, "expense": 0, "balance": 573000},
      {"no": 7, "date": "2026-05-01", "kind": "expense", "prior_year_correction": false, "category": "식비", "event": "",
       "counterparty": "업체", "summary": "수정본 행", "income": 0, "expense": 1500, "balance": 571500}
    ]'::jsonb, 'whole year: same-day income first, 전년도 정정 on the first day, student money masked, the revision counted and its replaced original not, balances run on');
    perform pg_temp.check(p->'summary' = '{
      "org_name": "학과 A", "year": 2026, "cabinet_name": "제12대 다온",
      "period_starts_on": "2026-01-01", "period_ends_on": "2026-12-31",
      "opening_balance": 500000, "period_income": 140000, "period_expense": 68500, "closing_balance": 571500,
      "categories": [
        {"kind": "income", "name": "학교·학과 지원금", "count": 1, "total": 100000},
        {"kind": "income", "name": "학생회비", "count": 1, "total": 30000},
        {"kind": "income", "name": "행사 참가비", "count": 1, "total": 10000},
        {"kind": "expense", "name": "식비", "count": 3, "total": 48500},
        {"kind": "expense", "name": "환불", "count": 1, "total": 20000}],
      "events": [{"name": "MT", "income": 10000, "expense": 40000, "net": -30000, "count": 2}]
    }'::jsonb, 'whole year summary: totals, categories (income first, largest first), events');
    perform pg_temp.check((p->'summary'->>'opening_balance')::bigint + (p->'summary'->>'period_income')::bigint
                          - (p->'summary'->>'period_expense')::bigint = (p->'summary'->>'closing_balance')::bigint,
                          'opening + income - expense = closing');
    perform pg_temp.check(not (p ? 'id') and not (p ? 'org_id') and not (p ? 'published_by') and not (p ? 'share_slug'),
                          'the public answer carries no internal key');
end $$;

-- 4. A month, one day, an empty stretch
do $$
declare
    p jsonb;
begin
    perform pg_temp.publish('march', 1, 'dept-a', 2026, '2026-03-01', '2026-03-31', '3월');
    p := pg_temp.pub(pg_temp.slug('march'));
    perform pg_temp.check((select jsonb_agg(x->'balance' order by (x->>'no')::int) from jsonb_array_elements(p->'ledger') x)
                          = '[523000, 623000, 583000]'::jsonb, 'March: three rows, balances from the opening balance of 493,000');
    perform pg_temp.check((p->'summary'->>'opening_balance')::bigint = 493000 and (p->'summary'->>'period_income')::bigint = 130000
                          and (p->'summary'->>'period_expense')::bigint = 40000 and (p->'summary'->>'closing_balance')::bigint = 583000,
                          'March numbers (the correction is in the opening balance: it counts as of January 1)');
    perform pg_temp.check(p->'summary'->'events' = '[{"name": "MT", "income": 0, "expense": 40000, "net": -40000, "count": 1}]'::jsonb,
                          'March events');

    perform pg_temp.publish('jan1', 1, 'dept-a', 2026, '2026-01-01', '2026-01-01', '1월 1일');
    p := pg_temp.pub(pg_temp.slug('jan1'));
    perform pg_temp.check(jsonb_array_length(p->'ledger') = 1 and p->'ledger'->0->>'summary' = '정정 건'
                          and (p->'summary'->>'opening_balance')::bigint = 500000 and (p->'summary'->>'closing_balance')::bigint = 493000,
                          'the correction belongs to January 1, once');

    perform pg_temp.publish('empty', 3, 'dept-a', 2026, '2026-01-02', '2026-02-28', '조용한 달');
    p := pg_temp.pub(pg_temp.slug('empty'));
    perform pg_temp.check(p->'ledger' = '[]'::jsonb and p->'summary'->'categories' = '[]'::jsonb and p->'summary'->'events' = '[]'::jsonb
                          and (p->'summary'->>'opening_balance')::bigint = 493000 and (p->'summary'->>'closing_balance')::bigint = 493000,
                          'no rows: empty lists, the balance carried through');

    perform pg_temp.publish('closed-year', 8, 'dept-a', 2025, '2025-01-01', '2025-12-31', '2025 결산');
    p := pg_temp.pub(pg_temp.slug('closed-year'));
    perform pg_temp.check((p->'summary'->>'closing_balance')::bigint = 20000 and p->'ledger'->0->>'counterparty' = ''
                          and jsonb_array_length(p->'ledger') = 1, 'a closed year can be published (no carryover: opening 0)');
end $$;

-- 5. PII sweep over every public answer so far (names, memos, the evidence path, ids)
do $$
declare
    s record;
    t text;
    bad text;
begin
    for s in select * from pg_temp.snaps loop
        t := pg_temp.pub(s.slug)::text;
        foreach bad in array array['홍길동', '김철수', '이영희', '비밀메모', 'secret-receipt', 'evidence', '00000000-0000',
                                   '임시저장', '승인대기', '취소 행', '취소된 원본', '취소 요청 행', '원본 행', '다른 학과', '학과 C 지원',
                                   'memo', 'author', 'transaction_id', 'org_id', 'user']
        loop
            -- 'summary' of a student row is the category name, so even '학생회비 납부' style text is only the category
            perform pg_temp.check(position(bad in t) = 0, format('snapshot %s leaks "%s"', s.name, bad));
        end loop;
    end loop;
    perform pg_temp.check(position('학생회비' in pg_temp.pub(pg_temp.slug('full'))::text) > 0, 'sweep control: the category name is there');
end $$;

-- 1. The table. Signed-in users cannot write it, anon cannot even read it
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    sid uuid := pg_temp.sid('full');
begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format($f$insert into public.public_settlement_snapshots (org_id, fiscal_year_id, share_slug, title, period_starts_on,
        period_ends_on, published_by, summary_json, masked_ledger_json)
        select org_id, id, 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 't', '2026-01-01', '2026-01-02', %L, '{}', '[]'
        from public.fiscal_years where id = %s$f$, pg_temp.u(2), y), '42501%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set title = ''x'' where id = %L', sid), '42501%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set revoked_at = now(), revoked_by = %L where id = %L',
                                 pg_temp.u(2), sid), '42501%');
    perform pg_temp.fails(format('delete from public.public_settlement_snapshots where id = %L', sid), '42501%');
    perform pg_temp.fails('truncate public.public_settlement_snapshots', '42501%');
    reset role;
    set local role anon;
    perform pg_temp.fails('select count(*) from public.public_settlement_snapshots', '42501%');
    perform pg_temp.fails('select count(*) from public.audit_log', '42501%');
    reset role;
end $$;
-- constraints and the guard, as the owner (the triggers apply to everyone)
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    sid uuid := pg_temp.sid('march');
    ins text := format($f$insert into public.public_settlement_snapshots (org_id, fiscal_year_id, share_slug, title, period_starts_on,
        period_ends_on, published_by, expires_at, revoked_at, revoked_by, summary_json, masked_ledger_json)
        select org_id, id, %%s, %%s, %%s, %%s, %L, %%s, %%s, %%s, %%s, %%s from public.fiscal_years where id = %s$f$, pg_temp.u(2), y);
begin
    reset role;
    perform pg_temp.fails(format(ins, '''short''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''   ''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', quote_literal(repeat('가', 101)), '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-02-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', '''2026-06-01''', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-01-01''', '''2026-01-02''', '''2000-01-01''', 'null', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''[]''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''{}'''), '23514%');
    perform pg_temp.fails(format(ins, '''bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb''', '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'now()', 'null', '''{}''', '''[]'''), '23514%');
    perform pg_temp.fails(format(ins, quote_literal(pg_temp.slug('march')), '''t''', '''2026-01-01''', '''2026-01-02''', 'null', 'null', 'null', '''{}''', '''[]'''), '23505%');
    -- the guard: only the single withdrawal may change the row
    perform pg_temp.fails(format('update public.public_settlement_snapshots set title = ''x'' where id = %L', sid), '%수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set masked_ledger_json = ''[]'' where id = %L', sid), '%수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set expires_at = now() + interval ''1 day'' where id = %L', sid), '%수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set revoked_at = now() where id = %L', sid), '%수정할 수 없습니다%'); -- half a withdrawal (the guard answers before the check)
    perform pg_temp.fails(format('update public.public_settlement_snapshots set revoked_at = now(), revoked_by = %L, title = ''x'' where id = %L',
                                 pg_temp.u(2), sid), '%수정할 수 없습니다%');
    perform pg_temp.fails(format('delete from public.public_settlement_snapshots where id = %L', sid), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.public_settlement_snapshots', '%수정하거나 삭제할 수 없습니다%');
end $$;

-- 2. Permissions of publish
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    pending bigint := pg_temp.year_id('dept-a', 2027);
    call text := 'select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', ''제목'')';
    n int;
begin
    -- the three seats may (1 학회장, 2 총무, 3 부학회장 did above); a seat that is not one of them, another year, another
    -- organization, no membership, no session may not
    foreach n in array array[10, 6, 8, 4, 5, 11] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format(call, y), 'P0001: 결산 공개는 총무·학회장·부학회장만 할 수 있습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format(call, y), 'P0001: 결산 공개는 총무·학회장·부학회장만 할 수 있습니다');
    -- a year that does not exist is the same refusal
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(call, 999999), 'P0001: 결산 공개는 총무·학회장·부학회장만 할 수 있습니다');
    -- a role with a flag works wherever it is (임시 = can_confirm); an officer who has left does not
    reset role;
    perform pg_temp.publish('temp-role', 9, 'dept-a', 2026, '2026-01-01', '2026-12-31', '임시 역할');
    update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '테스트'
    where user_id = pg_temp.u(3) and fiscal_year_id = y;
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format(call, y), 'P0001: 결산 공개는 총무·학회장·부학회장만 할 수 있습니다');
    reset role;
    update public.memberships set status = 'active', revoked_at = null, revoked_reason = ''
    where user_id = pg_temp.u(3) and fiscal_year_id = y;
    -- an officer of the year that has not opened cannot publish it (2027 총무 = 6)
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format(call, pending), 'P0001: 열려 있거나 마감된 연도만 결산을 공개할 수 있습니다');
    reset role;
end $$;

-- 2. Arguments
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    b int := (select count(*) from public.public_settlement_snapshots);
begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, null, ''2026-12-31'', ''t'')', y), 'P0001: 기간의 시작일이%');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', null, ''t'')', y), 'P0001: 기간의 시작일이%');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-05-02'', ''2026-05-01'', ''t'')', y), 'P0001: 기간의 시작일이%');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2025-12-31'', ''2026-12-31'', ''t'')', y), 'P0001: 결산 기간은 회계연도 안이어야 합니다');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2027-01-01'', ''t'')', y), 'P0001: 결산 기간은 회계연도 안이어야 합니다');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', null)', y), 'P0001: 제목은 1~100자로 적어 주세요');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', ''   '')', y), 'P0001: 제목은 1~100자로 적어 주세요');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', %L)', y, repeat('가', 101)),
                          'P0001: 제목은 1~100자로 적어 주세요');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', ''t'', now())', y),
                          'P0001: 공개 기한은 지금보다 뒤여야 합니다');
    perform pg_temp.fails(format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', ''t'', now() - interval ''1 day'')', y),
                          'P0001: 공개 기한은 지금보다 뒤여야 합니다');
    reset role;
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots) = b, 'a refused publish leaves nothing behind');
    -- the limits themselves are fine: a 100 character title (trimmed), a one-day period at the very end of the year, an expiry
    perform pg_temp.publish('edge', 2, 'dept-a', 2026, '2026-12-31', '2026-12-31', '  ' || repeat('가', 100) || '  ', now() + interval '1 day');
    perform pg_temp.check((select length(title) from public.public_settlement_snapshots where id = pg_temp.sid('edge')) = 100, 'title is trimmed');
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('edge'))->>'expires_at' is not null, 'the expiry is part of the public answer');
end $$;

-- 3. A requested close freezes the writes of the year, not the publishing (dept-c)
do $$
declare
    yc bigint := pg_temp.year_id('dept-c', 2026);
    p jsonb;
begin
    reset role;
    perform pg_temp.as_user(5);
    perform pg_temp.check(private.can_write_year(yc), 'before the request: the year is writable');
    reset role;
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 3000, 0, 0, 0, pg_temp.u(5) from public.fiscal_years where id = yc;
    perform pg_temp.as_user(5);
    perform pg_temp.check(not private.can_write_year(yc), 'with a requested close the year is frozen');
    reset role;
    perform pg_temp.publish('frozen', 5, 'dept-c', 2026, '2026-01-01', '2026-12-31', '마감 요청 중');
    p := pg_temp.pub(pg_temp.slug('frozen'));
    perform pg_temp.check((p->'summary'->>'closing_balance')::bigint = 3000 and p->'summary'->>'org_name' = '학과 C',
                          'publishing works while the close is requested (it writes no ledger row)');
end $$;

-- 6. get_public_settlement: anon and authenticated read; every miss is NULL
do $$
declare
    slug text := pg_temp.slug('full');
begin
    perform pg_temp.check(pg_temp.pub(slug) is not null, 'anon reads a live slug');
    perform pg_temp.as_user(8);
    perform pg_temp.check(public.get_public_settlement(slug) = pg_temp.pub(slug), 'a signed-in user gets the same answer');
    reset role;
    perform pg_temp.check(pg_temp.pub(repeat('0', 32)) is null, 'unknown slug: NULL');
    perform pg_temp.check(pg_temp.pub(null) is null, 'NULL slug: NULL');
    perform pg_temp.check(pg_temp.pub('') is null and pg_temp.pub('%') is null and pg_temp.pub(upper(slug)) is null
                          and pg_temp.pub(slug || 'x') is null and pg_temp.pub(' ' || slug) is null, 'malformed slugs: NULL');
    perform pg_temp.check(pg_temp.pub(substr(slug, 1, 31)) is null, 'a prefix of a slug finds nothing');
    -- an expired snapshot (inserted old: the table allows an expiry that is after the publishing time)
    insert into public.public_settlement_snapshots (org_id, fiscal_year_id, share_slug, title, period_starts_on, period_ends_on,
                                                    published_by, published_at, expires_at, summary_json, masked_ledger_json)
    select org_id, id, repeat('e', 32), '지난 공개', '2026-01-01', '2026-01-02', pg_temp.u(2), now() - interval '2 days',
           now() - interval '1 day', '{"x": 1}', '[]'
    from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.check(pg_temp.pub(repeat('e', 32)) is null, 'expired: NULL');
    -- and one that is still within its time
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('edge')) is not null, 'not yet expired: readable');
end $$;

-- 7. Withdrawal
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    sid uuid;
    call text := 'select public.revoke_settlement_snapshot(%L)';
    n int;
    msg text := 'P0001: 이 공개 결산을 폐기할 권한이 없습니다';
begin
    perform pg_temp.publish('to-revoke', 1, 'dept-a', 2026, '2026-01-01', '2026-12-31', '폐기할 것');
    sid := pg_temp.sid('to-revoke');
    -- outsiders, other years, other organizations, a seat without a flag that did not publish, no session, an unknown id
    foreach n in array array[10, 6, 8, 4, 11] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format(call, sid), msg);
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format(call, sid), msg);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(call, gen_random_uuid()), msg);
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('to-revoke')) is not null, 'refused withdrawals leave it live');

    -- a 총무 who has left cannot withdraw
    reset role;
    update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '테스트'
    where user_id = pg_temp.u(2) and fiscal_year_id = y;
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(call, sid), msg);
    reset role;
    update public.memberships set status = 'active', revoked_at = null, revoked_reason = ''
    where user_id = pg_temp.u(2) and fiscal_year_id = y;

    -- the publisher keeps the right while still an active member, even if the seat's flag is gone (임시 lost can_confirm)
    update public.org_roles set can_confirm = false where name = '임시';
    perform pg_temp.as_user(9);
    perform pg_temp.fails('select public.publish_settlement_snapshot(' || y || ', ''2026-01-01'', ''2026-12-31'', ''t'')',
                          'P0001: 결산 공개는 총무·학회장·부학회장만 할 수 있습니다');
    perform public.revoke_settlement_snapshot(pg_temp.sid('temp-role'));
    reset role;
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('temp-role')) is null, 'the publisher withdrew: gone at once');

    -- a seat holder who did not publish (부학회장 3) withdraws; at once, and the row stays as history
    perform pg_temp.as_user(3);
    perform public.revoke_settlement_snapshot(sid);
    reset role;
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('to-revoke')) is null, 'withdrawn: NULL at once');
    perform pg_temp.check((select revoked_by = pg_temp.u(3) and revoked_at is not null from public.public_settlement_snapshots where id = sid),
                          'who and when are kept');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format(call, sid), 'P0001: 이미 폐기된 공개 결산입니다');
    reset role;
    -- the other snapshots are untouched
    perform pg_temp.check(pg_temp.pub(pg_temp.slug('full')) is not null, 'one withdrawal does not touch the others');
end $$;

-- 8. Who reads the table
do $$
declare
    y26 bigint := pg_temp.year_id('dept-a', 2026);
    y25 bigint := pg_temp.year_id('dept-a', 2025);
    n int;
begin
    -- officers of 2026 read 2026 and earlier years; a 2027 officer reads both; 2025's officer reads only 2025; other organizations nothing
    perform pg_temp.as_user(10);
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots where fiscal_year_id = y26) = 8
                          and (select count(*) from public.public_settlement_snapshots where fiscal_year_id = y25) = 1,
                          'an officer of 2026 (even without a seat) reads the 2026 and 2025 snapshots');
    perform pg_temp.as_user(6);
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots where fiscal_year_id in (y26, y25)) = 9,
                          'an officer of the next year reads the earlier years');
    perform pg_temp.as_user(8);
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots) = 1
                          and (select fiscal_year_id from public.public_settlement_snapshots) = y25, '2025 officer: only 2025');
    perform pg_temp.as_user(4);
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots where fiscal_year_id in (y26, y25)) = 0, 'dept-b: none of dept-a');
    perform pg_temp.as_user(11);
    perform pg_temp.check((select count(*) from public.public_settlement_snapshots) = 0, 'no membership: none');
    reset role;
end $$;

-- 8. The audit log: one INSERT per publish, one UPDATE per withdrawal, without the two json bodies
do $$
declare
    sid uuid := pg_temp.sid('to-revoke');
    seq bigint;
begin
    reset role;
    -- a withdrawn snapshot cannot be withdrawn again with other values, nor brought back
    perform pg_temp.fails(format('update public.public_settlement_snapshots set revoked_at = now(), revoked_by = %L where id = %L', pg_temp.u(2), sid),
                          '%수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.public_settlement_snapshots set revoked_at = null, revoked_by = null where id = %L', sid),
                          '%수정할 수 없습니다%');
    select s.seq into seq from public.public_settlement_snapshots s where s.id = sid;
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'public_settlement_snapshots' and row_id = seq and op = 'INSERT') = 1
                          and (select count(*) from public.audit_log where table_name = 'public_settlement_snapshots' and row_id = seq and op = 'UPDATE') = 1,
                          'one INSERT and one UPDATE (the withdrawal) are logged');
    perform pg_temp.check(not exists (select 1 from public.audit_log where table_name = 'public_settlement_snapshots'
                                      and (new_row ? 'summary_json' or new_row ? 'masked_ledger_json'
                                           or coalesce(old_row, '{}') ? 'summary_json' or coalesce(old_row, '{}') ? 'masked_ledger_json')),
                          'the logged rows carry no json body');
    perform pg_temp.check((select new_row->>'revoked_by' = pg_temp.u(3)::text and old_row->>'revoked_by' is null
                           from public.audit_log where table_name = 'public_settlement_snapshots' and row_id = seq and op = 'UPDATE'),
                          'the UPDATE shows the withdrawal');
    perform pg_temp.check((select actor = pg_temp.u(1) from public.audit_log where table_name = 'public_settlement_snapshots' and row_id = seq and op = 'INSERT'),
                          'the publisher is the actor');
    -- the log follows the row's read rule
    perform pg_temp.as_user(10);
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'public_settlement_snapshots' and row_id = seq) = 2,
                          'a reader of the year sees the history');
    perform pg_temp.as_user(4);
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'public_settlement_snapshots') = 0, 'another organization sees none of it');
    perform pg_temp.as_user(8);
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'public_settlement_snapshots'
                           and (new_row->>'fiscal_year_id')::bigint = pg_temp.year_id('dept-a', 2026)) = 0,
                          'a 2025 officer does not see the log of a later year');
    reset role;
end $$;

select 'all checks passed' as result;
