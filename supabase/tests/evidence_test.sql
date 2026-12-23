-- Run on a fresh scratch database after the stubs and either schema.sql or every ledger migration (run.sh does both).
-- Same fixture as change_requests_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; dept-b 2026 open: 4, 5, 7;
-- 8 has no membership).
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

create function pg_temp.path(n int, f text) returns text language sql immutable as
$$ select pg_temp.u(n)::text || '/evidence/' || f $$;
create function pg_temp.upload(n int, f text) returns void language plpgsql as $$
begin
    perform pg_temp.as_user(n);
    insert into storage.objects (bucket_id, name) values ('receipt-images', pg_temp.path(n, f));
end $$;
create function pg_temp.attach(p_id bigint, p_path text, p_hash text, p_fp text default '', p_total bigint default null,
                               p_allow boolean default false) returns boolean language sql as
$$ select public.attach_evidence(p_id, p_path, p_hash, p_fp, p_total, p_allow) $$;
create function pg_temp.sees(n int, p_name text) returns boolean language plpgsql as $$
declare v boolean;
begin
    perform pg_temp.as_user(n);
    v := exists (select 1 from storage.objects where name = p_name);
    reset role;
    return v;
end $$;

-- 0. Shape: the new columns reach the balance view; the helpers are closed to anon
do $$ begin
    reset role;
    perform pg_temp.check(exists (select 1 from information_schema.columns where table_schema = 'public'
        and table_name = 'ledger_entries' and column_name = 'duplicate_suspect'), 'view carries evidence columns');
    perform pg_temp.check(not has_function_privilege('anon', 'private.can_read_evidence(text)', 'execute')
        and not has_function_privilege('anon', 'private.is_attached_evidence(text)', 'execute')
        and has_function_privilege('authenticated', 'private.can_read_evidence(text)', 'execute')
        and has_function_privilege('authenticated', 'private.is_attached_evidence(text)', 'execute'), 'helper grants');
    perform pg_temp.check(not has_function_privilege('anon', 'public.attach_evidence(bigint, text, text, text, bigint, boolean)', 'execute')
        and not has_function_privilege('anon', 'public.clear_duplicate(bigint, timestamptz)', 'execute'), 'anon cannot attach');
end $$;

-- 1. The 총무 attaches an own file to a draft, removes it (all five columns reset), attaches again and submits
do $$
declare t bigint;
begin
    perform pg_temp.upload(2, 'a.jpg');
    perform pg_temp.as_user(2);
    t := pg_temp.draft('dept-a', 'expense', 3000);
    perform pg_temp.check(pg_temp.attach(t, pg_temp.path(2, 'a.jpg'), 'h1', 'f1', 3000) = false, 'no duplicate');
    perform pg_temp.check((select evidence_path = pg_temp.path(2, 'a.jpg') and evidence_hash = 'h1' and evidence_fingerprint = 'f1'
                           and evidence_total = 3000 and not duplicate_suspect from pg_temp.tx(t)), 'attached');
    perform pg_temp.attach(t, '', 'x', 'y', 1, true);
    perform pg_temp.check((select evidence_path = '' and evidence_hash = '' and evidence_fingerprint = ''
                           and evidence_total is null and not duplicate_suspect from pg_temp.tx(t)), 'removed');
    perform pg_temp.attach(t, pg_temp.path(2, 'a.jpg'), 'h1', 'f1', 3000);
    perform public.submit_transaction(t);
    perform pg_temp.put('a', t);
    reset role;
end $$;

-- 2. Only a file in the caller's own evidence folder (not a personal receipt image); no climbing out of it
do $$
declare t bigint;
begin
    perform pg_temp.as_user(2);
    t := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', t, pg_temp.path(3, 'x.jpg')), '%내가 올린 증빙 파일만%');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', t, pg_temp.u(2)::text || '/evidence/../../' || pg_temp.path(3, 'x.jpg')), '%내가 올린 증빙 파일만%');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', t, '/' || pg_temp.path(2, 'x.jpg')), '%내가 올린 증빙 파일만%');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', t, pg_temp.u(2)::text || '/2026/12/r.jpg'), '%내가 올린 증빙 파일만%');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', t, pg_temp.u(2)::text || '/evidence/'), '%내가 올린 증빙 파일만%');
    perform pg_temp.put('spare', t);
    reset role;
