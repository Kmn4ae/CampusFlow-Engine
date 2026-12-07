-- Persist extracted/edited discount amount on public.receipts alongside subtotal/tax/total_amount.
-- Safe to run once on an existing project: nullable bigint matches existing money columns.
begin;

alter table public.receipts
    add column if not exists discount_amount bigint;

commit;
