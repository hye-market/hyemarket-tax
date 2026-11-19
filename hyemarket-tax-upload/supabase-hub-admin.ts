// 판매허브 세무 · 직원 계정 관리 (관리자만 호출 가능)
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const DOMAIN = "@hyemarket.app";
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const anon = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY")!;
    const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const admin = createClient(url, service);
    const b = await req.json();
    const loginId = String(b.login_id ?? "").trim().toLowerCase();
    if (!/^[a-z0-9_.-]{2,30}$/.test(loginId)) return json({ error: "아이디는 영문·숫자 2~30자예요" }, 400);

    // 처음 한 번: 관리자가 아무도 없을 때만 관리자 계정을 만들어요 (로그인 불필요)
    if (b.action === "bootstrap") {
      const { count } = await admin.from("hub_members").select("user_id", { count: "exact", head: true }).eq("role", "owner");
      if ((count ?? 0) > 0) return json({ error: "이미 관리자가 있어요. 로그인해 주세요" }, 409);
      if (String(b.password ?? "").length < 6) return json({ error: "비밀번호는 6자 이상이에요" }, 400);
      const { data, error } = await admin.auth.admin.createUser({ email: loginId + DOMAIN, password: b.password, email_confirm: true });
      if (error) return json({ error: error.message }, 400);
      const { error: e2 } = await admin.from("hub_members").insert({ user_id: data.user.id, login_id: loginId, name: b.name || loginId, role: "owner", menus: [] });
      if (e2) { await admin.auth.admin.deleteUser(data.user.id); return json({ error: e2.message }, 400); }
      return json({ ok: true });
    }

    // 그 밖의 작업은 로그인한 관리자만
    const userClient = createClient(url, anon, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: { user } } = await userClient.auth.getUser();
    if (!user) return json({ error: "로그인이 필요해요" }, 401);
    const { data: me } = await admin.from("hub_members").select("role").eq("user_id", user.id).maybeSingle();
    if (me?.role !== "owner") return json({ error: "관리자만 할 수 있어요" }, 403);

    if (b.action === "create") {
      if (String(b.password ?? "").length < 6) return json({ error: "비밀번호는 6자 이상이에요" }, 400);
      const { data, error } = await admin.auth.admin.createUser({ email: loginId + DOMAIN, password: b.password, email_confirm: true });
      if (error) return json({ error: error.message.includes("already") ? "이미 있는 아이디예요" : error.message }, 400);
      const menus = Array.isArray(b.menus) ? b.menus.map(String) : [];
      const { error: e2 } = await admin.from("hub_members").insert({ user_id: data.user.id, login_id: loginId, name: b.name || loginId, role: "staff", menus });
      if (e2) { await admin.auth.admin.deleteUser(data.user.id); return json({ error: e2.message }, 400); }
      return json({ ok: true });
    }

    const { data: m } = await admin.from("hub_members").select("user_id, role").eq("login_id", loginId).maybeSingle();
    if (!m) return json({ error: "없는 아이디예요" }, 404);

    if (b.action === "password") {
      if (String(b.password ?? "").length < 6) return json({ error: "비밀번호는 6자 이상이에요" }, 400);
      const { error } = await admin.auth.admin.updateUserById(m.user_id, { password: b.password });
      return error ? json({ error: error.message }, 400) : json({ ok: true });
    }
    if (b.action === "delete") {
      if (m.role === "owner") return json({ error: "관리자 계정은 삭제할 수 없어요" }, 400);
      await admin.from("hub_members").delete().eq("user_id", m.user_id);
      await admin.auth.admin.deleteUser(m.user_id);
      return json({ ok: true });
    }
    return json({ error: "알 수 없는 요청" }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
