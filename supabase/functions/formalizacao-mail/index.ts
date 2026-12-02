// Formalização · e-mail com a Carta Cliente (PDF) em anexo. Edge Function do Supabase (mesmo mecanismo do sc-mail do Snack Contratos:
// SMTP do Gmail via denomailer). Regras de segurança e limites ficam em handler.ts (testado localmente com transporte falso).
// Secrets (Supabase > Edge Functions > Secrets): ORC_SMTP_USER, ORC_SMTP_PASS (senha de app) e, se não forem os padrões,
// ORC_SMTP_HOST (smtp.gmail.com) e ORC_SMTP_PORT (465). SUPABASE_URL / SUPABASE_ANON_KEY / SUPABASE_SERVICE_ROLE_KEY já vêm prontos.
// Deploy com verify_jwt = true (o gateway já recusa quem não tem JWT; o handler valida de novo).
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.49.4";
import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";
import { criarHandler, type Deps } from "./handler.ts";

const url = Deno.env.get("SUPABASE_URL")!;
const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const SMTP_USER = Deno.env.get("ORC_SMTP_USER") ?? "";
const SMTP_PASS = Deno.env.get("ORC_SMTP_PASS") ?? "";

const deps: Deps = {
  smtpConfigurado: () => !!(SMTP_USER && SMTP_PASS),
  async emailDoToken(authorization) {
    if (!/^Bearer\s+\S+/i.test(authorization)) return null;
    const caller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: authorization } }, auth: { persistSession: false } });
    const { data } = await caller.auth.getUser();
    return (data?.user?.email ?? "").toLowerCase() || null;
  },
  async listarUsuarios() {
    const { data, error } = await admin.from("usuarios_acesso").select("email, nome, ativo");
    if (error) throw new Error("usuarios: " + error.message);
    return data ?? [];
  },
  async orcamentoExiste(id) {
    const { data } = await admin.from("orcamentos").select("id").eq("id", id).maybeSingle();
    return !!data;
  },
  async enviosRecentes(email, desdeIso) {
    const { count } = await admin.from("formalizacao_envios").select("id", { count: "exact", head: true })
      .eq("enviado_por", email).eq("status", "enviado").gte("criado_em", desdeIso);
    return count ?? 0; // tabela ainda não criada: não trava o envio
  },
  async enviar(m) {
    const client = new SMTPClient({
      connection: {
        hostname: Deno.env.get("ORC_SMTP_HOST") ?? "smtp.gmail.com",
        port: Number(Deno.env.get("ORC_SMTP_PORT") ?? 465),
        tls: true,
        auth: { username: SMTP_USER, password: SMTP_PASS },
      },
    });
    try {
      await client.send({
        from: `Snack Orcamentos <${SMTP_USER}>`, to: m.para, replyTo: m.replyTo, subject: m.assunto, content: m.texto, html: m.html,
        attachments: [{ filename: m.anexo.nome, content: m.anexo.base64, encoding: "base64", contentType: "application/pdf" }],
      });
    } finally {
      try { await client.close(); } catch (_) { /* ignore */ }
    }
  },
  async registrar(r) {
    const { error } = await admin.from("formalizacao_envios").insert(r);
    if (error) throw new Error(error.message);
  },
  agora: () => new Date(),
};

Deno.serve(criarHandler(deps));
