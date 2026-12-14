create table if not exists private.platform_admins (
  user_id uuid primary key references auth.users(id) on delete restrict,
  role text not null check (role in ('owner','super_admin','operations','support','finance','security')),
  status text not null default 'pending' check (status in ('pending','active','suspended','revoked')),
  display_label text,
  created_by uuid references auth.users(id) on delete restrict,
  approved_at timestamptz,
  last_seen_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint platform_admin_owner_requires_approval check (
    (status <> 'active' or approved_at is not null)
  )
);

create index if not exists platform_admins_status_role_idx
  on private.platform_admins (status, role);

create table if not exists private.platform_admin_audit (
  id uuid primary key default gen_random_uuid(),
  actor_user_id uuid references auth.users(id) on delete set null,
  actor_role text,
  action text not null check (length(action) between 1 and 120),
  target_type text,
  target_id text,
  outcome text not null check (outcome in ('success','denied','failed','pending')),
  request_id uuid not null,
  source text not null check (source in ('dashboard','whatsapp','system')),
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  constraint platform_admin_audit_request_source_unique unique (request_id, source)
);

create index if not exists platform_admin_audit_created_at_idx
  on private.platform_admin_audit (created_at desc);
create index if not exists platform_admin_audit_actor_created_idx
  on private.platform_admin_audit (actor_user_id, created_at desc);

alter table private.platform_admins enable row level security;
alter table private.platform_admin_audit enable row level security;

revoke all on private.platform_admins from anon, authenticated, service_role;
revoke all on private.platform_admin_audit from anon, authenticated, service_role;

create or replace function private.prevent_platform_admin_audit_mutation()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  raise exception 'platform_admin_audit_is_append_only'
    using errcode = '55000';
end;
$$;

drop trigger if exists platform_admin_audit_no_mutation
  on private.platform_admin_audit;
create trigger platform_admin_audit_no_mutation
before update or delete on private.platform_admin_audit
for each row execute function private.prevent_platform_admin_audit_mutation();

comment on table private.platform_admins is
  'Server-managed allowlist for KhanWHSP platform administration. No admin is activated by default.';
comment on table private.platform_admin_audit is
  'Append-only security audit for platform administration actions from dashboard, WhatsApp, and system.';

