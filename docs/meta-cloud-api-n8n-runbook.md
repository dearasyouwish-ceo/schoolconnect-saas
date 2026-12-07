# Meta WhatsApp Cloud API + n8n integration runbook

## Status and scope

**Architecture and setup guide only.** This repository still has no connected Meta app, WhatsApp Business Account (WABA), business phone number, n8n instance, Supabase project, webhook endpoint, or live messaging credentials. No message has been sent and no visit has been booked.

This runbook defines the next implementation stage for the SchoolConnect pilot. It deliberately uses placeholders for all school-specific facts. Do not replace them with guesses.

## 1. Recommended architecture

For a production-capable build, use a small authenticated webhook gateway and a durable event queue. Keep n8n as the visual workflow/orchestration layer, not as the only place where incoming webhook events exist.

```text
Parent's WhatsApp
      |
      v
Meta WhatsApp Cloud API
      |
      | HTTPS GET verification / POST event
      v
Supabase Edge Function: whatsapp-webhook
  - GET: verify hub.verify_token; return hub.challenge
  - POST: verify X-Hub-Signature-256 against raw body
  - map phone_number_id to school workspace
  - persist/deduplicate every event before HTTP 200
      |
      v
Supabase durable webhook-event queue
      |
      | n8n polls and claims events using a DB lease/RPC
      v
n8n inbound processor
  - normalise message/status
  - load conversation state and published content
  - route Gujarati / Hindi / English
  - create/update parent and enquiry
  - request a visit slot only through a server-side booking operation
      |
      v
n8n outbound sender
  - enforce opt-in + 24-hour window/template rules
  - send via WhatsApp Business Cloud node
  - record provider message ID and delivery status
      |
      v
SchoolConnect admin dashboard / staff handoff queue
```

**Why the gateway is separate:** Meta documents a GET verification request and POST notifications signed with HMAC-SHA256 using the app secret. The exact POST bytes must be used for verification; do not parse and re-serialize JSON before checking the signature. The gateway should durably store the event before acknowledging it, because Meta retries failed webhook deliveries and does not provide an API for retrieving historical webhook payloads later.

The queue, conversation-state table, consent evidence, and worker-claim RPC are now defined in `supabase/migrations/0002_whatsapp_ingestion_queue.sql`; they are still only repository SQL until explicitly applied to a Supabase project. The phone-number-to-school mapping uses `whatsapp_channels.phone_number_id` and must be configured by an authorized school owner. The signed webhook gateway starter is in `supabase/functions/whatsapp-webhook/index.ts`; it is not deployed until separately configured and deployed.

## 2. Meta assets and credentials

Create or obtain these from the school/business owner. Keep every value in a server-side secret store.

| Placeholder | Where it comes from | Used by |
|---|---|---|
| `META_APP_ID` | Meta for Developers app | n8n Trigger credential if used; app identification |
| `META_APP_SECRET` | Meta app Basic settings | Webhook gateway signature verification |
| `META_WEBHOOK_VERIFY_TOKEN` | Random secret generated for this webhook | GET verification only; not the App Secret |
| `META_GRAPH_API_VERSION` | A currently supported version selected and tested at implementation time | Outbound Graph API URL |
| `WHATSAPP_BUSINESS_ACCOUNT_ID` | WhatsApp Manager / Meta app | WABA subscription and template management |
| `WHATSAPP_PHONE_NUMBER_ID` | WhatsApp API setup / phone number details | Messages API sender path and tenant mapping |
| `WHATSAPP_ACCESS_TOKEN` | System-user token with the required WhatsApp permissions | Outbound API credential in n8n |
| `SUPABASE_URL` | Supabase project settings | n8n server-side database/API access |
| `SUPABASE_SERVICE_ROLE_KEY` | Supabase project settings | Backend-only queue/RPC access, if required |

Never place the App Secret, access token, Supabase service-role key, or webhook verify token in `index.html`, browser JavaScript, a public GitHub file, screenshots, or a parent-facing message. Store them in Supabase Edge Function secrets and/or n8n Credentials. Restrict access to the n8n instance and its execution logs because workflow inputs can contain parent messages and phone identifiers.

Do not hardcode a Graph API version in this guide. At implementation time, select a currently supported version, test it, and record the chosen version in the deployment environment.

## 3. Meta webhook setup

