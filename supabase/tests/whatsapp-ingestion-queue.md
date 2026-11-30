# WhatsApp ingestion queue — implementation and test notes

Requires supabase/migrations/0001_schoolconnect_core.sql followed by 0002_whatsapp_ingestion_queue.sql.

## What this migration provides
- Backend-only durable webhook inbox with a unique provider event key.
- Optional school/channel mapping so unknown phone-number IDs can be quarantined.
- Durable per-school conversation state keyed by provider identity.
- Separate consent evidence; an inbound chat is not blanket marketing consent.
- Atomic worker leasing with SELECT FOR UPDATE SKIP LOCKED.
- Worker acknowledgement, retry delay, lease ownership checks, and dead-letter handling.
- No anonymous/browser grants. Service-role access is backend-only.

## Before applying
1. Create a non-production Supabase project.
2. Apply migration 0001 first, then 0002.
3. Review SQL with a qualified Supabase/Postgres developer.
4. Keep service_role only in a trusted server-side environment.
5. Decide raw webhook payload retention/deletion periods before accepting real parent messages.

## Manual verification
Use a disposable test project and fake payloads only.
- [ ] Confirm all three new tables have RLS enabled.
- [ ] Confirm anon and authenticated have no table privileges on the webhook inbox, conversations, or consent events.
- [ ] Insert a fake event using service role; replay its provider_event_key and verify the unique constraint rejects the duplicate.
- [ ] Claim with worker-A twice; the same unexpired event must not be returned twice.
- [ ] Attempt to acknowledge with worker-B; it must fail because worker B does not own the lease.
- [ ] Fail with worker-A; verify status becomes retry, lock fields clear, and available_at moves forward.
- [ ] After the retry delay, claim again and acknowledge success; verify processed_at is set.
- [ ] Simulate eight failed attempts and verify the event becomes dead_letter.
- [ ] Expire a lease manually; verify another worker can reclaim it.
- [ ] Verify unknown phone_number_id values are quarantined by the future gateway, never assigned to a guessed school.
- [ ] Verify provider identities are scoped by school_id.
- [ ] Verify opt-out evidence is stored and the outbound sender independently blocks non-essential sends.

## n8n worker contract
1. Use a server-side Supabase credential; never expose it to the browser.
2. Claim a batch with claim_whatsapp_webhook_events using a stable worker label per execution.
3. Process each event idempotently. Persist conversation/enquiry changes before acknowledging.
4. On success call finish_whatsapp_webhook_event(id, worker_id, true).
5. On recoverable failure call it with false, a short non-sensitive error code, and a bounded retry delay.
6. On unknown tenant, malformed payload, or unsupported event, quarantine for staff review rather than guessing.
7. If the worker crashes, the lease expires and another worker can claim the event.

## Important limitations
This is a database foundation, not a deployed integration. It does not verify Meta webhook signatures, parse Meta payloads, map phone-number IDs, create parents/enquiries, send WhatsApp messages, enforce the 24-hour messaging window, or book visits. Those belong in the future server-side gateway and n8n workflows. The initial 0001 membership policies are a broad tenant-member CRUD baseline, not a production role matrix.