# Meta webhook gateway — implementation and test guide

## What is included

`supabase/functions/whatsapp-webhook/index.ts` implements:
- Meta GET subscription verification using a dedicated verify token.
- POST HMAC-SHA256 verification against the exact raw request bytes and `X-Hub-Signature-256`.
- Tenant lookup by the configured WhatsApp `phone_number_id`; it never guesses a school.
- One queue row per webhook change, stable SHA-256 deduplication key, and idempotent upsert.
- Unknown/unconnected phone-number IDs are quarantined; database failures return 500 so Meta can retry.
- No message sending, conversation processing, or appointment confirmation.

The gateway uses the existing `whatsapp_channels` and `whatsapp_webhook_events` tables from migrations 0001 and 0002. A phone number must be explicitly configured and have `connection_status='connected'` before events are queued for processing.

## Configure a disposable test project

1. Apply migrations 0001 and 0002 to a non-production Supabase project.
2. Ensure the SQL function and tables exist; this function uses the backend-only service role.
3. Add secrets using Supabase Edge Function secrets (never commit values):
   - `META_APP_SECRET`
   - `META_WEBHOOK_VERIFY_TOKEN` (a long random value, distinct from App Secret)
   - `SUPABASE_SERVICE_ROLE_KEY`
4. Confirm `SUPABASE_URL` is available to the Edge Function runtime.
5. Deploy the function and set `verify_jwt=false` using `supabase/config.toml`. The Meta webhook is externally authenticated by its signature, not by a Supabase user JWT.
6. Configure Meta callback URL:
   `https://<PROJECT_REF>.supabase.co/functions/v1/whatsapp-webhook`
   and enter the exact verify token.
7. Subscribe the Meta app to the WhatsApp Business Account webhook fields required for messages/statuses.

## Tenant setup

Insert a `whatsapp_channels` row only after the school owner has authorized the number and the WABA/phone-number mapping has been checked. Set its exact Meta `phone_number_id`, provider `meta_cloud_api`, school_id and connection_status `connected`. Do not use display phone text as the mapping key.

## Tests before any real parent traffic

- GET with correct `hub.mode=subscribe`, verify token and challenge returns the challenge unchanged.
- GET with wrong/missing token returns 403.
- POST with a known-good Meta HMAC over exact raw bytes is accepted.
- Change one byte without recalculating signature; expect 401.
- Send malformed JSON with a valid signature; expect 400.
- Send a signed payload with an unknown phone_number_id; expect a quarantined event with null school_id/channel_id.
- Replay the exact signed payload; the unique provider_event_key means only one row per change.
- Simulate database unavailability; expect 500 so delivery is retried.
- Verify no secrets or full parent message payloads are printed to function logs.

Use Meta's test number and synthetic test messages only. Do not switch the channel to connected or use a real school number until the owner has approved the setup and consent/privacy wording.

## Important implementation notes / remaining hardening

- The handler caps request bodies at 1 MB. Confirm this is sufficient for the school's expected webhook payloads; increase only with an explicit limit and infrastructure review.
- The stable event key hashes the canonical JSON for an individual change. Meta retries of the same event payload deduplicate; add provider message-ID/status-level deduplication in downstream processing too.
- The database currently permits only one channel row per phone number operationally; enforce a unique partial index on non-null `phone_number_id` before multi-tenant production use, after checking existing data.
- Add rate limits/WAF controls, alerting, retention/deletion for raw payloads, and a controlled secret-rotation procedure before launch.
- This is an implementation artifact, not a deployed or tested endpoint. No WhatsApp messages are sent and no visits are booked here.
