// Supabase Edge Function: lets a signed-in person delete their own account.
//
// Deploy:  supabase functions deploy delete-account
// (SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided to edge functions automatically.
//  The service-role key stays inside Supabase; it is never in this repo or in the browser.)
//
// What it does: checks the caller's own sign-in token, then deletes that one auth user. Every table row that
// belongs to them (profile, comparisons, orders, reviews, reports they made) is removed by "on delete cascade".
// It can only ever delete the account that the token belongs to; there is no user id in the request.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

const cors = {
  "Access-Control-Allow-Origin": "*",   // the browser calls this with its own bearer token; no cookies are involved
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply(405, { error: "Use POST." });

  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return reply(401, { error: "Sign in first." });

  const url = Deno.env.get("SUPABASE_URL")!;
  const asCaller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
  const { data, error } = await asCaller.auth.getUser();
  if (error || !data.user) return reply(401, { error: "Your sign-in has expired. Sign in again." });

  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { error: delError } = await admin.auth.admin.deleteUser(data.user.id);
  if (delError) return reply(500, { error: "Couldn't delete the account." });
  return reply(200, { deleted: true });
});
