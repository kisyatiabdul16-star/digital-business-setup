create table if not exists private.whatsapp_product_image_sessions (
 id uuid primary key default gen_random_uuid(),
 shop_id uuid not null references public.shops(id) on delete cascade,
 product_id uuid not null references public.products(id) on delete restrict,
 sender_hash text not null check(sender_hash ~ '^[0-9a-f]{64}$'),
 status text not null default 'waiting' check(status in ('waiting','uploaded','cancelled','expired')),
 storage_path text,
 created_at timestamptz not null default now(),
 expires_at timestamptz not null default(now()+interval '30 minutes'),
 uploaded_at timestamptz
);
alter table private.whatsapp_product_image_sessions enable row level security;
revoke all on private.whatsapp_product_image_sessions from public,anon,authenticated,service_role;
create unique index if not exists whatsapp_product_image_one_waiting_per_sender_idx
 on private.whatsapp_product_image_sessions(sender_hash)
 where status='waiting';
create index if not exists whatsapp_product_image_sessions_shop_created_idx
 on private.whatsapp_product_image_sessions(shop_id,created_at desc);
create index if not exists whatsapp_product_image_sessions_product_fk_idx
 on private.whatsapp_product_image_sessions(product_id);

create or replace function public.whatsapp_manager_confirm_add_product(p_sender_hash text,p_confirmation_hash text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
 v_session private.whatsapp_command_sessions%rowtype;
 v_user_id uuid; v_role text; v_product_id uuid; v_name text; v_price numeric;
begin
 select c.* into v_session from private.whatsapp_command_sessions c
 where c.sender_hash=p_sender_hash and c.confirmation_hash=p_confirmation_hash
  and c.action_type='add_product' and c.status='pending'
 for update;
 if not found then return jsonb_build_object('success',false,'reason','confirmation_not_found'); end if;
 if v_session.expires_at<=now() then
  update private.whatsapp_command_sessions set status='expired' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','confirmation_expired');
 end if;
 select c.user_id,c.operator_role into v_user_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','permission_denied');
 end if;
 v_name:=v_session.action_payload->>'name';
 v_price:=(v_session.action_payload->>'price')::numeric;
 if exists(select 1 from public.products p where p.shop_id=v_session.shop_id
  and lower(btrim(p.name))=lower(btrim(v_name))) then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','duplicate_product');
 end if;
 insert into public.products(shop_id,name,price,is_available)
 values(v_session.shop_id,v_name,v_price,true) returning id into v_product_id;
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'add_product','success',v_product_id,
  jsonb_build_object('name',v_name,'price',v_price));
 update private.whatsapp_product_image_sessions set status='cancelled'
 where sender_hash=p_sender_hash and status='waiting';
 insert into private.whatsapp_product_image_sessions(shop_id,product_id,sender_hash)
 values(v_session.shop_id,v_product_id,p_sender_hash);
 return jsonb_build_object('success',true,'product_id',v_product_id,'name',v_name,'price',v_price,
  'image_upload_available',true);
end; $$;

create or replace function public.whatsapp_manager_pending_product_image(p_sender_hash text)
returns table(session_id uuid,shop_id uuid,product_id uuid,product_name text,expires_at timestamptz)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 update private.whatsapp_product_image_sessions set status='expired'
 where sender_hash=p_sender_hash and status='waiting' and expires_at<=now();
 return query
 select s.id,s.shop_id,s.product_id,p.name,s.expires_at
 from private.whatsapp_product_image_sessions s
 join public.products p on p.id=s.product_id and p.shop_id=s.shop_id
 where s.sender_hash=p_sender_hash and s.shop_id=v_shop_id
  and s.status='waiting' and s.expires_at>now()
 order by s.created_at desc limit 1;
end; $$;

create or replace function public.whatsapp_manager_complete_product_image(
 p_sender_hash text,p_session_id uuid,p_storage_path text,p_public_url text,
 p_content_type text,p_file_size bigint
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_product_image_sessions%rowtype; v_role text; v_user_id uuid; v_product_name text;
begin
 select * into v_session from private.whatsapp_product_image_sessions
 where id=p_session_id and sender_hash=p_sender_hash and status='waiting'
 for update;
 if not found or v_session.expires_at<=now() then
  if found then update private.whatsapp_product_image_sessions set status='expired' where id=v_session.id; end if;
  return jsonb_build_object('success',false,'reason','image_session_expired');
 end if;
 select c.operator_role,c.user_id into v_role,v_user_id
 from public.whatsapp_manager_context(p_sender_hash) c where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_storage_path is null or left(p_storage_path,37)<>v_session.shop_id::text||'/'
  or p_public_url is null or left(p_public_url,79)<>'https://mrtfagryspzupulbutra.supabase.co/storage/v1/object/public/product-images/'
  or p_content_type not in ('image/jpeg','image/png','image/webp')
  or p_file_size is null or p_file_size<1 or p_file_size>5242880 then
  raise exception 'Invalid product image metadata';
 end if;
 update public.products set image_url=p_public_url,updated_at=now()
 where id=v_session.product_id and shop_id=v_session.shop_id
 returning name into v_product_name;
 if not found then return jsonb_build_object('success',false,'reason','product_not_found'); end if;
 update private.whatsapp_product_image_sessions set status='uploaded',storage_path=p_storage_path,uploaded_at=now()
 where id=v_session.id;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_session.shop_id,v_user_id,p_sender_hash,gen_random_uuid(),'product_image_upload','success',v_session.product_id,
  jsonb_build_object('content_type',p_content_type,'file_size',p_file_size));
 return jsonb_build_object('success',true,'product_name',v_product_name);
end; $$;

revoke all on function public.whatsapp_manager_pending_product_image(text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_complete_product_image(text,uuid,text,text,text,bigint) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_pending_product_image(text) to service_role;
grant execute on function public.whatsapp_manager_complete_product_image(text,uuid,text,text,text,bigint) to service_role;
