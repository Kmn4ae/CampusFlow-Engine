-- Save / update a receipt header and its line items in one transaction (one RPC call each).
-- Safe to run once on an existing project: only creates functions, no table data is touched.
begin;

-- Explicit column lists: id is GENERATED ALWAYS and created_at must take its default.
create or replace function public.save_receipt_with_items(p_receipt jsonb, p_items jsonb)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
    v_id bigint;
begin
    insert into public.receipts (
        user_id, source_filename, file_hash, receipt_fingerprint, image_path, merchant_name,
        business_number, representative, approval_number, transaction_date, subtotal, tax,
        discount_amount, total_amount, items_sum, is_balanced, business_number_valid,
        tax_consistent, blur_score, warnings, updated_at
    )
    select
        r.user_id, r.source_filename, r.file_hash, r.receipt_fingerprint, r.image_path, r.merchant_name,
        r.business_number, r.representative, r.approval_number, r.transaction_date, r.subtotal, r.tax,
        r.discount_amount, r.total_amount, r.items_sum, r.is_balanced, r.business_number_valid,
        r.tax_consistent, r.blur_score, r.warnings, r.updated_at
    from jsonb_populate_record(null::public.receipts, p_receipt) r
    returning id into v_id;

    insert into public.receipt_items (
        receipt_id, line_order, name, barcode, quantity, unit_price, amount, confidence, raw_line
    )
    select v_id, i.line_order, i.name, i.barcode, i.quantity, i.unit_price, i.amount, i.confidence, i.raw_line
    from jsonb_populate_recordset(null::public.receipt_items, coalesce(p_items, '[]'::jsonb)) i;

    return v_id;
end;
$$;

-- Absent keys in p_patch keep the stored value; explicit nulls set NULL.
create or replace function public.update_receipt_with_items(
    p_receipt_id bigint,
    p_patch jsonb,
    p_items jsonb,
    p_arithmetic_warnings jsonb default null
)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
    v_row public.receipts%rowtype;
    v_old_appr text;
begin
    select * into v_row from public.receipts where id = p_receipt_id for update;
    if not found then
        raise exception 'receipt % not found', p_receipt_id using errcode = 'P0002';
    end if;

    v_old_appr := regexp_replace(coalesce(v_row.approval_number, ''), '[[:space:]-]', '', 'g');
    v_row := jsonb_populate_record(v_row, p_patch);

    -- A rescan that missed the approval sends the 3-segment key; the kept stored approval must stay in it.
    if not (p_patch ? 'approval_number')
        and v_old_appr <> ''
        and v_row.receipt_fingerprint <> ''
        and cardinality(string_to_array(v_row.receipt_fingerprint, '|')) = 3
    then
        v_row.receipt_fingerprint := v_row.receipt_fingerprint || '|' || v_old_appr;
    end if;

    -- Keep in sync with engine/schemas.py _BALANCE_WARNING_PREFIXES.
    if p_arithmetic_warnings is not null then
        v_row.warnings := coalesce(
            (
                select jsonb_agg(t.w order by t.ord)
                from jsonb_array_elements_text(v_row.warnings) with ordinality t(w, ord)
                where not (
                    starts_with(t.w, 'Subtotal (')
                    or starts_with(t.w, 'Items sum (')
                    or starts_with(t.w, 'Total amount could not')
                )
            ),
            '[]'::jsonb
        ) || p_arithmetic_warnings;
    end if;

    update public.receipts set (
        source_filename, receipt_fingerprint, image_path, merchant_name, business_number,
        representative, approval_number, transaction_date, subtotal, tax, discount_amount,
        total_amount, items_sum, is_balanced, business_number_valid, tax_consistent, blur_score,
        warnings, updated_at
    ) = (
        v_row.source_filename, v_row.receipt_fingerprint, v_row.image_path, v_row.merchant_name, v_row.business_number,
        v_row.representative, v_row.approval_number, v_row.transaction_date, v_row.subtotal, v_row.tax, v_row.discount_amount,
        v_row.total_amount, v_row.items_sum, v_row.is_balanced, v_row.business_number_valid, v_row.tax_consistent, v_row.blur_score,
        v_row.warnings, v_row.updated_at
    )
    where id = p_receipt_id;

    delete from public.receipt_items where receipt_id = p_receipt_id;

    insert into public.receipt_items (
        receipt_id, line_order, name, barcode, quantity, unit_price, amount, confidence, raw_line
    )
    select p_receipt_id, i.line_order, i.name, i.barcode, i.quantity, i.unit_price, i.amount, i.confidence, i.raw_line
    from jsonb_populate_recordset(null::public.receipt_items, coalesce(p_items, '[]'::jsonb)) i;

    return p_receipt_id;
end;
$$;

revoke all on function public.save_receipt_with_items(jsonb, jsonb) from public, anon;
grant execute on function public.save_receipt_with_items(jsonb, jsonb) to authenticated, service_role;

revoke all on function public.update_receipt_with_items(bigint, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.update_receipt_with_items(bigint, jsonb, jsonb, jsonb) to authenticated, service_role;

commit;
