// =====================================================================
// SPHERE — sphere-push (Web Push + native Android Firebase Cloud Messaging).
// Deploy with Verify JWT OFF: database calls use the private x-sphere-push header.
// =====================================================================
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { handle } from "./pushcore.js";
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-sphere-push", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
let firebaseServiceAccount: Record<string, string> | null = null;
try {
  const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT_JSON");
  if (raw) firebaseServiceAccount = JSON.parse(raw);
} catch (_e) {
  console.error("Firebase service account secret is not valid JSON");
}
Deno.serve(async (req) => {
  try {
    const r = await handle(req, db, fetch, firebaseServiceAccount);
    return new Response(JSON.stringify(r.body), { status: r.status, headers: { ...CORS, "Content-Type": "application/json" } });
  } catch (e) {
    console.log("sphere-push error", String((e as Error)?.message ?? e).slice(0, 120));
    return new Response(JSON.stringify({ ok: false }), { status: 500, headers: { ...CORS, "Content-Type": "application/json" } });
  }
});
