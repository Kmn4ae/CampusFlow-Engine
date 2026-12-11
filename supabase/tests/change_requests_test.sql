-- Run on a fresh scratch database after the stubs and the three ledger migrations:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f change_requests_test.sql
-- Same fixture as ledger_approval_test.sql:
-- dept-a: 2025 closed, 2026 open (1 학회장, 2 총무, 3 부학회장), 2027 pending (6 incoming).
-- dept-b: first year 2026 open (4 학회장, 5 총무, 7 부학회장). 8 has no membership.
-- dept-c: first year 2026 open, 5 alone as 총무 at first.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 9) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C');
select private.seed_default_categories(id) from public.organizations;
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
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
create function pg_temp.revoke_member(p_user int, p_role text) returns void
language sql as $$
    update public.memberships m set status = 'revoked', revoked_at = now(), revoked_reason = '테스트'
    from public.org_roles r
    where r.id = m.role_id and r.name = p_role and m.user_id = pg_temp.u(p_user) and m.status = 'active';
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-b', 2026, '학회장', 4), pg_temp.add_member('dept-b', 2026, '총무', 5),
       pg_temp.add_member('dept-b', 2026, '부학회장', 7), pg_temp.add_member('dept-c', 2026, '총무', 5);
-- Officers took office at the start of the year (overdue tests move stages days into the past)
update public.memberships set created_at = '2026-01-01';

-- Test helpers. Lookups run as the owner so they work for any caller; as_user switches the JWT subject.
create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;
create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id
   where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.cat(p_slug text, p_kind text, p_name text) returns bigint language sql security definer as
$$ select c.id from public.categories c join public.organizations o on o.id = c.org_id
   where o.slug = p_slug and c.kind = p_kind and c.name = p_name $$;
create function pg_temp.tx(p_id bigint) returns public.transactions language sql security definer as
$$ select * from public.transactions where id = p_id $$;
create function pg_temp.draft(p_slug text, p_kind text, p_amount bigint, p_on date default '2026-03-02',
                              p_replaces bigint default null, p_correction boolean default false)
returns bigint language sql as $$
    select public.save_draft(null, pg_temp.year_id(p_slug, 2026), p_replaces, p_kind,
        case p_kind when 'income' then pg_temp.cat(p_slug, 'income', '학생회비')
                    when 'expense' then pg_temp.cat(p_slug, 'expense', '식비') end,
        p_on, p_amount, '적요', '', '', p_correction);
$$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
create function pg_temp.fails(p_sql text, p_like text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        -- Match on "SQLSTATE: message" so permission errors (42501) pass whatever the server language
        if (sqlstate || ': ' || sqlerrm) not like p_like then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_like;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_like;
end $$;
create function pg_temp.balance(p_slug text) returns bigint language sql security definer as $$
    select coalesce(sum(case when kind = 'expense' then -amount else amount end), 0)
    from public.ledger_entries where fiscal_year_id = pg_temp.year_id(p_slug, 2026)
$$;
create function pg_temp.sign(p_id bigint) returns text language sql as
$$ select public.sign_transaction(p_id, (pg_temp.tx(p_id)).updated_at) $$;
create function pg_temp.reject(p_id bigint, p_reason text) returns void language sql as
$$ select public.reject_transaction(p_id, p_reason, (pg_temp.tx(p_id)).updated_at) $$;
create table pg_temp.ids (name text primary key, id bigint);
create function pg_temp.put(p_name text, p_id bigint) returns bigint language sql security definer as
$$ insert into pg_temp.ids values (p_name, p_id) on conflict (name) do update set id = excluded.id returning id $$;
create function pg_temp.get(p_name text) returns bigint language sql security definer as
$$ select id from pg_temp.ids where name = p_name $$;

create function pg_temp.cr(p_id bigint) returns public.change_requests language sql security definer as
$$ select * from public.change_requests where id = p_id $$;
create function pg_temp.req(p_slug text, p_kind text, p_payload jsonb, p_year int default 2026) returns bigint
language sql as $$ select public.request_change(pg_temp.year_id(p_slug, p_year), p_kind, p_payload) $$;
create function pg_temp.rsign(p_id bigint) returns text language sql as
$$ select public.sign_request(p_id, (pg_temp.cr(p_id)).updated_at) $$;
create function pg_temp.rreject(p_id bigint, p_reason text) returns void language sql as
$$ select public.reject_request(p_id, p_reason, (pg_temp.cr(p_id)).updated_at) $$;
create function pg_temp.event(p_slug text, p_name text) returns bigint language sql security definer as
$$ select e.id from public.events e where e.fiscal_year_id = pg_temp.year_id(p_slug, 2026) and e.name = p_name $$;

-- 0. Shape: old save_draft gone, the balance view carries event_id
do $$ begin
    perform pg_temp.check(to_regprocedure(
        'public.save_draft(bigint,bigint,bigint,text,bigint,date,bigint,text,text,text,boolean)') is null,
        'old 11-argument save_draft left');
    perform pg_temp.check(exists (select 1 from information_schema.columns
        where table_name = 'ledger_entries' and column_name = 'event_id'), 'ledger_entries lacks event_id');
end $$;

-- 1. 부학회장 asks: 총무 confirms, 학회장 approves, then the category exists at the end of its list
do $$
declare v bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.put('r1', pg_temp.req('dept-a', 'category_add', '{"kind": "expense", "name": " 회의비 "}'));
    perform pg_temp.check((pg_temp.cr(v)).status = 'confirming', 'vice request starts at confirm');
    perform pg_temp.as_user(1);
    perform pg_temp.check(public.request_actions(v) = '{}', 'chair has no action before the confirm');
    perform pg_temp.check(not exists (select 1 from public.my_request_inbox(pg_temp.year_id('dept-a', 2026))),
                          'not in the chair inbox before the confirm');
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.request_actions(v) = '{confirm,reject}', 'treasurer confirm buttons');
    perform pg_temp.check((select count(*) from public.my_request_inbox(pg_temp.year_id('dept-a', 2026))) = 1,
                          'request in the treasurer inbox');
    perform pg_temp.check(pg_temp.rsign(v) = 'approving', 'confirm moves on to approval');
    perform pg_temp.check(pg_temp.cat('dept-a', 'expense', '회의비') is null, 'nothing applied before approval');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.rsign(v) = 'approved', 'chair approves');
    perform pg_temp.check((select sort_order from public.categories where id = pg_temp.cat('dept-a', 'expense', '회의비')) = 9,
                          'new category goes last, name trimmed');
    perform pg_temp.check((select count(*) from public.request_signoffs where request_id = v) = 2, 'two sign-offs');
    perform pg_temp.check(exists (select 1 from public.audit_log a where a.table_name = 'categories'
        and a.row_id = pg_temp.cat('dept-a', 'expense', '회의비') and a.actor = pg_temp.u(1)), 'category history');
