-- link_bank_row refuses a bank row that is already paired with another transaction. Until now the second call replaced the
-- first pairing without a word: two officers working through the same statement could take the row away from each other's
-- transaction. To pair it with another one, free it first with unlink_bank_row (a rejected, cancelled, replaced or voided
-- transaction still frees its row by itself). Pairing the same two again still changes nothing and logs nothing.
-- One condition in one function; its signature, its grants and the stored pairings stay as they are.
-- Run after 20261234. Do not run 20261217, 20261220 or 20261228 again: they bring the old function back. Safe to rerun.
begin;

-- Pair a bank row with a ledger transaction: same direction (withdrawal = expense, deposit = income) and the same
-- amount, a submitted or approved record (not a draft, a rejected, cancelled or replaced one, not a void request),
-- in the open year the caller works in. A row that is paired with another transaction is refused: unlink_bank_row first.
-- The date gap is the screen's business.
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
        perform private.refuse_if_frozen(t.fiscal_year_id);
        raise exception '거래를 찾을 수 없습니다';
    end if;
    select * into r from public.bank_rows where id = p_row for update;
    -- Read under the lock: of two officers pairing this row at once, the later one waits above and is refused here
    if r.transaction_id is not null and r.transaction_id <> p_tx then
        raise exception '이미 다른 거래와 연결된 은행 내역입니다';
    end if;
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

commit;