1. The school/business owner creates a Meta business portfolio, a business app with WhatsApp enabled, and a WABA/phone number. Use Meta's test number first.
2. Deploy the webhook gateway over public HTTPS with a valid TLS certificate.
3. Configure the Meta callback URL as:
   `https://<SUPABASE_PROJECT_REF>.supabase.co/functions/v1/whatsapp-webhook`
4. Enter the random `META_WEBHOOK_VERIFY_TOKEN` in Meta's Verify Token field.
5. The gateway handles:
   - **GET verification:** accept only `hub.mode=subscribe` and an exact verify-token match; return the `hub.challenge` as plain text with HTTP 200. Reject a mismatch.
   - **POST event:** read raw request bytes; compute HMAC-SHA256 with `META_APP_SECRET`; compare the hex digest with `X-Hub-Signature-256: sha256=...`; reject a missing or invalid signature; only then parse JSON.
6. Subscribe to the WhatsApp `messages` webhook field. Add template-status or phone-number-quality fields later if the admin dashboard needs them.
7. Subscribe the Meta app to the correct WABA. A webhook callback being verified is not the same as the app being subscribed to the WABA.
8. Test with Meta's webhook test event, then send a real inbound message from an allowed test recipient to the Meta test number. Confirm that the event is stored once and reaches n8n.

**Important:** Meta sends a batch of entries/changes in a webhook POST. Process each event in the batch; do not assume one HTTP request equals one message. Store delivery-status events as well as incoming messages. For incoming messages, use the provider message ID as the deduplication key. For status updates, use a key such as provider message ID + status so that `sent`, `delivered`, `read`, and `failed` are not incorrectly collapsed into one event.

Meta's current webhook documentation also shows that newer payloads may contain a business-scoped user ID (BSUID), and phone-number fields may be omitted for some users. Preserve the provider user identifier when supplied; do not make a phone number the only possible identity key.

## 4. n8n workflow design

Use separate workflows so a send failure cannot erase an inbound event and staff can replay failed work.

### Workflow A — Inbound event processor

**Trigger:** Schedule Trigger (for example, every 5–10 seconds; tune after testing).

Suggested nodes:

1. **Schedule Trigger** — start a queue-processing run.
2. **HTTP Request** — call a future Supabase RPC such as `claim_whatsapp_webhook_events`. It must atomically claim a small batch and set a lease/lock expiry.
3. **Loop Over Items** — process each claimed event.
4. **Switch** — route by event kind: inbound message, message status, or account/template event.
5. **Set** — normalise sender identifier, phone-number ID, provider message ID, timestamp, message type, text/button/list reply and language hint.
6. **HTTP Request / Supabase** — resolve the school from the configured `phone_number_id`; load or create the conversation; load the latest inbound time and consent record.
7. **Switch** — route using the saved conversation step, not an AI guess:
   - `LANGUAGE`
   - `MAIN_MENU`
   - `FACILITY_CLASS`
   - `VISIT_DATE`
   - `VISIT_SLOT`
   - `VISIT_REVIEW`
   - `HUMAN_HANDOFF`
8. **Supabase query/RPC** — retrieve only content whose publication status is `PUBLISHED`, whose approval flag is true, and whose effective dates include today.
9. **WhatsApp send sub-workflow** — send the response only after the outbound safety checks in Workflow B.
10. **HTTP Request / Supabase** — mark the event processed and save the new conversation state. On a recoverable failure, record the error and retry count; after the configured retry limit, move it to a staff-visible dead-letter queue.

Use database-backed conversation state. Do not rely on n8n's in-memory execution data as the only record of where a parent is in the journey.

### Workflow B — Outbound message guard and sender

Suggested nodes:

1. **Execute Workflow Trigger** — receive the intended recipient, school ID, message content, language, purpose, and related enquiry/booking ID.
2. **IF** — reject if the recipient or school mapping is missing, the school is disabled, or the parent has opted out.
3. **IF** — check the last inbound timestamp for this conversation. The customer-service window is rolling 24 hours from the user's most recent message/call.
4. **IF**:
   - If the window is open, send a relevant service reply using the WhatsApp Business Cloud **Message → Send** operation.
   - If the window is closed, send only a matching Meta-approved template whose current status is `APPROVED`, and only where the required opt-in evidence exists. Otherwise queue a staff follow-up; do not send free-form text.
5. **HTTP Request / Supabase** — save the outbound attempt, template name/language if used, provider message ID (when returned), and timestamp.
6. **Status webhook processor** — update delivery state when Meta later reports `sent`, `delivered`, `read`, or `failed`.