end $$;

-- 2. Skips: the 학회장's request needs only the 총무; the 총무's only the 학회장
do $$
declare v bigint;
begin
    perform pg_temp.as_user(1);
    v := pg_temp.req('dept-a', 'event_add', '{"name": "MT"}');
    perform pg_temp.check((pg_temp.cr(v)).status = 'confirming', 'chair request at confirm');
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.rsign(v) = 'approved', 'treasurer confirm finishes the chair request');
    perform pg_temp.check(pg_temp.event('dept-a', 'MT') is not null, 'event created in the year');
    v := pg_temp.req('dept-a', 'overdue_days', '{"days": 5}');
    perform pg_temp.check((pg_temp.cr(v)).status = 'approving', 'treasurer request skips confirm');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.rsign(v) = 'approved', 'chair approves the treasurer request');
    perform pg_temp.check((select overdue_days from public.organizations where slug = 'dept-a') = 5, 'overdue_days set');
end $$;

-- 3. Reject needs a reason and ends the request; the author cancels; a stale screen is refused
do $$
declare v bigint; w bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.req('dept-a', 'org_name', '{"name": "새 이름"}');
    w := pg_temp.req('dept-a', 'cabinet_name', '{"name": "제12대"}');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rreject(%s, %L)', v, E' \n\t'), '%반려 사유를 적어 주세요%');
    perform pg_temp.fails(format('select public.sign_request(%s, %L)', v, '2000-01-01'), '%새로고침%');
    perform pg_temp.rreject(v, '이름은 총회에서 정함');
    perform pg_temp.check((pg_temp.cr(v)).status = 'rejected', 'rejected');
    perform pg_temp.check((select name from public.organizations where slug = 'dept-a') = '학과 A', 'name kept');
    perform pg_temp.check(public.request_actions(v) = '{}', 'rejected request has no actions');
    perform pg_temp.fails(format('select public.cancel_request(%s)', w), '%작성자%');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.request_actions(w) = '{cancel}', 'author may cancel');
    perform public.cancel_request(w);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', w), '%차례가 아닙니다%');
end $$;

