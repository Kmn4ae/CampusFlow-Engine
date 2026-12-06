-- Persist extracted/edited representative name and card/cash-receipt approval number on public.receipts.
-- Safe to run once on an existing project: existing rows default to '' without rewriting table data.
begin;

alter table public.receipts
    add column if not exists representative text not null default '',
    add column if not exists approval_number text not null default '';

create index if not exists idx_receipts_approval_number
    on public.receipts (approval_number)
    where approval_number <> '';

commit;
