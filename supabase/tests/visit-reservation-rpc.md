# Visit availability and double-booking protection

## What migration 0003 adds

`supabase/migrations/0003_visit_reservation_rpc.sql` adds an idempotency key to visit bookings and a backend-only `reserve_visit_slot` RPC.

The RPC:
- Locks the selected slot row with `FOR UPDATE`, serializing simultaneous reservations for that slot.
- Checks that the slot belongs to the supplied school and is open and in the future.
- Verifies that the parent and optional enquiry belong to that same school.
- Counts active reserved party size against configured capacity.
- Rejects over-capacity requests.
- Uses a caller-generated request key so n8n retries do not create duplicate bookings.
- Grants execution only to `service_role`; never call it from browser code.

## Apply in order

1. Apply `0001_schoolconnect_core.sql`.
2. Apply `0002_whatsapp_ingestion_queue.sql`.
3. Apply `0003_visit_reservation_rpc.sql`.

Use a disposable Supabase project first. The migration creates no slots and invents no visit schedule, hours, or capacity.

## n8n call contract

After parent/enquiry creation and after retrieving a real configured slot, call the RPC with:
- `p_school_id`: mapped tenant ID from the trusted channel configuration.
- `p_slot_id`: exact slot selected from a server-side availability query.
- `p_parent_id`: existing parent row in that school.
- `p_enquiry_id`: matching enquiry, or null.
- `p_party_size`: number of visitors, confirmed with parent.
- `p_request_key`: stable unique key for this booking attempt, reused for retries.

A successful RPC result means the database reservation was created. Only then may the workflow tell the parent that the visit is confirmed. If the slot is full or unavailable, offer other configured slots or staff handoff. Never infer that Saturday 10:00 AM is available.

## Important behavior and limitations

- A row lock prevents two concurrent transactions from both consuming the final capacity.
- The request key makes the same workflow retry idempotent. Generate it once per logical booking attempt and persist it before retrying.
- Capacity counts bookings in `confirmed` and `attended` states. A cancelled booking frees capacity.
- This is not a temporary hold/expiry flow. The RPC creates a confirmed database booking immediately. Use it only after the parent has explicitly accepted a specific, verified slot.
- Existing visit booking CRUD policies in migration 0001 are a broad tenant-member baseline; production should replace them with role-specific access. Keep the RPC backend-only.
- This migration has not been applied to a live database and the RPC has not been runtime-tested. No real slots or bookings have been created.

## Acceptance tests

Use a test school, test parent, and one manually configured future slot.

- [ ] Reserve one place; verify one confirmed booking is returned.
- [ ] Repeat the identical call with the same request key; verify same booking ID and `already_reserved=true`.
- [ ] Reuse that key with a different parent, slot, or party size; verify `request_key_conflict`.
- [ ] Fill the slot to capacity; next reservation must fail with `slot_capacity_reached`.
- [ ] Run two concurrent reservations whose combined party size exceeds capacity; only a capacity-safe result may commit.
- [ ] Close a slot; reservation must fail with `slot_unavailable`.
- [ ] Try a slot ID from another school; verify `slot_not_found`.
- [ ] Try a parent or enquiry from another school; verify rejection.
- [ ] Verify anon/authenticated roles cannot execute the RPC.
- [ ] Cancel a booking and verify its capacity is freed for a later valid reservation.

Do not use a real parent's phone number or a real visit slot during tests.