Use the native WhatsApp Business Cloud node for sending where its fields support the required message. n8n documents separate credential types: the send node uses an API-key credential (access token and business account ID), while its WhatsApp Trigger uses OAuth2 (App ID and App Secret). Do not mix up the WABA ID and the phone-number ID.

If an API call times out after Meta may already have accepted it, do not blindly retry the same outbound message. Mark it `UNKNOWN` and reconcile using the status webhook/logs or staff review to avoid sending duplicates.

### Workflow C — Human handoff

- Create a staff task when the parent asks for a person, content is missing, the booking service is unavailable, a slot is full, or repeated processing fails.
- Include the school, conversation/enquiry reference, preferred language, and a short reason.
- Do not invent or display a counsellor name or direct phone number.
- Once staff takes over, pause automated replies for that conversation until staff releases it.

### Workflow D — Template and delivery status sync

- Receive `message_template_status_update` if subscribed.
- Store the template name, language, category, and current Meta status.
- The sender must block templates that are pending, rejected, paused, or disabled.
- Update outbound delivery status from status webhooks; an API acceptance response alone is not proof that a message was delivered.

## 5. Conversation state for the agreed example

This is the intended logic, not live message copy or proof that the school offers visits at this time.

| Step | Parent action | Bot/server behaviour |
|---|---|---|
| 1 | Starts WhatsApp chat | Respond to the inbound request; ask Gujarati / Hindi / English |
| 2 | Selects language | Save language preference; show main menu |
| 3 | Selects **School Facilities** | Ask for a class |
| 4 | Selects **Nursery** | Query only approved/published Nursery facilities |
| 5 | Facilities are missing | Say approved facility details are not available yet; offer staff enquiry. Never invent facilities |
| 6 | Requests a school visit | Ask for a specific date; Saturday 10:00 AM is only a preferred time until checked |
| 7 | Chooses date/time | Query configured slots from the server; show only slots with capacity |
| 8 | Confirms request details | Ask for parent name only if needed; use the inbound provider identity where available |
| 9 | Confirms a real slot | Call the future atomic booking RPC with an idempotency key |
| 10 | Booking RPC commits | Only then send “confirmed”; otherwise create a pending staff request |

Suggested safe wording (translate and get school approval before publishing):

> Saturday at 10:00 AM is your preferred visit time. I have not confirmed a slot yet. I will check the school's available dates and times before confirming your visit.

The date, opening hours, visit duration, capacity, holiday calendar, address, and staff contact are all unconfigured. If no slot calendar is configured, the system can save a preference as `PENDING_STAFF_CONFIRMATION`; it must not create a confirmed appointment.

## 6. Parent, consent, and enquiry data rules

- Resolve the tenant from the inbound `phone_number_id` using a trusted server-side mapping. Never accept a `school_id` from an incoming WhatsApp message or browser as authority.
- Store the provider message ID, provider user identifier (BSUID when present), `wa_id`/phone when present, message timestamp, selected language, and minimum conversation state.
- Create or update a parent record only when needed. Avoid creating a new parent row for every message.
- Create one admission enquiry per distinct admission interest; keep source = `whatsapp` and link it to the parent and school.
- Do not request the child's date of birth, documents, health information, or other sensitive details in the first enquiry. Ask only if the school later confirms a necessary admission workflow and an appropriate privacy notice.
- Store opt-in as a separate record: exact consent wording/version, timestamp, source, business identity disclosed, purpose, and opt-out timestamp/status. A parent sending an inbound message opens the service conversation; do not silently convert that into blanket marketing consent or future follow-up consent.
- Keep retention duration configurable until the school approves its privacy/retention policy. Restrict raw webhook payload access and redact message content from routine error logs.

## 7. Demo, Meta test, and live modes

| Mode | What it does | What it must never imply |
|---|---|---|
| `MOCK` | Local dashboard / n8n mock branch logs sample payloads and simulated replies | No WhatsApp API call; no real booking |
| `META_TEST` | Uses Meta's test WABA/phone number and explicitly allowlisted tester recipients | Messages are real WhatsApp test messages, not a school-wide launch; no real school appointment |
| `LIVE` | Uses the school's approved WABA/number, published content, live visit calendar, and reviewed staff process | Only enabled after every launch gate below passes |

Default to `MOCK`. Add an explicit n8n IF guard immediately before every outbound send node. If mode is not `META_TEST` or `LIVE`, route to a mock log. In `META_TEST`, reject recipients not in the test allowlist. Never allow a test execution to fall through to live credentials.

