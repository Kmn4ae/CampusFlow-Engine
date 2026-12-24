-- Store every branch under a business number instead of one name per number.
-- One corporate number covers many stores (e.g. 가나다 중부점 / 가나다나누리가게 서포새평점), and the
-- old primary key made confirming one branch overwrite the other.
-- Safe to run once on an existing project: existing rows are kept as they are.
begin;

alter table public.catalog_merchants
    drop constraint if exists catalog_merchants_pkey;

alter table public.catalog_merchants
    add constraint catalog_merchants_pkey primary key (business_number, canonical_name);

commit;
