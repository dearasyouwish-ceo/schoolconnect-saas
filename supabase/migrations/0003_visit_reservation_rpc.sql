-- SchoolConnect visit reservation: capacity-safe, idempotent reservation RPC.
-- Requires 0001_schoolconnect_core.sql and 0002_whatsapp_ingestion_queue.sql.
-- Apply to a disposable Supabase project first; no slots are created by this migration.

alter table public.visit_bookings
  add column if not exists request_key text;

create unique index if not exists visit_bookings_school_request_key_uidx
  on public.visit_bookings(school_id, request_key)
  where request_key is not null;

create or replace function public.reserve_visit_slot(
  p_school_id uuid,
  p_slot_id uuid,
  p_parent_id uuid,
  p_enquiry_id uuid,
  p_party_size integer,
  p_request_key text
)
returns table (booking_id uuid, booking_status text, already_reserved boolean)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slot public.visit_slots%rowtype;
  v_existing public.visit_bookings%rowtype;
  v_used integer;
  v_booking_id uuid;
begin
  if p_school_id is null or p_slot_id is null or p_parent_id is null then
    raise exception 'school, slot and parent are required';
  end if;
  if p_party_size is null or p_party_size < 1 or p_party_size > 20 then
    raise exception 'party size must be between 1 and 20';
  end if;
  if p_request_key is null or length(trim(p_request_key)) < 8
     or length(p_request_key) > 120 then
    raise exception 'a request key of 8 to 120 characters is required';
  end if;

  -- Lock the slot row: all concurrent reservations for this slot serialize here.
  select * into v_slot
    from public.visit_slots
   where id = p_slot_id and school_id = p_school_id
   for update;

  if not found then raise exception 'slot_not_found'; end if;

  -- Idempotent retry: the same workflow request must not create a second booking.
  select * into v_existing
    from public.visit_bookings
   where school_id = p_school_id and request_key = p_request_key;

  if found then
    if v_existing.slot_id <> p_slot_id
       or v_existing.parent_id <> p_parent_id
       or v_existing.party_size <> p_party_size then
      raise exception 'request_key_conflict';
    end if;
    return query select v_existing.id, v_existing.status, true;
    return;
  end if;

  if not v_slot.is_open or v_slot.starts_at <= now() then
    raise exception 'slot_unavailable';
  end if;

  -- Ensure parent and optional enquiry belong to this same school.
  if not exists (
    select 1 from public.parents p
     where p.id = p_parent_id and p.school_id = p_school_id
  ) then raise exception 'parent_not_found'; end if;

  if p_enquiry_id is not null and not exists (
    select 1 from public.admission_enquiries e
     where e.id = p_enquiry_id and e.school_id = p_school_id
       and e.parent_id = p_parent_id
  ) then raise exception 'enquiry_not_found'; end if;

  select coalesce(sum(b.party_size), 0)::integer into v_used
    from public.visit_bookings b
   where b.school_id = p_school_id
     and b.slot_id = p_slot_id
     and b.status in ('confirmed','attended');

  if v_used + p_party_size > v_slot.capacity then
    raise exception 'slot_capacity_reached';
  end if;

  insert into public.visit_bookings
    (school_id, slot_id, parent_id, enquiry_id, party_size, status, request_key)
  values
    (p_school_id, p_slot_id, p_parent_id, p_enquiry_id, p_party_size, 'confirmed', p_request_key)
  returning id into v_booking_id;

  return query select v_booking_id, 'confirmed'::text, false;
end;
$$;

revoke all on function public.reserve_visit_slot(uuid,uuid,uuid,uuid,integer,text)
  from public, anon, authenticated;
grant execute on function public.reserve_visit_slot(uuid,uuid,uuid,uuid,integer,text)
  to service_role;

comment on function public.reserve_visit_slot(uuid,uuid,uuid,uuid,integer,text) is
  'Backend-only atomic capacity reservation. Call only after staff-configured slot exists and availability is rechecked.';
