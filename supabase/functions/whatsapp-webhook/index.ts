// SchoolConnect Meta WhatsApp webhook gateway.
// Deploy with verify_jwt=false: Meta authenticates POSTs using X-Hub-Signature-256.
// Keep META_APP_SECRET, META_WEBHOOK_VERIFY_TOKEN and SUPABASE_SERVICE_ROLE_KEY server-side.
import { createClient } from "npm:@supabase/supabase-js@2";

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const appSecret = Deno.env.get("META_APP_SECRET")!;
const verifyToken = Deno.env.get("META_WEBHOOK_VERIFY_TOKEN")!;
const db = createClient(supabaseUrl, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});

function hexToBytes(hex: string): Uint8Array | null {
  if (!/^[0-9a-f]{64}$/i.test(hex)) return null;
  const out = new Uint8Array(32);
  for (let i = 0; i < 32; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}

async function validMetaSignature(raw: Uint8Array, header: string | null): Promise<boolean> {
  if (!header?.startsWith("sha256=") || !appSecret) return false;
  const signature = hexToBytes(header.slice(7));
  if (!signature) return false;
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(appSecret),
    { name: "HMAC", hash: "SHA-256" }, false, ["verify"],
  );
  return await crypto.subtle.verify("HMAC", key, signature, raw);
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  const url = new URL(req.url);

  if (req.method === "GET") {
    const mode = url.searchParams.get("hub.mode");
    const token = url.searchParams.get("hub.verify_token");
    const challenge = url.searchParams.get("hub.challenge");
    if (mode === "subscribe" && token && token === verifyToken && challenge) {
      return new Response(challenge, { status: 200, headers: { "content-type": "text/plain" } });
    }
    return new Response("Forbidden", { status: 403 });
  }

  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  // Verify exact bytes before parsing JSON.
  const raw = new Uint8Array(await req.arrayBuffer());
  if (raw.length === 0 || raw.length > 1_000_000) return new Response("Invalid body size", { status: 413 });
  if (!await validMetaSignature(raw, req.headers.get("x-hub-signature-256"))) {
    return new Response("Invalid signature", { status: 401 });
  }

  let body: any;
  try { body = JSON.parse(new TextDecoder().decode(raw)); }
  catch { return new Response("Invalid JSON", { status: 400 }); }

  if (body?.object !== "whatsapp_business_account" || !Array.isArray(body.entry)) {
    // Acknowledge authenticated but unsupported object types; don't retry forever.
    return new Response("Ignored", { status: 200 });
  }

  const rows: Record<string, unknown>[] = [];
  for (const entry of body.entry) {
    for (const change of (Array.isArray(entry?.changes) ? entry.changes : [])) {
      const value = change?.value ?? {};
      const phoneNumberId = value?.metadata?.phone_number_id;
      if (typeof phoneNumberId !== "string" || !phoneNumberId) continue;

      const [{ data: channel, error: lookupError }] = await Promise.all([
        db.from("whatsapp_channels")
          .select("id,school_id")
          .eq("phone_number_id", phoneNumberId)
          .eq("provider", "meta_cloud_api")
          .eq("connection_status", "connected")
          .maybeSingle(),
      ]);
      if (lookupError) {
        // Return 500 so Meta retries; do not silently lose an event on DB failure.
        return new Response("Tenant lookup failed", { status: 500 });
      }

      const kind = Array.isArray(value.messages) ? "inbound_message"
        : Array.isArray(value.statuses) ? "message_status" : "unknown";
      // Stable key per change, independent of delivery retries. Keep payload scoped to this change.
      const stablePart = JSON.stringify({ entryId: entry?.id ?? null, field: change?.field ?? null, value });
      const eventKey = await sha256Hex(stablePart);
      rows.push({
        channel_id: channel?.id ?? null,
        phone_number_id: phoneNumberId,
        school_id: channel?.school_id ?? null,
        provider_event_key: eventKey,
        event_kind: kind,
        payload: { object: body.object, entry_id: entry?.id ?? null, field: change?.field ?? null, value },
        processing_status: channel ? "queued" : "quarantined",
        last_error_code: channel ? null : "UNMAPPED_PHONE_NUMBER_ID",
      });
    }
  }

  if (rows.length) {
    const { error } = await db.from("whatsapp_webhook_events")
      .upsert(rows, { onConflict: "provider_event_key", ignoreDuplicates: true });
    if (error) return new Response("Queue persistence failed", { status: 500 });
  }

  return new Response("EVENT_RECEIVED", { status: 200 });
});
