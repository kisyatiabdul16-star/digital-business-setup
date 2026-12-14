-- Read-only readiness diagnostics for the WhatsApp notification scheduler.
-- Never returns secret values; it reports presence only.
create or replace function public.whatsapp_notification_scheduler_snapshot()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with ext as (
    select
      exists(select 1 from pg_catalog.pg_extension where extname = 'pg_cron') as cron_enabled,
      exists(select 1 from pg_catalog.pg_extension where extname = 'pg_net') as pg_net_enabled
  ),
  secrets as (
    select
      exists(select 1 from vault.secrets where name = 'project_url') as project_url_present,
      exists(select 1 from vault.secrets where name = 'whatsapp_notification_worker_secret') as worker_secret_present
  ),
  jobs as (
    select
      count(*) filter (where active) as active_jobs,
      coalesce(
        jsonb_agg(jsonb_build_object('schedule', schedule, 'active', active) order by jobid)
          filter (where jobname = 'khanwhsp-notification-worker'),
        '[]'::jsonb
      ) as notification_jobs
    from cron.job
  )
  select jsonb_build_object(
    'cron_enabled', ext.cron_enabled,
    'pg_net_enabled', ext.pg_net_enabled,
    'project_url_present', secrets.project_url_present,
    'worker_secret_present', secrets.worker_secret_present,
    'notification_schedule_active', exists(
      select 1 from cron.job where jobname = 'khanwhsp-notification-worker' and active
    ),
    'notification_jobs', jobs.notification_jobs,
    'active_cron_jobs_total', jobs.active_jobs,
    'notification_worker_ready',
      ext.cron_enabled and ext.pg_net_enabled
      and secrets.project_url_present and secrets.worker_secret_present,
    'scheduler_ready',
      ext.cron_enabled and ext.pg_net_enabled
      and secrets.project_url_present and secrets.worker_secret_present
      and exists(select 1 from cron.job where jobname = 'khanwhsp-notification-worker' and active)
  )
  from ext, secrets, jobs;
$$;

revoke all on function public.whatsapp_notification_scheduler_snapshot() from public, anon, authenticated;
grant execute on function public.whatsapp_notification_scheduler_snapshot() to service_role;
