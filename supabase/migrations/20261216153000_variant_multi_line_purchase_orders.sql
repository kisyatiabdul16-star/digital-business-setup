create or replace function public.whatsapp_add_variant_purchase_order_item(
 p_sender_hash text,p_order_reference text,p_product_name text,p_variant_name text,
 p_quantity bigint,p_unit_cost numeric
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_shop_id uuid; v_role text; v_po private.whatsapp_purchase_orders%rowtype;
 v_product_id uuid; v_product_label text; v_variant_id uuid; v_variant_label text;
 v_item_id uuid; v_total numeric; v_line_count bigint;
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
 or length(btrim(coalesce(p_order_reference,''))) not between 3 and 40
 or length(btrim(coalesce(p_product_name,''))) not between 1 and 200
 or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120
 or p_quantity is null or p_quantity not between 1 and 1000000000
 or p_unit_cost is null or p_unit_cost not between 0 and 1000000000000 then raise exception 'Invalid variant purchase order line'; end if;
 select c.shop_id,c.operator_role into v_shop_id,v_role from public.whatsapp_manager_context(p_sender_hash) c;
 if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
 select * into v_po from private.whatsapp_purchase_orders po
 where po.shop_id=v_shop_id and po.order_reference=upper(btrim(p_order_reference)) for update;
 if not found then raise exception 'Purchase order not found'; end if;
 if v_po.status<>'draft' or v_po.approval_status<>'pending' then raise exception 'Only unsubmitted draft purchase orders can accept more lines'; end if;
 select p.id,p.name into v_product_id,v_product_label from public.products p
 where p.shop_id=v_shop_id and p.is_available and lower(btrim(p.name))=lower(btrim(p_product_name))
 order by p.created_at desc limit 1 for share;
 if v_product_id is null then raise exception 'Product not found'; end if;
 select v.id,v.name into v_variant_id,v_variant_label from private.product_variants v
 where v.shop_id=v_shop_id and v.product_id=v_product_id and v.is_active
 and lower(btrim(v.name))=lower(btrim(p_variant_name)) order by v.created_at limit 1;
 if v_variant_id is null then raise exception 'Active product variant not found'; end if;
 if exists(select 1 from private.whatsapp_purchase_order_items i
  where i.shop_id=v_shop_id and i.purchase_order_id=v_po.id and i.variant_id=v_variant_id) then
  raise exception 'Variant already exists on this purchase order';
 end if;
 insert into private.whatsapp_purchase_order_items(shop_id,purchase_order_id,product_id,product_name_snapshot,
  variant_id,variant_name_snapshot,quantity_ordered,unit_cost)
 values(v_shop_id,v_po.id,v_product_id,v_product_label,v_variant_id,v_variant_label,p_quantity,p_unit_cost)
 returning id into v_item_id;
 select count(*),coalesce(sum(i.quantity_ordered*i.unit_cost),0) into v_line_count,v_total
 from private.whatsapp_purchase_order_items i where i.shop_id=v_shop_id and i.purchase_order_id=v_po.id;
 return jsonb_build_object('success',true,'purchase_order_id',v_po.id,'purchase_order_item_id',v_item_id,
  'order_reference',v_po.order_reference,'product_name',v_product_label,'variant_name',v_variant_label,
  'quantity',p_quantity,'unit_cost',p_unit_cost,'line_total',p_quantity*p_unit_cost,
  'line_count',v_line_count,'estimated_total',v_total,'currency',v_po.currency,'status',v_po.status);
end;
$function$;
revoke all on function public.whatsapp_add_variant_purchase_order_item(text,text,text,text,bigint,numeric) from public,anon,authenticated;
grant execute on function public.whatsapp_add_variant_purchase_order_item(text,text,text,text,bigint,numeric) to service_role;