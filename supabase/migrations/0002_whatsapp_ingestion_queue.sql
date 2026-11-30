-- SchoolConnect WhatsApp ingestion foundation.
-- Requires 0001_schoolconnect_core.sql. Review and test on a non-production Supabase project first.
-- This migration creates storage and an atomic worker-claim RPC; it does NOT deploy a webhook or n8n.

create table public.whatsapp_webhook_events (
  id uuid primary key default gen_random_uuid(),
  channel_id uuid references public.whatsapp_channels(id) on delete set null,
  phone_number_id text not null,
  school_id uuid references public.schools(id) on delete cascade,
  provider_event_key text not null,
  event_kind text not null check (event_kind in ('inbound_message','message_status','account_event','unknown')),
  payload jsonb not null,
  processing_status text not null default 'queued'
    check (processing_status in ('queued','processing','processed','retry','dead_letter','quarantined')),
  attempts integer not null default 0 check (attempts >= 0),
  available_at timestamptz not null default now(),
  locked_by text,
  locked_until timestamptz,
  last_error_code text,
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  unique (provider_event_key),
  check ((processing_status = 'processing') = (locked_until is not null))
);

create index whatsapp_events_claim_idx
  on public.whatsapp_webhook_events(available_at, received_at)
  where processing_status in ('queued','retry','processing');
create index whatsapp_events_school_idx
  on public.whatsapp_webhook_events(school_id, received_at desc);

-- One durable conversation per provider identity per school.
-- Provider identity may be a BSUID/wa_id; phone number is optional.
create table public.whatsapp_conversations (
  id uuid primary key default gen_random_uuid(),
  school_id uuid not null references public.schools(id) on delete cascade,
  parent_id uuid,
  provider_user_id text not null,
  phone_e164 text,
  preferred_language text check (preferred_language in ('gu','hi','en')),
  current_step text not null default 'LANGUAGE',
  state_data jsonb not null default '{}'::jsonb,
  bot_paused boolean not null default false,
  last_inbound_at timestamptz,
  last_outbound_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (school_id,parent_id) references public.parents(school_id,id),
  unique (school_id,id)
);
create unique index whatsapp_conversation_provider_identity_uidx
  on public.whatsapp_conversations(school_id, provider_user_id);
create index whatsapp_conversations_school_updated_idx
  on public.whatsapp_conversations(school_id, updated_at desc);

-- Keep a separate consent evidence trail; a chat message alone is not blanket marketing opt-in.
create table public.whatsapp_consent_events (
  id uuid primary key default gen_random_uuid(),
  school_id uuid not null references public.schools(id) on delete cascade,
  parent_id uuid,
  provider_user_id text not null,
  consent_status text not null check (consent_status in ('opted_in','opted_out')),
  purpose text not null check (purpose in ('service_updates','admissions_followup','marketing','other')),
  consent_text text not null,
  notice_version text,
  source text not null,
  recorded_at timestamptz not null default now(),
  foreign key (school_id,parent_id) references public.parents(school_id,id)
);
create index whatsapp_consent_lookup_idx
  on public.whatsapp_consent_events(school_id, provider_user_id, recorded_at desc);

-- A Meta message ID is a useful dedupe key for inbound/outbound message log records.
create unique index message_logs_provider_message_uidx
  on public.message_logs(provider_message_id)
  where provider_message_id is not null;

-- These are backend-only tables. RLS is enabled and no browser role receives grants.
alter table public.whatsapp_webhook_events enable row level security;
alter table public.whatsapp_conversations enable row level security;
alter table public.whatsapp_consent_events enable row level security;
revoke all on public.whatsapp_webhook_events, public.whatsapp_conversations,
  public.whatsapp_consent_events from anon, authenticated;
grant select, insert, update, delete on public.whatsapp_webhook_events,
  public.whatsapp_conversations, public.whatsapp_consent_events to service_role;
grant select, insert, update on public.message_logs to service_role;

