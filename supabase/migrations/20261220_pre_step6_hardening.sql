-- 6계단 전 정리(2026-12-20, 외부 검토 지적을 코드로 확인한 뒤):
--   1. 학생 환불 서류는 추가 증빙으로만: 일반 증빙(transactions.evidence_path)은 지난 연도 임원도 읽을 수 있다
--   2. 반려·취소·대체·무효로 끝난 거래(또는 금액·종류가 바뀐 거래)의 은행 행 연결을 푼다. 잠금 순서는 거래 → 은행 행
--   3. 영수증·카탈로그 5개 표: anon 권한 전부 회수, authenticated는 필요한 것만 다시 부여(RLS는 TRUNCATE를 막지 못함),
--      카탈로그는 읽기만(학습은 secret key로만), 영수증 두 표는 읽기·쓰기(소유자 RLS)
-- 1215·1217의 본문을 고쳐 다시 만든다. 이 파일 뒤에 이전 마이그레이션을 다시 돌리지 않는다(위 두 함수가 옛 본문으로 돌아감).
begin;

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
    -- A refund's papers (bank copy, 학적 documents) are student data: only the extra evidences carry them, which the roster
    -- readers alone can open. This file would be readable by every officer of the year (can_read_evidence)
    if exists (select 1 from public.categories c where c.id = v_tx.category_id and c.student_refund) then
        raise exception '학생 환불 서류는 추가 증빙으로만 붙일 수 있습니다';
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

-- Any other way a refund row could end up holding a general evidence (a draft changed into 환불, a correction copying the
-- original's file) loses it: only the evidence columns change, and only when the category or the file changes
create or replace function private.blank_refund_evidence()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if new.evidence_path <> ''
       and (tg_op = 'INSERT' or new.category_id is distinct from old.category_id
            or new.evidence_path is distinct from old.evidence_path)
       and exists (select 1 from public.categories c where c.id = new.category_id and c.student_refund) then
        new.evidence_path := '';
        new.evidence_hash := '';
        new.evidence_fingerprint := '';
        new.evidence_total := null;
        new.duplicate_suspect := false;
    end if;
    return new;
end;
$$;
revoke all on function private.blank_refund_evidence() from public, anon, authenticated;
drop trigger if exists transactions_blank_refund_evidence on public.transactions;
create trigger transactions_blank_refund_evidence before insert or update on public.transactions
    for each row execute function private.blank_refund_evidence();

-- A transaction that was rejected, cancelled, replaced or voided (or whose amount or kind changed) is no longer what the bank
-- row was paired with: the pairing is released and the withdrawal needs its evidence again until someone pairs it anew
create or replace function private.release_bank_links()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    update public.bank_rows set transaction_id = null where transaction_id = new.id;
    return null;
end;
$$;
revoke all on function private.release_bank_links() from public, anon, authenticated;
drop trigger if exists transactions_release_bank_links on public.transactions;
create trigger transactions_release_bank_links after update of status, amount, kind on public.transactions
    for each row
    when (new.status in ('rejected', 'cancelled', 'replaced', 'voided')
          or new.amount is distinct from old.amount or new.kind is distinct from old.kind)
    execute function private.release_bank_links();

create or replace function public.link_bank_row(p_row bigint, p_tx bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    r public.bank_rows;
    t public.transactions;
begin
    select * into r from public.bank_rows where id = p_row;
    if not found or not private.can_read_roster(r.org_id) then
        raise exception '은행 내역을 찾을 수 없습니다';
    end if;
    -- Lock order transaction, then bank row: releasing the pairing (a trigger of the transaction update) takes the same order.
    -- The share lock makes a cancel or revision of the transaction wait for this pairing instead of slipping in between
    select * into t from public.transactions where id = p_tx for share;
    if not found or t.org_id <> r.org_id or not private.can_write_year(t.fiscal_year_id) then
        raise exception '거래를 찾을 수 없습니다';
    end if;
    select * into r from public.bank_rows where id = p_row for update;
    if t.action <> 'record' or t.status not in ('confirming', 'approving', 'approved') then
        raise exception '제출된 거래만 연결할 수 있습니다';
    end if;
    if t.kind <> (case when r.out_amount > 0 then 'expense' else 'income' end)
       or t.amount <> (case when r.out_amount > 0 then r.out_amount else r.in_amount end) then
        raise exception '출금·입금 방향과 금액이 같은 거래만 연결할 수 있습니다';
    end if;
    begin
        update public.bank_rows set transaction_id = p_tx where id = p_row;
    exception when unique_violation then
        raise exception '이미 다른 은행 내역과 연결된 거래입니다';
    end;
end;
$$;

-- 영수증·카탈로그 표(1206·1210): 이 표들은 RLS가 소유자·읽기 전용을 정하고, 권한은 Supabase 기본값(전체)이 남아 있었다
do $$
declare
    t text;
begin
    foreach t in array array['receipts', 'receipt_items', 'catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        if to_regclass('public.' || t) is null then
            continue; -- a scratch chain without the receipt tables
        end if;
        -- all privileges off, then only what the screens and the receipt API use: the owner tables read and write under their
        -- RLS policies, the catalog reads (it is learned through the secret key). No TRUNCATE (RLS does not stop it), no MAINTAIN
        execute format('revoke all on public.%I from anon', t);
        execute format('revoke all on public.%I from authenticated', t);
        execute format('grant select on public.%I to authenticated', t);
        if t in ('receipts', 'receipt_items') then
            execute format('grant insert, update, delete on public.%I to authenticated', t);
        end if;
    end loop;
end $$;

commit;