end $$;

-- 3. Not someone else's row, not after submission, not a carryover, not another org's or a non-member
do $$
declare c bigint;
begin
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', pg_temp.get('spare'), pg_temp.path(1, 'x.jpg')), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', pg_temp.get('a'), pg_temp.path(2, 'b.jpg')), '%제출 전%');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', pg_temp.get('a'), pg_temp.path(4, 'x.jpg')), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(5);
    c := public.save_draft(null, pg_temp.year_id('dept-b', 2026), null, 'carryover', null, '2026-01-01', 500, '이월', '', '', false);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', c, pg_temp.path(5, 'x.jpg')), '%이월금에는%');
    reset role;
end $$;

-- 4. Duplicates: same file hash or same OCR fingerprint on a live row of the org is refused unless the author insists;
--    other organizations, and cancelled rows, do not count
do $$
declare b bigint; d bigint; e bigint; o bigint;
begin
    perform pg_temp.as_user(3);
    b := pg_temp.draft('dept-a', 'expense', 3000);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h1'')', b, pg_temp.path(3, 'b.jpg')), '%이미 장부에 같은 증빙%');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''other'', ''f1'')', b, pg_temp.path(3, 'b.jpg')), '%이미 장부에 같은 증빙%');
    perform pg_temp.check(pg_temp.attach(b, pg_temp.path(3, 'b.jpg'), 'h1', '', 3000, true), 'insisting marks the row');
    perform pg_temp.check((pg_temp.tx(b)).duplicate_suspect, '중복 의심 stored');
    perform pg_temp.attach(b, '', '', '');
    perform pg_temp.check(not (pg_temp.tx(b)).duplicate_suspect, 'removing the evidence clears 중복 의심');
    perform pg_temp.attach(b, pg_temp.path(3, 'b.jpg'), 'h1', '', 3000, true);
    perform pg_temp.check(pg_temp.attach(b, pg_temp.path(3, 'b.jpg'), 'h-new', '', 3000) = false, 'a new file clears it');
    d := pg_temp.draft('dept-a', 'expense', 10);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h-other'')', d, pg_temp.path(3, 'b.jpg')), '%이미 장부에 같은 증빙%');
    perform public.cancel_transaction(d);
    perform pg_temp.attach(b, pg_temp.path(3, 'b.jpg'), 'h1', '', 3000, true);
    perform pg_temp.put('b', b);
    d := pg_temp.draft('dept-a', 'expense', 10);
    perform pg_temp.attach(d, pg_temp.path(3, 'd.jpg'), 'h9');
    perform public.cancel_transaction(d);
    e := pg_temp.draft('dept-a', 'expense', 10);
    perform pg_temp.check(pg_temp.attach(e, pg_temp.path(3, 'e.jpg'), 'h9') = false, 'cancelled rows do not count');
    perform pg_temp.as_user(5);
    o := pg_temp.draft('dept-b', 'expense', 3000);
    perform pg_temp.check(pg_temp.attach(o, pg_temp.path(5, 'o.jpg'), 'h1', 'f1') = false, 'other orgs do not count');
    reset role;
end $$;

