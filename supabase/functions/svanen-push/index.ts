// Skickar de valbara notiserna för Svanen Hockey Games. Väcks av databasen (svanen_push_kick) när något nytt hänt.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import { compose } from "./text.ts";

declare const EdgeRuntime: { waitUntil(p: Promise<unknown>): void };
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const secret = async (name: string) => (await sb.rpc("svanen_secret_get", { p_name: name })).data as string | null;

// VAPID-nycklarna skapas första gången och ligger sedan i Vault. Privata nyckeln lämnar aldrig servern.
let ready = false;
async function vapid() {
  if (ready) return;
  let pub = await secret("svanen_vapid_public"), priv = await secret("svanen_vapid_private");
  if (!pub || !priv) {
    const k = webpush.generateVAPIDKeys();
    await sb.rpc("svanen_secret_set", { p_name: "svanen_vapid_public", p_value: k.publicKey });
    await sb.rpc("svanen_secret_set", { p_name: "svanen_vapid_private", p_value: k.privateKey });
    pub = await secret("svanen_vapid_public"); priv = await secret("svanen_vapid_private");
  }
  webpush.setVapidDetails("https://tomdooley93-max.github.io/TrebleEye/svanen/", pub!, priv!);
  ready = true;
}

type Sub = { endpoint: string; p256dh: string; auth: string; kinds: string[] };

async function work() {
  await vapid();
  // Vänta ut ångra-knappen. Händelser som kommer under tiden får sitt eget anrop.
  let { data: evs } = await sb.rpc("svanen_push_claim");
  await run(evs || []);
  await new Promise((r) => setTimeout(r, 8000));
  ({ data: evs } = await sb.rpc("svanen_push_claim"));
  await run(evs || []);
}

async function run(evs: { key: string; data: unknown; target: string | null }[]) {
  if (!evs.length) return;
  const [{ data: st }, { data: subs }] = await Promise.all([
    sb.from("svanen_state").select("state").eq("id", "main").maybeSingle(),
    sb.from("svanen_push_subs").select("endpoint,p256dh,auth,kinds").eq("gone", false).neq("kinds", "{}").limit(2000),
  ]);
  for (const ev of evs) {
    const r = { sent: 0, gone: 0, failed: 0, error: undefined as string | undefined };
    const to = ((subs || []) as Sub[]).filter((s) => !ev.target || s.endpoint === ev.target);
    for (let i = 0; i < to.length; i += 25) {
      await Promise.all(to.slice(i, i + 25).map(async (s) => {
        try {
          const msg = compose(st?.state, ev, s.kinds);
          if (!msg) return;
          await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
            JSON.stringify({ ...msg, tag: ev.key }), { TTL: 900, urgency: "high", timeout: 10000 });
          r.sent++;
        } catch (e) {
          const code = (e as { statusCode?: number }).statusCode;
          // 404/410: mottagaren har stängt av notiser eller tagit bort appen
          if (code === 404 || code === 410) { r.gone++; await sb.from("svanen_push_subs").update({ gone: true }).eq("endpoint", s.endpoint); }
          else { r.failed++; r.error = `${code ?? ""} ${(e as Error).message}`.trim().slice(0, 200); }
        }
      }));
    }
    await sb.from("svanen_push_events").update({ result: r }).eq("key", ev.key);
  }
}

Deno.serve(async (req) => {
  const s = await secret("svanen_push_secret");
  if (!s || req.headers.get("x-svanen-secret") !== s) return new Response("forbidden", { status: 403 });
  EdgeRuntime.waitUntil(work().catch((e) => console.error(e)));
  return new Response("ok");
});
