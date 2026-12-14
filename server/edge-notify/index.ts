// Supabase Edge Function "gn-notify": 관리자가 열람 요청을 보내면 회원에게 알림 메일 (Brevo 무료 API)
// 필요한 비밀값(Edge Functions > Secrets): BREVO_KEY, MAIL_FROM(골드로그 전용 Gmail 등 Brevo에서 인증한 보내는 주소), APP_URL(골드로그 주소)
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const out = (s: number, b: unknown) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
  try {
    const url = Deno.env.get("SUPABASE_URL")!, svc = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const jwt = (req.headers.get("Authorization") || "").replace("Bearer ", "");
    const admin = createClient(url, svc);
    const { data: u } = await admin.auth.getUser(jwt);
    if (!u?.user) return out(401, { error: "login" });
    const { data: isAdmin } = await admin.from("gn_admins").select("user_id").eq("user_id", u.user.id).maybeSingle();
    if (!isAdmin) return out(403, { error: "not admin" });
    const { store } = await req.json();
    const { data: st } = await admin.from("gn_store").select("name").eq("id", store).maybeSingle();
    const { data: ow } = await admin.from("gn_staff").select("email").eq("store_id", store).eq("role", "owner").maybeSingle();
    const m = st && ow ? { shop: st.name, email: ow.email } : null;
    const { data: a } = await admin.from("gn_req").select("reason,status").eq("store_id", store).order("id", { ascending: false }).limit(1).maybeSingle();
    if (!m || !a || a.status !== "pending") return out(400, { error: "no pending request" });
    const app = Deno.env.get("APP_URL") || "";
    const html = `<p>${esc(m.shop || "회원")} 사장님, 안녕하세요.</p>
<p>골드로그 운영자가 문의 확인을 위해 장부 열람을 요청했어요.${a.reason ? `<br>사유: ${esc(a.reason)}` : ""}</p>
<p>골드로그 앱을 열면 아래쪽에 허락/거절 버튼이 있어요. 허락하면 운영자가 화면을 보고 고쳐 줄 수 있고, 언제든 "열람 취소"로 끝낼 수 있어요.</p>
${app ? `<p><a href="${esc(app)}">골드로그 열기</a></p>` : ""}<p>본인이 문의하지 않았다면 거절을 눌러 주세요.</p>`;
    const r = await fetch("https://api.brevo.com/v3/smtp/email", {
      method: "POST",
      headers: { "api-key": Deno.env.get("BREVO_KEY")!, "Content-Type": "application/json", accept: "application/json" },
      body: JSON.stringify({ sender: { name: "골드로그", email: Deno.env.get("MAIL_FROM") }, to: [{ email: m.email }], subject: "[골드로그] 장부 열람 요청이 왔어요", htmlContent: html }),
    });
    if (!r.ok) return out(502, { error: "mail", detail: await r.text() });
    return out(200, { ok: true });
  } catch (e) {
    return out(500, { error: String(e) });
  }
});