## 8. Setup order for a non-coder

1. Keep the current GitHub prototype in `MOCK`; do not paste any real credentials into GitHub.
2. Create a separate Meta developer app/test WhatsApp setup owned by the business owner.
3. Create a hosted n8n instance and turn on authentication/2FA. Restrict workflow editor access.
4. Implement and deploy the Supabase webhook gateway only after the Supabase project is available. Add the durable queue and claim RPC in a reviewed migration.
5. Add the gateway secrets to Supabase Edge Function secrets. Add the outbound access token to n8n Credentials.
6. Configure Meta's callback URL, verify token, and `messages` subscription.
7. Configure n8n Workflow A and B with test credentials and `META_TEST` mode.
8. Test using only allowlisted tester phones. Inspect n8n executions, queue rows, and message status webhooks.
9. Only after the database booking RPC and concurrency tests pass, connect the visit workflow.
10. Enable `LIVE` only after the school signs off on content, privacy notice, opt-in wording, staff handoff, visit calendar, templates, and the final go-live checklist.

## 9. Acceptance test checklist

- [ ] Valid Meta GET challenge is echoed; wrong verify token is rejected.
- [ ] Valid signed POST is accepted; altered body, missing signature, and wrong signature are rejected.
- [ ] A batched POST creates one queue event per supported update.
- [ ] Replaying the same inbound message ID does not create a duplicate conversation turn or enquiry.
- [ ] Status events for the same message can progress independently (for example, sent → delivered → read).
- [ ] Unknown `phone_number_id` is quarantined; it is never assigned to a guessed school.
- [ ] BSUID-only inbound event can be retained without assuming a phone number exists.
- [ ] Unpublished facilities/fees never appear in a reply.
- [ ] Saturday 10:00 AM is treated as a preference until a real date and available slot are returned.
- [ ] Two simultaneous booking attempts for the final slot cannot both succeed (covered by the later booking RPC tests).
- [ ] Opted-out recipient is blocked from non-essential outbound messaging.
- [ ] Outside the 24-hour window, free-form send is blocked; only an approved, appropriate template with required opt-in can pass.
- [ ] `MOCK` makes zero external API calls; `META_TEST` only sends to the allowlist.
- [ ] A send timeout does not automatically create a duplicate outbound message.
- [ ] Human handoff pauses the bot and creates a staff task.
- [ ] No secrets or real parent data appear in GitHub or public browser code.

## 10. Decisions and missing inputs

The architecture can be built with placeholders, but live setup requires:

- School owner's Meta business portfolio / WABA ownership and permission to manage it
- Meta app ID, app secret, test/production phone-number IDs, WABA ID, and appropriate access permissions
- Hosted n8n choice and URL
- Supabase project URL/ref and an authorised backend deployment owner
- School-approved privacy notice and explicit WhatsApp opt-in wording
- Approved Gujarati, Hindi, and English messages/templates
- Verified school display name, address, official contact, facilities, classes, fees, operating hours, visit dates, slot duration/capacity, holidays, and staff handoff route

No values above are assumed or supplied by this run.

## Official references

- [Meta — About the WhatsApp Business Platform](https://developers.facebook.com/documentation/business-messaging/whatsapp/about-the-platform)
- [Meta — Create a webhook endpoint](https://developers.facebook.com/documentation/business-messaging/whatsapp/webhooks/create-webhook-endpoint)
- [Meta — WhatsApp webhooks overview](https://developers.facebook.com/documentation/business-messaging/whatsapp/webhooks/overview)
- [Meta — Send messages and customer service windows](https://developers.facebook.com/documentation/business-messaging/whatsapp/messages/send-messages)
- [Meta — Template fundamentals and approval status](https://developers.facebook.com/documentation/business-messaging/whatsapp/templates/overview)
- [n8n — WhatsApp Trigger and common webhook issues](https://docs.n8n.io/integrations/builtin/trigger-nodes/n8n-nodes-base.whatsapptrigger/)
- [n8n — WhatsApp Business Cloud node](https://docs.n8n.io/integrations/builtin/app-nodes/n8n-nodes-base.whatsapp/)
- [n8n — WhatsApp credentials](https://docs.n8n.io/integrations/builtin/credentials/whatsapp/)

Documentation reviewed: 23 November 2026. Re-check Meta and n8n documentation during implementation because API versions, permissions, UI labels, and product requirements can change.