-- Atomic lease claim. SKIP LOCKED allows multiple n8n workers without claiming
-- the same row. Expired processing leases are eligible for recovery.
create or replace function public.claim_whatsapp_webhook_events(
  p_worker_id text,
  p_batch_size integer default 10,
  p_lease_seconds integer default 120
)
returns setof public.whatsapp_webhook_events
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- Reap exhausted retries and crashed final-attempt leases on every poll.
  update public.whatsapp_webhook_events
     set processing_status = 'dead_letter',
         locked_by = null,
         locked_until = null,
         last_error_code = coalesce(last_error_code, 'retry_limit_reached')
   where attempts >= 8
     and (processing_status in ('queued','retry')
          or (processing_status = 'processing' and locked_until < now()));

  if p_worker_id is null or length(trim(p_worker_id)) < 1 or length(p_worker_id) > 120 then
    raise exception 'invalid worker id';
  end if;
  if p_batch_size < 1 or p_batch_size > 50 then
    raise exception 'batch size must be between 1 and 50';
  end if;
  if p_lease_seconds < 30 or p_lease_seconds > 600 then
    raise exception 'lease must be between 30 and 600 seconds';
  end if;

  return query
  with candidates as (
    select e.id
    from public.whatsapp_webhook_events e
    where (
      (e.processing_status in ('queued','retry') and e.available_at <= now())
      or
      (e.processing_status = 'processing' and e.locked_until < now())
    )
    and e.attempts < 8
    order by e.received_at
    for update skip locked
    limit p_batch_size
  )
  update public.whatsapp_webhook_events e
     set processing_status = 'processing',
         attempts = e.attempts + 1,
         locked_by = p_worker_id,
         locked_until = now() + make_interval(secs => p_lease_seconds),
         last_error_code = null
    from candidates c
   where e.id = c.id
  returning e.*;
end;
$$;

revoke all on function public.claim_whatsapp_webhook_events(text,integer,integer) from public, anon, authenticated;
grant execute on function public.claim_whatsapp_webhook_events(text,integer,integer) to service_role;

-- Mark events at/above the retry ceiling as dead letters. Run periodically from
-- a trusted backend job; do not silently discard them.
update public.whatsapp_webhook_events
   set processing_status = 'dead_letter',
       locked_by = null,
       locked_until = null,
       last_error_code = coalesce(last_error_code, 'retry_limit_reached')
 where attempts >= 8
   and processing_status in ('queued','retry','processing');

comment on table public.whatsapp_webhook_events is
  'Backend-only durable Meta webhook inbox. Raw payloads may contain personal data; define retention and redact logs.';
comment on table public.whatsapp_conversations is
  'Backend-managed WhatsApp conversation state; do not expose raw state or identities publicly.';
comment on table public.whatsapp_consent_events is
  'Append-only consent evidence; sending still requires a separate outbound policy check.';


-- Worker acknowledgement/failure path. A worker can only settle its own active lease.
create or replace function public.finish_whatsapp_webhook_event(
  p_event_id uuid,
  p_worker_id text,
  p_success boolean,
  p_error_code text default null,
  p_retry_delay_seconds integer default 60
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempts integer;
  v_status text;
begin
  if p_worker_id is null or length(trim(p_worker_id)) < 1 then
    raise exception 'invalid worker id';
  end if;
  if p_retry_delay_seconds < 5 or p_retry_delay_seconds > 3600 then
    raise exception 'retry delay must be between 5 and 3600 seconds';
  end if;

  select e.attempts into v_attempts
    from public.whatsapp_webhook_events e
   where e.id = p_event_id
     and e.processing_status = 'processing'
     and e.locked_by = p_worker_id
     and e.locked_until > now()
   for update;

  if not found then
    raise exception 'event lease not found, expired, or owned by another worker';
  end if;

  if p_success then
    v_status := 'processed';
    update public.whatsapp_webhook_events
       set processing_status = v_status,
           processed_at = now(),
           locked_by = null,
           locked_until = null,
           last_error_code = null
     where id = p_event_id;
  else
    v_status := case when v_attempts >= 8 then 'dead_letter' else 'retry' end;
    update public.whatsapp_webhook_events
       set processing_status = v_status,
           available_at = case when v_status = 'retry'
                               then now() + make_interval(secs => p_retry_delay_seconds)
                               else available_at end,
           locked_by = null,
           locked_until = null,
           last_error_code = left(coalesce(p_error_code, 'processing_failed'), 120)
     where id = p_event_id;
  end if;

  return v_status;
end;
$$;

revoke all on function public.finish_whatsapp_webhook_event(uuid,text,boolean,text,integer)
  from public, anon, authenticated;
grant execute on function public.finish_whatsapp_webhook_event(uuid,text,boolean,text,integer)
  to service_role;
