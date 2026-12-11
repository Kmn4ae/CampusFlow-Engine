-- Step 2 of the student-council ledger: one evidence file (receipt photo, transfer slip, PDF) per transaction.
-- The screen uploads the file to the receipt-images bucket under the caller's own folder and then attaches its
-- path here; OCR only pre-fills the form. A file or receipt already on a live transaction of the organization is
-- refused unless the author insists, which marks the row 중복 의심: the author clears it, and until then the row
-- cannot be finally approved. The storage.objects policies that let co-officers see attached files are in
-- 20261215_evidence_storage.sql (storage.objects belongs to supabase_storage_admin, so it is applied apart).
-- Apply after 20261214_category_reorder.sql. Safe to run more than once.
begin;

alter table public.transactions
    add column if not exists evidence_path text not null default '',
    add column if not exists evidence_hash text not null default '',
    add column if not exists evidence_fingerprint text not null default '',
    add column if not exists evidence_total bigint,
    add column if not exists duplicate_suspect boolean not null default false;

-- Storage policies look rows up by path; duplicate checks by file hash and OCR fingerprint within an organization
create index if not exists transactions_evidence_path on public.transactions (evidence_path) where evidence_path <> '';
create index if not exists transactions_evidence_hash on public.transactions (org_id, evidence_hash) where evidence_hash <> '';
create index if not exists transactions_evidence_fingerprint
    on public.transactions (org_id, evidence_fingerprint) where evidence_fingerprint <> '';

-- select * fixed the view's columns when it was made: recreate it so it carries the evidence columns too
create or replace view public.ledger_entries
with (security_invoker = true)
as
select * from public.transactions where status = 'approved' and action = 'record';

-- For Storage RLS (evaluated as the signed-in caller): may I see this file as the evidence of a row I can read?
-- Unsubmitted rows stay the author's, as in the transactions policy.
create or replace function private.can_read_evidence(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1 from public.transactions t
        where t.evidence_path <> '' and t.evidence_path = p_name and private.can_read_year(t.fiscal_year_id)
          and (t.submitted_at is not null or t.author_id = (select auth.uid()))
    )
$$;

-- For Storage RLS: an attached file may not be overwritten or deleted, not even by its owner.
create or replace function private.is_attached_evidence(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (select 1 from public.transactions t where t.evidence_path <> '' and t.evidence_path = p_name)
$$;

-- Attach (or with p_path '' remove) the evidence of the caller's own draft or rejected row. Returns 중복 의심.
-- p_path must be in the caller's folder, or be the evidence of the row this one replaces (a correction keeps it;
-- its hash, fingerprint and total are then copied from that row, whatever the screen sent).
-- p_hash / p_fingerprint / p_total come from the screen (file SHA-256, OCR fingerprint and total): they only
-- drive the duplicate warning and the amount-mismatch notice, never the ledger itself.
create or replace function public.attach_evidence(
    p_id bigint, p_path text, p_hash text, p_fingerprint text, p_total bigint, p_allow_duplicate boolean default false)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions := private.lock_transaction(p_id);
    v_orig public.transactions;
    v_path text := coalesce(p_path, '');
    v_hash text := coalesce(p_hash, '');
    v_fp text := coalesce(p_fingerprint, '');
    v_total bigint := p_total;
    v_dup boolean;