-- 5. 중복 의심 blocks the final approval only: confirm and reject still work; the author alone clears it (audited)
do $$
declare b bigint := pg_temp.get('b'); r bigint; n bigint;
begin
    perform pg_temp.as_user(3);
    perform public.submit_transaction(b);
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(b) = 'approving', 'confirm allowed');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', b), '%중복 의심을 해제해야%');
    perform pg_temp.fails(format('select public.clear_duplicate(%s, %L)', b, (pg_temp.tx(b)).updated_at), '%작성자가 승인 전에만%');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.clear_duplicate(%s, %L)', b, '2000-01-01'::timestamptz), '%변경되었습니다%');
    reset role;
    n := (select max(id) from public.audit_log);
    perform pg_temp.as_user(3);
    perform public.clear_duplicate(b, (pg_temp.tx(b)).updated_at);
    reset role;
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'transactions' and row_id = b
                           and id > n and actor = pg_temp.u(3) and (old_row->>'duplicate_suspect')::boolean
                           and not (new_row->>'duplicate_suspect')::boolean) = 1, 'clearing is audited');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(b) = 'approved', 'approved after clearing');
    -- a suspect row can be rejected without clearing
    perform pg_temp.as_user(3);
    r := pg_temp.draft('dept-a', 'expense', 3000);
    perform pg_temp.attach(r, pg_temp.path(3, 'r.jpg'), 'h1', '', null, true);
    perform public.submit_transaction(r);
    perform pg_temp.as_user(2);
    perform pg_temp.reject(r, '중복');
    perform pg_temp.check((pg_temp.tx(r)).status = 'rejected', 'reject allowed');
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''h'')', r, pg_temp.path(2, 'x.jpg')), '%작성자가 제출 전%');
    reset role;
end $$;

-- 6. A correction keeps the original's evidence: hash, fingerprint and total come from the original, not the screen,
--    and the original itself is not a duplicate
do $$
declare g bigint; v bigint;
begin
    perform pg_temp.as_user(2);
    g := pg_temp.draft('dept-a', 'expense', 500);
    perform pg_temp.attach(g, pg_temp.path(2, 'g.jpg'), 'hg', 'fg', 500);
    perform public.submit_transaction(g);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(g);
    perform pg_temp.as_user(2);
    v := pg_temp.draft('dept-a', 'expense', 550, '2026-03-02', g);
    perform pg_temp.check(pg_temp.attach(v, pg_temp.path(2, 'g.jpg'), 'forged', 'forged', 1) = false, 'no self duplicate');
    perform pg_temp.check((select evidence_hash = 'hg' and evidence_fingerprint = 'fg' and evidence_total = 500
                           from pg_temp.tx(v)), 'copied from the original');
    reset role;
end $$;

-- 7. Storage: a co-officer sees an attached file of a submitted row; another org, a non-member, and anyone but the
--    author for an unsubmitted draft do not; attached files cannot be overwritten or deleted, free ones can
do $$
declare n int;
begin
    perform pg_temp.upload(3, 'free.jpg');
    perform pg_temp.upload(3, 'e.jpg');
    reset role;
    perform pg_temp.check(pg_temp.sees(1, pg_temp.path(2, 'a.jpg')), '학회장 sees the 총무 file');
    perform pg_temp.check(pg_temp.sees(3, pg_temp.path(2, 'a.jpg')), '부학회장 sees it too');
    perform pg_temp.check(not pg_temp.sees(4, pg_temp.path(2, 'a.jpg')), 'other org cannot');
    perform pg_temp.check(not pg_temp.sees(8, pg_temp.path(2, 'a.jpg')), 'non-member cannot');
    perform pg_temp.check(not pg_temp.sees(1, pg_temp.path(3, 'e.jpg')), 'unsubmitted draft evidence stays the author''s');
    perform pg_temp.check(pg_temp.sees(3, pg_temp.path(3, 'e.jpg')), 'the author sees it');
    perform pg_temp.check(not pg_temp.sees(1, pg_temp.path(3, 'free.jpg')), 'unattached files stay the owner''s');
    perform pg_temp.as_user(2);
    update storage.objects set name = name where name = pg_temp.path(2, 'a.jpg');
    get diagnostics n = row_count;
    perform pg_temp.check(n = 0, 'attached file cannot be overwritten');
    delete from storage.objects where name = pg_temp.path(2, 'a.jpg');
    get diagnostics n = row_count;
    perform pg_temp.check(n = 0, 'attached file cannot be deleted');
    perform pg_temp.as_user(1);
    delete from storage.objects where name = pg_temp.path(2, 'a.jpg');
    get diagnostics n = row_count;
    perform pg_temp.check(n = 0, 'nor by a co-officer');
    perform pg_temp.as_user(3);
    delete from storage.objects where name = pg_temp.path(3, 'free.jpg');
    get diagnostics n = row_count;
    perform pg_temp.check(n = 1, 'a free file can be deleted');
    reset role;
end $$;

