import { createClient } from "npm:@supabase/supabase-js@2.102.0";
import webpush from "npm:web-push@3.6.7";

type Job = {
  job_id: number;
  notice_id: string;
  endpoint: string;
  p256dh: string;
  auth_key: string;
  attempt: number;
};

function isPushService(endpoint: string): boolean {
  try {
    const url = new URL(endpoint);
    return url.protocol === "https:" && !url.username && !url.password && !url.port && (
      url.hostname === "fcm.googleapis.com" ||
      url.hostname === "updates.push.services.mozilla.com" ||
      /^[a-z0-9-]+\.push\.apple\.com$/.test(url.hostname)
    );
  } catch {
    return false;
  }
}

Deno.serve(async (request) => {
  if (request.method !== "POST") return new Response(null, { status: 405 });
  const workerToken = Deno.env.get("PANEL_PUSH_WORKER_TOKEN");
  if (!workerToken || request.headers.get("x-panel-worker") !== workerToken) {
    return new Response(null, { status: 403 });
  }
  const publicKey = Deno.env.get("PANEL_PUSH_PUBLIC_KEY");
  const privateKey = Deno.env.get("PANEL_PUSH_PRIVATE_KEY");
  const subject = Deno.env.get("PANEL_PUSH_SUBJECT");
  const url = Deno.env.get("SUPABASE_URL");
  const role = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !role || !publicKey || !privateKey || !subject) {
    return Response.json({ error: "push_not_configured" }, { status: 503 });
  }
  const admin = createClient(url, role, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data, error } = await admin.rpc("panel_web_push_claim");
  if (error) return Response.json({ error: "queue_unavailable" }, { status: 503 });
  const jobs = (data ?? []) as Job[];
  const results = await Promise.all(jobs.map(async (job) => {
    let outcome = "done";
    if (isPushService(job.endpoint)) {
      try {
        await webpush.sendNotification(
          { endpoint: job.endpoint, keys: { p256dh: job.p256dh, auth: job.auth_key } },
          JSON.stringify({ notice: job.notice_id }),
          { vapidDetails: { subject, publicKey, privateKey }, TTL: 300, timeout: 8000 },
        );
      } catch (error) {
        const status = (error as { statusCode?: number }).statusCode;
        outcome = status === 404 || status === 410 ? "gone" : "retry";
      }
    } else {
      outcome = "gone";
    }
    const { error } = await admin.rpc("panel_web_push_finish", {
      target_job: job.job_id,
      target_attempt: job.attempt,
      outcome,
    });
    return error ? "retry" : outcome;
  }));
  return Response.json({
    checked: jobs.length,
    retried: results.filter((result) => result === "retry").length,
  });
});
