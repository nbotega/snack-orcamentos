// Formalização — regras do envio (sem Deno, sem rede): tudo que toca o mundo de fora entra por `deps`,
// assim os testes locais usam transporte falso e nunca mandam e-mail de verdade.
// Fluxo: JWT válido → quem chama é usuário ativo do cadastro → destinatários (todos do cadastro, ativos) →
// limites (nº de destinatários, tamanho/tipo do anexo, envios por hora) → envia (ou dry-run) → registra.
// Exceção ÚNICA à lista de usuários cadastrados: o fluxo "fornecedor" (body.fornecedor), usado só pela Formalização de uma Snorder.
// Ele libera UM e-mail externo (o do fornecedor) e só se: o usuário tem acesso a Snorder/Financeiro/admin, confirmou o destinatário
// (confirmado === true, enviado pelo clique de confirmação no app) e a Snorder está Ativa e é do orçamento informado.
// Nesse fluxo o fornecedor recebe SÓ a formalização da própria Snorder: assunto, mensagem e anexo enviados pelo navegador são IGNORADOS,
// e o servidor monta o assunto, o texto e o PDF (fornecedor_pdf.ts) a partir dos dados da Snorder no banco. Assim a SOW, o valor aprovado,
// o preço do cliente, o saldo, a margem e outras Snorders nunca chegam ao fornecedor. Todo o resto continua só para usuários ativos do cadastro.
// O envio externo fica registrado (externos, snorder_numero).

import { assuntoFornecedor, base64De, gerarPdfFornecedor, nomeArquivoFornecedor, textoFornecedor, type SnorderFornecedor } from "./fornecedor_pdf.ts";

export const MAX_DESTINATARIOS = 20;
export const MAX_PDF_BYTES = 5 * 1024 * 1024; // 5 MB de PDF (decodificado)
export const MAX_ASSUNTO = 200;
export const MAX_TEXTO = 10000;
export const LIMITE_ENVIOS_HORA = 20; // por usuário, contando só os enviados
export const NF_EMAIL_FINANCEIRO = "financeiro@redesnack.com.br";
const SNORDER_RE = /^SNO-\d{4}-\d{3,}$/;
const SNORDER_EM_TEXTO_RE = /SNO-\d{4}-\d{3,}/gi;

export const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const EMAIL_RE = /^[^@\s,;<>"]+@[^@\s,;<>"]+\.[^@\s,;<>"]+$/;
const B64_RE = /^[A-Za-z0-9+/]+={0,2}$/;

export interface Usuario { email: string; nome: string | null; ativo: boolean | null; admin?: boolean | null; areas?: string[] | null; abas?: string[] | null }
/** Quem pode mandar a Formalização direto ao fornecedor: o mesmo grupo que vê a aba Snorder (admin, Financeiro ou aba 'snorder'). */
export function podeEnviarFornecedor(u: Usuario): boolean {
  return u.ativo !== false && (u.admin === true || (u.areas ?? []).includes("Financeiro") || (u.abas ?? []).includes("snorder"));
}
export interface Mensagem {
  para: string[]; assunto: string; texto: string; html: string; replyTo: string; deNome: string;
  anexo: { nome: string; base64: string; bytes: number };
}
export interface Registro {
  orcamento_id: string | null; enviado_por: string; destinatarios: string[]; assunto: string;
  anexo_nome: string; anexo_bytes: number; status: "enviado" | "falha"; erro: string | null;
  externos: string[]; snorder_numero: string | null;
}
export interface Deps {
  smtpConfigurado(): boolean;
  /** valida o JWT do cabeçalho Authorization e devolve o e-mail (minúsculo) ou null */
  emailDoToken(authorization: string): Promise<string | null>;
  listarUsuarios(): Promise<Usuario[]>;
  orcamentoExiste(id: string): Promise<boolean>;
  /** Snorder com esse número, status Ativa e do orçamento informado (dados para montar a formalização do fornecedor); null se não houver */
  snorderAtiva(orcamentoId: string, numero: string): Promise<SnorderFornecedor | null>;
  enviosRecentes(email: string, desdeIso: string): Promise<number>;
  enviar(m: Mensagem): Promise<void>;
  registrar(r: Registro): Promise<void>;
  agora(): Date;
}

const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c] as string));
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const limpaLinha = (s: unknown) => String(s ?? "").replace(/[\r\n\t\u0000-\u001f\u2028\u2029]+/g, " ").replace(/\s{2,}/g, " ").trim();