-- 8. Buttons follow sign_outcome: while 중복 의심 stands, a signature that would approve is not offered (reject is);
--    a signature that would not approve still is
do $$
declare x bigint; y bigint;
begin
    -- 학회장's row: the 총무's confirm approves it at once
    perform pg_temp.as_user(1);
    x := pg_temp.draft('dept-a', 'expense', 700);
    perform pg_temp.attach(x, pg_temp.path(1, 'x.jpg'), 'h1', '', null, true);
    perform public.submit_transaction(x);
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(x) = array['reject'], 'final confirm hidden');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', x), '%중복 의심을 해제해야%');
    perform pg_temp.as_user(1);
    perform public.clear_duplicate(x, (pg_temp.tx(x)).updated_at);
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(x) = array['confirm', 'reject'], 'confirm back after clearing');
    -- 부학회장's row: the 총무's confirm only moves it on; the 학회장's approve is the final one
    perform pg_temp.as_user(3);
    y := pg_temp.draft('dept-a', 'expense', 800);
    perform pg_temp.attach(y, pg_temp.path(3, 'y.jpg'), 'h1', '', null, true);
    perform public.submit_transaction(y);
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(y) = array['confirm', 'reject'], 'non-final confirm offered');
    perform pg_temp.sign(y);
    perform pg_temp.as_user(1);
    perform pg_temp.check(public.allowed_actions(y) = array['reject'], 'final approve hidden');
    -- overdue: the first audit is offered, the second (which would approve) is not
    reset role;
    update public.transactions set stage_entered_at = now() - interval '10 days' where id = y;
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(y) = array['audit', 'reject'], 'first audit offered');
    perform pg_temp.check(pg_temp.sign(y) = 'approving', 'first audit signs');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.allowed_actions(y) = array['cancel', 'reject'], 'second audit hidden');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', y), '%중복 의심을 해제해야%');
    perform public.clear_duplicate(y, (pg_temp.tx(y)).updated_at);
    perform pg_temp.check(public.allowed_actions(y) = array['cancel', 'audit', 'reject'], 'second audit back');
    perform pg_temp.check(pg_temp.sign(y) = 'approved', 'second audit approves');
    reset role;
end $$;

-- 9. Direct writes stay closed; a closed year allows neither attaching nor clearing
do $$
declare s bigint := pg_temp.get('spare');
begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('update public.transactions set duplicate_suspect = false where id = %s', s), '42501%');
    reset role;
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.attach(%s, %L, ''z'')', s, pg_temp.path(2, 'z.jpg')), '%권한이 없습니다%');
    perform pg_temp.fails(format('select public.clear_duplicate(%s, %L)', s, (pg_temp.tx(s)).updated_at), '%권한이 없습니다%');
    reset role;
end $$;

-- 10. Who may upload (20261234): an active officer of an open or pending year, into the own folder of this bucket. Step 9
--     closed dept-a 2026, so its officers now have a seat in a closed year only (still active)
do $$
declare n int;
begin
    perform pg_temp.upload(4, 'open.jpg');
    perform pg_temp.upload(6, 'pending.jpg');
    perform pg_temp.fails('select pg_temp.upload(2, ''closed.jpg'')', '42501%');
    perform pg_temp.fails('select pg_temp.upload(8, ''no-seat.jpg'')', '42501%');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('insert into storage.objects (bucket_id, name) values (''receipt-images'', %L)', pg_temp.path(7, 'x.jpg')), '42501%');
    perform pg_temp.fails(format('insert into storage.objects (bucket_id, name) values (''other'', %L)', pg_temp.path(5, 'x.jpg')), '42501%');
    reset role;
    perform pg_temp.revoke_member(4, '학회장');
    perform pg_temp.fails('select pg_temp.upload(4, ''revoked.jpg'')', '42501%');
    perform pg_temp.as_user(4);
    delete from storage.objects where name = pg_temp.path(4, 'open.jpg');
    get diagnostics n = row_count;
    perform pg_temp.check(n = 1, 'a former officer still reads and deletes an own file that no transaction uses');
    reset role;
end $$;

select 'evidence_test: all checks passed' as result;
