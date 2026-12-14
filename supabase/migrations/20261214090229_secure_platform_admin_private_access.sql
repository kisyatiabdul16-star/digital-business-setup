
create or replace function public.platform_admin_lookup(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare result jsonb;
begin
  if coalesce(current_setting('request.jwt.claim.role', true), '') <> 'service_role' then
    raise insufficient_privilege using message = 'service role required';
  end if;
  select jsonb_build_object(
    'role', a.role,
    'status', a.status,
    'display_label', a.display_label,
    'approved_at', a.approved_at
  ) into result
  from private.platform_admins a
  where a.user_id = p_user_id;
  return result;
end;
$$;

create or replace function public.platform_admin_audit_write(
  p_actor_user_id uuid,
  p_actor_role text,
  p_action text,
  p_outcome text,
  p_request_id uuid,
  p_source text,
  p_target_type text default null,
  p_target_id uuid default null,
  p_metadata jsonb default '{}'::jsonb
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(current_setting('request.jwt.claim.role', true), '') <> 'service_role' then
    raise insufficient_privilege using message = 'service role required';
  end if;
  insert into private.platform_admin_audit(
    actor_user_id, actor_role, action, outcome, request_id, source,
    target_type, target_id, metadata
  ) values (
    p_actor_user_id, p_actor_role, p_action, p_outcome, p_request_id, p_source,
    p_target_type, p_target_id, coalesce(p_metadata, '{}'::jsonb)
  );
  return true;
end;
$$;

create or replace function public.platform_admin_audit_recent()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare result jsonb;
begin
  if coalesce(current_setting('request.jwt.claim.role', true), '') <> 'service_role' then
    raise insufficient_privilege using message = 'service role required';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'action', x.action,
    'actor_role', x.actor_role,
    'outcome', x.outcome,
    'source', x.source,
    'target_type', x.target_type,
    'created_at', x.created_at
  ) order by x.created_at desc), '[]'::jsonb)
  into result
  from (
    select action, actor_role, outcome, source, target_type, created_at
    from private.platform_admin_audit
    order by created_at desc
    limit 25
  ) x;
  return result;
end;
$$;

revoke all on function public.platform_admin_lookup(uuid) from public, anon, authenticated;
revoke all on function public.platform_admin_audit_write(uuid,text,text,text,uuid,text,text,uuid,jsonb) from public, anon, authenticated;
revoke all on function public.platform_admin_audit_recent() from public, anon, authenticated;
grant execute on function public.platform_admin_lookup(uuid) to service_role;
grant execute on function public.platform_admin_audit_write(uuid,text,text,text,uuid,text,text,uuid,jsonb) to service_role;
grant execute on function public.platform_admin_audit_recent() to service_role;