-- 4. Hide and show a category; a hidden category cannot be used in a transaction
do $$
declare v bigint; c bigint := pg_temp.cat('dept-a', 'expense', '기타');
begin
    perform pg_temp.as_user(3);
    v := pg_temp.req('dept-a', 'category_hide', jsonb_build_object('id', c));
    perform pg_temp.fails(format('select pg_temp.req(%L, %L, %L)', 'dept-a', 'category_show', jsonb_build_object('id', c)),
                          '%이미 보이는 항목입니다%');
    perform pg_temp.as_user(2); perform pg_temp.rsign(v);
    perform pg_temp.as_user(1); perform pg_temp.rsign(v);
    perform pg_temp.check((select hidden from public.categories where id = c), 'category hidden');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format(
        'select public.save_draft(null, %s, null, %L, %s, %L, 1000, %L)',
        pg_temp.year_id('dept-a', 2026), 'expense', c, '2026-03-02', '적요'), '%항목을 고르세요%');
    v := pg_temp.req('dept-a', 'category_show', jsonb_build_object('id', c));
    perform pg_temp.as_user(2); perform pg_temp.rsign(v);
    perform pg_temp.as_user(1); perform pg_temp.rsign(v);
    perform pg_temp.check(not (select hidden from public.categories where id = c), 'category shown again');
end $$;

-- 5. Checked again at approval: the second of two identical requests cannot be approved
do $$
declare v bigint; w bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.req('dept-a', 'event_add', '{"name": "OT"}');
    w := pg_temp.req('dept-a', 'event_add', '{"name": "OT"}');
    perform pg_temp.as_user(2); perform pg_temp.rsign(v); perform pg_temp.rsign(w);
    perform pg_temp.as_user(1); perform pg_temp.rsign(v);
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', w), '%이미 있는 행사입니다%');
    perform pg_temp.check((pg_temp.cr(w)).status = 'approving', 'failed approval left the request waiting');
    perform pg_temp.check((select count(*) from public.request_signoffs where request_id = w) = 1, 'failed sign-off rolled back');
    perform pg_temp.rreject(w, '중복');
    perform pg_temp.as_user(3);
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''event_add'', ''{"name": "OT"}'')', '%이미 있는 행사입니다%');
end $$;

-- 6. Payload checks
do $$ begin
    perform pg_temp.as_user(3);
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''overdue_days'', ''{"days": 15}'')', '%1~14일%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''overdue_days'', ''{"days": 1.5}'')', '%1~14일%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''overdue_days'', ''{"days": "x"}'')', '%1~14일%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''overdue_days'', ''{"days": 5}'')', '%같은 값%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''category_add'', ''{"kind": "carryover", "name": "x"}'')', '%종류%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''category_add'', ''{"kind": "income", "name": "  "}'')', '%1~30자%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''category_add'', ''{"kind": "income", "name": "학생회비"}'')', '%이미 있는 항목%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''category_hide'', ''{"id": "x"}'')', '%항목을 찾을 수 없습니다%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''drop_table'', ''{}'')', '%알 수 없는 변경 요청%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''org_name'', ''{"name": "학과 A"}'')', '%같은 값%');
end $$;

-- 7. Other organizations' targets, unwritable years, and a lone officer are refused
do $$ begin
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select pg_temp.req(%L, %L, %L)', 'dept-b', 'category_hide',
        jsonb_build_object('id', pg_temp.cat('dept-a', 'expense', '식비'))), '%이 조직의 항목을 찾을 수 없습니다%');
    perform pg_temp.fails(format('select pg_temp.req(%L, %L, %L)', 'dept-b', 'event_hide',
        jsonb_build_object('id', pg_temp.event('dept-a', 'MT'))), '%이 연도의 행사를 찾을 수 없습니다%');
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''event_add'', ''{"name": "x"}'')', '%권한이 없습니다%');
    perform pg_temp.check(not exists (select 1 from public.change_requests), 'other org requests invisible');
    perform pg_temp.check(public.request_actions(pg_temp.get('r1')) = '{}', 'no actions on other org request');
    perform pg_temp.fails(format('select public.cancel_request(%s)', pg_temp.get('r1')), '%찾을 수 없습니다%');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''event_add'', ''{"name": "x"}'', 2025)', '%권한이 없습니다%');
    perform pg_temp.as_user(6);
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''event_add'', ''{"name": "x"}'', 2027)', '%권한이 없습니다%');
    perform pg_temp.check(exists (select 1 from public.change_requests), 'next-year officer reads past requests');
    perform pg_temp.check(exists (select 1 from public.request_signoffs), 'and their sign-offs');
    perform pg_temp.as_user(8);
    perform pg_temp.fails('select pg_temp.req(''dept-a'', ''event_add'', ''{"name": "x"}'')', '%권한이 없습니다%');
    perform pg_temp.as_user(5);
    perform pg_temp.fails('select pg_temp.req(''dept-c'', ''event_add'', ''{"name": "x"}'')', '%작성자 외에 확인할 임원이 없습니다%');
end $$;