begin
    if v_tx.author_id is distinct from v_uid or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 증빙을 붙일 수 있습니다';
    end if;
    if v_tx.kind = 'carryover' then
        raise exception '이월금에는 증빙을 붙이지 않습니다';
    end if;
    if v_path = '' then
        update public.transactions
        set evidence_path = '', evidence_hash = '', evidence_fingerprint = '', evidence_total = null,
            duplicate_suspect = false, updated_at = now()
        where id = p_id;
        return false;
    end if;
    select * into v_orig from public.transactions where id = v_tx.replaces_id;
    if found and v_orig.evidence_path <> '' and v_path = v_orig.evidence_path then
        v_hash := v_orig.evidence_hash;
        v_fp := v_orig.evidence_fingerprint;
        v_total := v_orig.evidence_total;
    elsif v_path not like v_uid::text || '/evidence/_%' or position('..' in v_path) > 0 then
        -- the owner's evidence folder only (Storage checks foldername(name)[1] = uid): never a personal receipt image
        raise exception '내가 올린 증빙 파일만 붙일 수 있습니다';
    end if;
    -- One attach per organization at a time: two rows taking the same file at once must not both miss each other
    perform pg_advisory_xact_lock(hashtext('campusflow.attach_evidence'), v_tx.org_id::int);
    v_dup := exists (
        select 1 from public.transactions t
        where t.org_id = v_tx.org_id and t.id <> p_id and t.id is distinct from v_tx.replaces_id
          and t.status not in ('cancelled', 'replaced', 'voided')
          -- the literal <> '' conditions let the partial indexes serve these lookups
          and ((t.evidence_path <> '' and t.evidence_path = v_path)
               or (v_hash <> '' and t.evidence_hash <> '' and t.evidence_hash = v_hash)
               or (v_fp <> '' and t.evidence_fingerprint <> '' and t.evidence_fingerprint = v_fp))
    );
    if v_dup and not coalesce(p_allow_duplicate, false) then
        -- no row number: the other row may be someone's private draft
        raise exception '이미 장부에 같은 증빙이 있습니다';
    end if;
    update public.transactions
    set evidence_path = v_path, evidence_hash = v_hash, evidence_fingerprint = v_fp, evidence_total = v_total,
        duplicate_suspect = v_dup, updated_at = now()
    where id = p_id;
    return v_dup;
end;
$$;