export function nomeArquivoSeguro(n: unknown): string {
  let b = limpaLinha(n).replace(/\.pdf$/i, "").replace(/[\\/:*?"<>|]+/g, "-").replace(/^\.+/, "").trim().slice(0, 120);
  if (!b) b = "SOW";
  return b + ".pdf";
}

/** Frase fixa do rodapé (HTML e texto): "Enviado por <nome> <<email>> pela plataforma Snack Orçamentos, com a SOW em anexo (PDF). Não responda esse email." */
export function fraseEnvio(nome: string, email: string, externo = false): string {
  if (externo) return `Enviado por ${limpaLinha(nome)} <${limpaLinha(email)}> pela plataforma Snack Orçamentos, com a formalização da sua Snorder em anexo (PDF). Dúvidas: ${NF_EMAIL_FINANCEIRO}.`;
  return `Enviado por ${limpaLinha(nome)} <${limpaLinha(email)}> pela plataforma Snack Orçamentos, com a SOW em anexo (PDF). Não responda esse email.`;
}
export function textoEmail(texto: string, nome: string, email: string, externo = false): string {
  return `${texto}\n\n${fraseEnvio(nome, email, externo)}\n`;
}

export function htmlEmail(assunto: string, texto: string, nome: string, email: string, externo = false): string {
  const paras = texto.split(/\n{2,}/).map((p) => `<p style="margin:0 0 14px;font-size:15px;line-height:1.55;color:#111">${esc(p).replace(/\n/g, "<br>")}</p>`).join("");
  return `<!doctype html><html lang="pt-BR"><body style="margin:0;background:#F5F3ED;font-family:-apple-system,'Segoe UI',Helvetica,Arial,sans-serif"><div style="max-width:600px;margin:0 auto;padding:28px 18px">
<div style="background:#ffffff;border-radius:16px;padding:24px 22px;border:1px solid rgba(17,17,17,.08)"><h1 style="margin:0 0 16px;font-size:20px;line-height:1.25;color:#111">${esc(assunto)}</h1>${paras}</div>
<p style="font-size:12px;color:#6E6A84;margin:16px 4px 0;line-height:1.5">${esc(fraseEnvio(nome, email, externo))}</p></div></body></html>`;
}

export function criarHandler(deps: Deps) {
  return async (req: Request): Promise<Response> => {
    if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
    if (req.method !== "POST") return json({ error: "metodo" }, 405);

    // 1) login obrigatório (JWT validado no servidor)
    const caller = await deps.emailDoToken(req.headers.get("Authorization") ?? "");
    if (!caller) return json({ error: "nao_autenticado" }, 401);

    // 2) corpo (limite antes de ler tudo)
    const len = Number(req.headers.get("content-length") ?? 0);
    if (len > Math.ceil(MAX_PDF_BYTES * 4 / 3) + 200_000) return json({ error: "anexo_grande" }, 413);
    let b: Record<string, unknown>;
    try { b = await req.json(); } catch { return json({ error: "json_invalido" }, 400); }
    if (!b || typeof b !== "object" || Array.isArray(b)) return json({ error: "json_invalido" }, 400);

    // 3) quem chama precisa estar no cadastro (ativo)
    const usuarios = await deps.listarUsuarios();
    const porEmail = new Map(usuarios.map((u) => [String(u.email ?? "").trim().toLowerCase(), u]));
    const eu = porEmail.get(caller);
    if (!eu || eu.ativo === false) return json({ error: "sem_acesso" }, 403);

    // 4) destinatários: lista (usuários cadastrados), limite, formato e existência no cadastro
    //    + fluxo "fornecedor": um único e-mail externo, só para quem pode e só com a Snorder Ativa do orçamento
    const forn = b.fornecedor;
    const temForn = forn != null;
    if (temForn && (typeof forn !== "object" || Array.isArray(forn))) return json({ error: "fornecedor_invalido" }, 400);
    const f = (forn ?? {}) as Record<string, unknown>;
    const paraBruto = b.para == null && temForn ? [] : b.para;
    if (!Array.isArray(paraBruto) || (!paraBruto.length && !temForn)) return json({ error: "sem_destinatarios" }, 400);
    if (paraBruto.length > MAX_DESTINATARIOS * 3) return json({ error: "muitos_destinatarios", max: MAX_DESTINATARIOS }, 400);
    const para: string[] = [];
    for (const x of paraBruto) {
      const e = String(x ?? "").trim().toLowerCase();
      if (!EMAIL_RE.test(e)) return json({ error: "destinatario_invalido" }, 400);
      if (!para.includes(e)) para.push(e);
    }
    const fora = para.filter((e) => { const u = porEmail.get(e); return !u || u.ativo === false; });
    if (fora.length) return json({ error: "destinatario_nao_cadastrado", emails: fora }, 400);
    let fornEmail: string | null = null;
    let fornSnorder: string | null = null;
    if (temForn) {
      if (!podeEnviarFornecedor(eu)) return json({ error: "sem_permissao_fornecedor" }, 403);
      fornEmail = String(f.email ?? "").trim().toLowerCase();
      if (!EMAIL_RE.test(fornEmail) || fornEmail.length > 254) return json({ error: "fornecedor_email_invalido" }, 400);
      if (f.confirmado !== true) return json({ error: "fornecedor_sem_confirmacao" }, 400);
      fornSnorder = String(f.snorder ?? "").trim().toUpperCase();
      if (!SNORDER_RE.test(fornSnorder)) return json({ error: "fornecedor_snorder_invalida" }, 400);
      if (!para.includes(fornEmail)) para.push(fornEmail);
    }
    if (!para.length) return json({ error: "sem_destinatarios" }, 400);
    if (para.length > MAX_DESTINATARIOS) return json({ error: "muitos_destinatarios", max: MAX_DESTINATARIOS }, 400);

    // 5) assunto, texto, orçamento
    //    fluxo fornecedor: assunto e texto do navegador são ignorados; o servidor monta os dois com os dados da Snorder (abaixo)
    let assunto = temForn ? "" : limpaLinha(b.assunto).slice(0, MAX_ASSUNTO);
    if (!temForn && !assunto) return json({ error: "assunto_vazio" }, 400);
    let texto = temForn ? "" : String(b.texto ?? "").replace(/\r\n/g, "\n").trim();
    if (!temForn && !texto) return json({ error: "mensagem_vazia" }, 400);
    if (texto.length > MAX_TEXTO) return json({ error: "mensagem_grande", max: MAX_TEXTO }, 400);
    const orcId = b.orcamentoId == null || b.orcamentoId === "" ? null : String(b.orcamentoId).slice(0, 100);
    if (orcId && !(await deps.orcamentoExiste(orcId))) return json({ error: "orcamento_nao_encontrado" }, 404);
    let snoDados: SnorderFornecedor | null = null;
    if (temForn) {
      if (!orcId) return json({ error: "orcamento_nao_encontrado" }, 404);
      snoDados = await deps.snorderAtiva(orcId, fornSnorder!);
      if (!snoDados || String(snoDados.status ?? "Ativa") !== "Ativa") return json({ error: "fornecedor_snorder_invalida" }, 400);
      assunto = assuntoFornecedor(snoDados);
      texto = textoFornecedor(snoDados);
    }

    // 6) anexo: base64 válido, PDF de verdade, tamanho máximo
    //    fluxo fornecedor: o anexo do navegador (SOW) é IGNORADO; o PDF é gerado aqui, só com os dados da Snorder do fornecedor
    let b64: string, bytes: number, anexoNome: string;
    if (temForn) {
      const pdf = gerarPdfFornecedor(snoDados!);
      b64 = base64De(pdf); bytes = pdf.length; anexoNome = nomeArquivoFornecedor(snoDados!.numero);
    } else {
    b64 = typeof b.pdfBase64 === "string" ? b.pdfBase64.replace(/\s+/g, "") : "";
    if (!b64 || !B64_RE.test(b64) || b64.length % 4 !== 0) return json({ error: "anexo_invalido" }, 400);
    bytes = Math.floor(b64.length * 3 / 4) - (b64.endsWith("==") ? 2 : b64.endsWith("=") ? 1 : 0);
    if (bytes > MAX_PDF_BYTES) return json({ error: "anexo_grande", max: MAX_PDF_BYTES }, 413);
    let cabecalho = "";
    try { cabecalho = atob(b64.slice(0, 16)); } catch { return json({ error: "anexo_invalido" }, 400); }
    if (!cabecalho.startsWith("%PDF-")) return json({ error: "anexo_nao_pdf" }, 400);
    anexoNome = nomeArquivoSeguro(b.arquivo);
    }

    // 7) limite de envios por hora (conta o registro de envios)
    const desde = new Date(deps.agora().getTime() - 3600_000).toISOString();
    if (await deps.enviosRecentes(caller, desde) >= LIMITE_ENVIOS_HORA) return json({ error: "limite_envios" }, 429);

    // 8) dry-run: valida tudo e para antes de enviar/registrar
    if (b.dryRun === true) return json({ ok: true, dryRun: true, para, externos: fornEmail ? [fornEmail] : [], anexo: anexoNome, bytes });
    if (!deps.smtpConfigurado()) return json({ error: "smtp_nao_configurado" }, 500);

    const deNome = String(eu.nome ?? "").trim() || caller;
    const msg: Mensagem = {
      para, assunto, texto: textoEmail(texto, deNome, caller, !!fornEmail), replyTo: caller, deNome, html: htmlEmail(assunto, texto, deNome, caller, !!fornEmail),
      anexo: { nome: anexoNome, base64: b64, bytes },
    };
    const reg: Registro = { orcamento_id: orcId, enviado_por: caller, destinatarios: para, assunto, anexo_nome: anexoNome, anexo_bytes: bytes, status: "enviado", erro: null, externos: fornEmail ? [fornEmail] : [], snorder_numero: fornSnorder };
    try {
      await deps.enviar(msg);
    } catch (e) {
      reg.status = "falha"; reg.erro = limpaLinha((e as Error)?.message ?? e).slice(0, 300);
      try { await deps.registrar(reg); } catch (_) { /* o registro não pode esconder a falha do envio */ }
      return json({ error: "falha_envio", detalhe: reg.erro }, 502);
    }
    let registrado = true;
    try { await deps.registrar(reg); } catch (_) { registrado = false; } // e-mail já saiu: não devolver erro por causa do registro
    return json({ ok: true, para, externos: fornEmail ? [fornEmail] : [], anexo: anexoNome, registrado });
  };
}