-- 8. Events on transactions: same year, not hidden, none on carryover; a void copies it
do $$
declare v bigint; w bigint; mt bigint := pg_temp.event('dept-a', 'MT'); b_ev bigint;
begin
    insert into public.events (org_id, fiscal_year_id, name)
    select org_id, id, '체육대회' from public.fiscal_years where id = pg_temp.year_id('dept-b', 2026)
    returning id into b_ev;
    perform pg_temp.as_user(3);
    v := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'),
                           '2026-03-02', 20000, 'MT 장보기', '', '', false, mt);
    perform pg_temp.check((pg_temp.tx(v)).event_id = mt, 'event saved');
    perform pg_temp.fails(format('select public.save_draft(%s, null, null, %L, %s, %L, 1000, %L, %L, %L, false, %s)',
        v, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', '적요', '', '', b_ev), '%이 연도의 행사를 고르세요%');
    perform public.submit_transaction(v);
    perform pg_temp.as_user(2); perform pg_temp.sign(v);
    perform pg_temp.as_user(1); perform pg_temp.sign(v);
    perform pg_temp.check(exists (select 1 from public.ledger_entries where id = v and event_id = mt), 'balance view has event');
    perform pg_temp.as_user(3);
    w := public.request_void(v, '중복 기록');
    perform pg_temp.check((pg_temp.tx(w)).event_id = mt, 'void copies the event');
    perform pg_temp.as_user(5);
    w := public.save_draft(null, pg_temp.year_id('dept-b', 2026), null, 'carryover', null, '2026-01-01', 0, '이월금',
                           '', '', false, b_ev);
    perform pg_temp.check((pg_temp.tx(w)).event_id is null, 'carryover has no event');
    perform pg_temp.as_user(4);
    w := pg_temp.req('dept-b', 'event_hide', jsonb_build_object('id', b_ev));
    perform pg_temp.as_user(5); perform pg_temp.rsign(w);
    perform pg_temp.fails(format('select public.save_draft(null, %s, null, %L, %s, %L, 1000, %L, %L, %L, false, %s)',
        pg_temp.year_id('dept-b', 2026), 'expense', pg_temp.cat('dept-b', 'expense', '식비'), '2026-03-02', '적요', '', '', b_ev),
        '%이 연도의 행사를 고르세요%');
    perform pg_temp.as_user(1);
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'events' and row_id = mt),
                          'event history readable');
end $$;

-- 9. Tables are read-only for signed-in users; requests and sign-offs are never deleted
do $$ begin
    perform pg_temp.as_user(1);
    perform pg_temp.fails('insert into public.events (org_id, fiscal_year_id, name) values (1, 1, ''x'')', '42501%');
    perform pg_temp.fails('update public.change_requests set status = ''approved''', '42501%');
    perform pg_temp.fails('insert into public.request_signoffs (request_id, step, user_id) values (1, ''approve'', auth.uid())', '42501%');
    reset role;
    perform pg_temp.fails('delete from public.request_signoffs', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.change_requests', '%수정하거나 삭제할 수 없습니다%');
end $$;

-- 10. 학회장 also holding the 총무 seat: one confirm by that person finishes, never two signatures
do $$
declare v bigint;
begin
    perform pg_temp.revoke_member(5, '총무');
    perform pg_temp.add_member('dept-b', 2026, '총무', 4);
    perform pg_temp.as_user(7);
    v := pg_temp.req('dept-b', 'event_add', '{"name": "개강총회"}');
    perform pg_temp.as_user(4);
    perform pg_temp.check(pg_temp.rsign(v) = 'approved', 'confirmer who is also the approver finishes in one step');
end $$;

-- 11. Once the year is closed nothing waiting in it can be signed, not even an overdue audit
do $$
declare v bigint; t bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.req('dept-a', 'event_add', '{"name": "종강총회"}');
    t := pg_temp.draft('dept-a', 'expense', 7000);
    perform public.submit_transaction(t);
    perform pg_temp.as_user(2); perform pg_temp.sign(t);
    reset role;
    update public.transactions set stage_entered_at = now() - interval '30 days' where id = t;
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(t) = '{audit,reject}', 'overdue audit open while the year is open');
    reset role;
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.request_actions(v) = '{}', 'no request actions in a closed year');
    perform pg_temp.check(not exists (select 1 from public.my_request_inbox(pg_temp.year_id('dept-a', 2026))),
                          'closed-year request inbox empty');
    perform pg_temp.check(public.allowed_actions(t) = '{}', 'no overdue audit in a closed year');
    perform pg_temp.check(not exists (select 1 from public.my_inbox(pg_temp.year_id('dept-a', 2026))),
                          'closed-year inbox empty');
end $$;

select 'change_requests_test: all checks passed' as result;