-- The author confirms "중복이 아님을 확인합니다" (the audit log keeps who and when); then it can be approved.
create or replace function public.clear_duplicate(p_id bigint, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
begin
    if v_tx.updated_at is distinct from p_expected_updated_at then
        raise exception '거래 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if v_tx.author_id is distinct from auth.uid()
       or v_tx.status not in ('draft', 'confirming', 'approving', 'rejected') then
        raise exception '중복 의심은 작성자가 승인 전에만 해제할 수 있습니다';
    end if;
    if not v_tx.duplicate_suspect then
        return;
    end if;
    update public.transactions set duplicate_suspect = false, updated_at = now() where id = p_id;
end;
$$;

-- What signing step p_step of p_tx by the caller would leave the row as: 'approved' when it is the final signature.
-- sign_transaction acts on it and allowed_actions hides a final signature that 중복 의심 would refuse.
create or replace function private.sign_outcome(p_tx public.transactions, p_step text)
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select case p_step
        when 'confirm' then private.after_confirm(p_tx.fiscal_year_id, p_tx.author_id, (select auth.uid()))
        when 'approve' then 'approved'
        -- the second of the 총무's and 부학회장's audits approves (this caller's audit counted as done)
        when 'audit' then case when (
            select count(distinct a.user_id) from (
                select s.user_id from public.transaction_signoffs s
                where s.transaction_id = p_tx.id and s.step = 'audit' and s.created_at >= p_tx.stage_entered_at
                union
                select (select auth.uid())
            ) a
            where a.user_id in (private.seat_holder(p_tx.fiscal_year_id, 'confirm'),
                                private.seat_holder(p_tx.fiscal_year_id, 'proxy'))
        ) = 2 then 'approved' else 'approving' end
    end
$$;

-- Sign: as in 20261213, but the outcome comes from sign_outcome and a row still marked 중복 의심 cannot become approved.
create or replace function public.sign_transaction(p_id bigint, p_expected_updated_at timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions := private.lock_transaction(p_id);
    v_step text;
    v_status text;
begin
    if v_tx.updated_at is distinct from p_expected_updated_at then
        raise exception '거래 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    -- overdue_days is read by the audit check and again for the warning deadline: keep it fixed meanwhile
    perform 1 from public.organizations where id = v_tx.org_id for share;
    v_step := private.caller_step(v_tx);
    if v_step is null then
        raise exception '지금 이 거래에 서명할 차례가 아닙니다';
    end if;
    v_status := private.sign_outcome(v_tx, v_step);
    if v_status = 'approved' and v_tx.duplicate_suspect then
        raise exception '중복 의심을 해제해야 승인할 수 있습니다';
    end if;
    insert into public.transaction_signoffs (transaction_id, step, user_id) values (p_id, v_step, v_uid);

    if v_step = 'audit' then
        -- The first audit records the 학회장's warning
        insert into public.officer_warnings (membership_id, transaction_id)
        select m.id, p_id
        from public.memberships m
        join public.org_roles r on r.id = m.role_id
        join public.organizations o on o.id = v_tx.org_id
        cross join lateral (select v_tx.stage_entered_at + o.overdue_days * interval '24 hours' as at) deadline
        where m.fiscal_year_id = v_tx.fiscal_year_id and r.can_approve
          and m.created_at <= deadline.at and (m.revoked_at is null or m.revoked_at > deadline.at)
        order by r.sort_order, m.id
        limit 1
        on conflict (transaction_id) do nothing;
    end if;

    if v_status = 'approved' then
        if v_tx.replaces_id is not null then
            update public.transactions
            set status = case when v_tx.action = 'void' then 'voided' else 'replaced' end, updated_at = now()
            where id = v_tx.replaces_id and status = 'approved';
            if not found then
                raise exception '원본 거래가 승인 상태가 아닙니다';
            end if;
        end if;
        update public.transactions
        set status = 'approved', decided_at = now(), updated_at = now()
        where id = p_id;
    elsif v_status <> v_tx.status then
        update public.transactions
        set status = v_status, stage_entered_at = now(), updated_at = now()
        where id = p_id;
    end if;
    return v_status;
end;
$$;

-- Buttons: as in 20261212, but no final signature while 중복 의심 stands.
create or replace function public.allowed_actions(p_id bigint)
returns text[]
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
    v_tx public.transactions;
    v_uid uuid := auth.uid();
    v_step text;
    v_actions text[] := '{}';
begin
    select * into v_tx from public.transactions where id = p_id;  -- RLS: only rows the caller can read
    if not found or not private.can_write_year(v_tx.fiscal_year_id) then
        return v_actions;
    end if;
    if v_tx.author_id = v_uid and v_tx.status in ('draft', 'rejected') then
        if v_tx.action = 'record' then
            v_actions := v_actions || array['edit'];
        end if;
        -- Same condition as submit_transaction: someone other than the author must be able to check it
        if exists (
            select 1 from public.memberships m
            where m.fiscal_year_id = v_tx.fiscal_year_id and m.status = 'active' and m.user_id <> v_tx.author_id
        ) then
            v_actions := v_actions || array['submit'];
        end if;
    end if;
    if v_tx.author_id = v_uid and v_tx.status in ('draft', 'confirming', 'approving', 'rejected') then
        v_actions := v_actions || array['cancel'];
    end if;
    v_step := private.caller_step(v_tx);
    if v_step is not null then
        -- a signature that would approve a row still marked 중복 의심 is refused: offer only the reject
        if v_tx.duplicate_suspect and private.sign_outcome(v_tx, v_step) = 'approved' then
            v_actions := v_actions || array['reject'];
        else
            v_actions := v_actions || array[v_step, 'reject'];
        end if;
    end if;
    if private.can_revise(v_tx) and not private.has_open_revision(v_tx.id) then
        v_actions := v_actions || case when v_tx.kind = 'carryover' then array['revise'] else array['revise', 'void'] end;
    end if;
    return v_actions;
end;
$$;

revoke all on function private.can_read_evidence(text) from public, anon;
revoke all on function private.is_attached_evidence(text) from public, anon;
revoke all on function private.sign_outcome(public.transactions, text) from public, anon;
revoke all on function public.attach_evidence(bigint, text, text, text, bigint, boolean) from public, anon;
revoke all on function public.clear_duplicate(bigint, timestamptz) from public, anon;
grant execute on function private.can_read_evidence(text) to authenticated, service_role;
grant execute on function private.is_attached_evidence(text) to authenticated, service_role;
-- allowed_actions runs as the caller, like caller_step
grant execute on function private.sign_outcome(public.transactions, text) to authenticated, service_role;
grant execute on function public.attach_evidence(bigint, text, text, text, bigint, boolean) to authenticated;
grant execute on function public.clear_duplicate(bigint, timestamptz) to authenticated;

commit;
