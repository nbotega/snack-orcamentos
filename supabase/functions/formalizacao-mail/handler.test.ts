// Testes locais do handler (sem rede, sem SMTP): node --test supabase/functions/formalizacao-mail/handler.test.ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { criarHandler, type Deps, type Mensagem, type Registro } from "./handler.ts";

const PDF = Buffer.from("%PDF-1.4\n%fake\n").toString("base64");
const USUARIOS = [
  { email: "nick@redesnack.com.br", nome: "Nick", ativo: true, admin: false, areas: ["Financeiro"], abas: [] },
  { email: "dev@redesnack.com.br", nome: "Dev", ativo: true, admin: true, areas: [], abas: [] },
  { email: "ana@redesnack.com.br", nome: "Ana", ativo: true, admin: false, areas: ["Criação"], abas: ["snorder"] },
  { email: "leo@redesnack.com.br", nome: "Leo", ativo: true, admin: false, areas: ["Criação"], abas: ["orcamentos"] },
];
function montar(over: Partial<Deps> = {}) {
  const enviados: Mensagem[] = []; const registros: Registro[] = [];
  let caller: string | null = "nick@redesnack.com.br";
  const deps: Deps = {
    smtpConfigurado: () => true,
    emailDoToken: async () => caller,
    listarUsuarios: async () => USUARIOS,
    orcamentoExiste: async (id) => id === "ORC-1",
    snorderAtiva: async (o, n) => o === "ORC-1" && (n === "SNO-2026-0001" || n === "SNO-2026-0002"),
    enviosRecentes: async () => 0,
    enviar: async (m) => { enviados.push(m); },
    registrar: async (r) => { registros.push(r); },
    agora: () => new Date("2026-12-14T12:00:00Z"),
    ...over,
  };
  const h = criarHandler(deps);
  const chamar = async (body: Record<string, unknown>) => {
    const res = await h(new Request("https://x/f", { method: "POST", headers: { Authorization: "Bearer t", "content-type": "application/json" }, body: JSON.stringify(body) }));
    return { status: res.status, body: await res.json() as Record<string, any> };
  };
  return { chamar, enviados, registros, como: (e: string | null) => { caller = e; } };
}
const base = { orcamentoId: "ORC-1", assunto: "Formalização ORC-1", texto: "Olá, segue.", arquivo: "SOW-1.pdf", pdfBase64: PDF };
const forn = (o: Record<string, unknown> = {}) => ({ email: "Fornecedor@Empresa.com", snorder: "SNO-2026-0001", confirmado: true, ...o });

test("fluxo antigo: só usuários cadastrados; externo continua recusado", async () => {
  const m = montar();
  let r = await m.chamar({ ...base, para: ["dev@redesnack.com.br"] });
  assert.equal(r.status, 200); assert.equal(m.enviados.length, 1);
  assert.deepEqual(m.registros[0].externos, []); assert.equal(m.registros[0].snorder_numero, null);
  assert.match(m.enviados[0].texto, /Não responda esse email/);
  r = await m.chamar({ ...base, para: ["fornecedor@empresa.com"] });
  assert.equal(r.status, 400); assert.equal(r.body.error, "destinatario_nao_cadastrado");
  r = await m.chamar({ ...base, para: ["dev@redesnack.com.br", "fornecedor@empresa.com"], fornecedor: undefined });
  assert.equal(r.body.error, "destinatario_nao_cadastrado"); assert.equal(m.enviados.length, 1);
});
test("fornecedor: envia com confirmação, registra externos + snorder, rodapé com dúvidas", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, para: ["dev@redesnack.com.br"], fornecedor: forn() });
  assert.equal(r.status, 200); assert.deepEqual(r.body.externos, ["fornecedor@empresa.com"]);
  assert.deepEqual(m.enviados[0].para, ["dev@redesnack.com.br", "fornecedor@empresa.com"]);
  assert.match(m.enviados[0].texto, /Dúvidas: financeiro@redesnack.com.br/); assert.doesNotMatch(m.enviados[0].texto, /Não responda/);
  assert.deepEqual(m.registros[0].externos, ["fornecedor@empresa.com"]); assert.equal(m.registros[0].snorder_numero, "SNO-2026-0001");
  assert.equal(m.registros[0].status, "enviado");
});
test("fornecedor sozinho (sem usuários internos) vale", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, fornecedor: forn() });
  assert.equal(r.status, 200); assert.deepEqual(m.enviados[0].para, ["fornecedor@empresa.com"]);
});
test("dry-run não envia nem registra", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, fornecedor: forn(), dryRun: true });
  assert.equal(r.status, 200); assert.equal(r.body.dryRun, true); assert.deepEqual(r.body.externos, ["fornecedor@empresa.com"]);
  assert.equal(m.enviados.length, 0); assert.equal(m.registros.length, 0);
});
test("recusas do fluxo fornecedor", async () => {
  const m = montar();
  const casos: [string, Record<string, unknown>, number, string][] = [
    ["sem confirmação", { fornecedor: forn({ confirmado: undefined }) }, 400, "fornecedor_sem_confirmacao"],
    ["confirmado string", { fornecedor: forn({ confirmado: "true" }) }, 400, "fornecedor_sem_confirmacao"],
    ["e-mail inválido", { fornecedor: forn({ email: "nao-e-email" }) }, 400, "fornecedor_email_invalido"],
    ["vários e-mails", { fornecedor: forn({ email: "a@b.com,c@d.com" }) }, 400, "fornecedor_email_invalido"],
    ["snorder mal formada", { fornecedor: forn({ snorder: "123" }) }, 400, "fornecedor_snorder_invalida"],
    ["snorder inexistente/cancelada/de outro job", { fornecedor: forn({ snorder: "SNO-2026-9999" }) }, 400, "fornecedor_snorder_invalida"],
    ["fornecedor não-objeto", { fornecedor: "x@y.com" }, 400, "fornecedor_invalido"],
    ["sem orçamento", { orcamentoId: undefined, fornecedor: forn() }, 404, "orcamento_nao_encontrado"],
    ["cita outra snorder no texto", { texto: "Ver SNO-2026-0002 também", fornecedor: forn() }, 400, "texto_cita_outra_snorder"],
    ["cita outra snorder no assunto", { assunto: "SNO-2026-0002", fornecedor: forn() }, 400, "texto_cita_outra_snorder"],
  ];
  for (const [nome, over, st, err] of casos) { const r = await m.chamar({ ...base, ...over }); assert.equal(r.status, st, nome); assert.equal(r.body.error, err, nome); }
  assert.equal(m.enviados.length, 0); assert.equal(m.registros.length, 0);
});
test("texto que cita a própria snorder passa", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, texto: "Snorder: sno-2026-0001. Valor X.", fornecedor: forn() });
  assert.equal(r.status, 200);
});
test("permissão: aba snorder e admin/financeiro podem; quem só tem orçamentos não", async () => {
  const m = montar();
  for (const [e, st] of [["ana@redesnack.com.br", 200], ["dev@redesnack.com.br", 200], ["nick@redesnack.com.br", 200], ["leo@redesnack.com.br", 403]] as const) {
    m.como(e); const r = await m.chamar({ ...base, fornecedor: forn() }); assert.equal(r.status, st, e);
    if (st === 403) assert.equal(r.body.error, "sem_permissao_fornecedor");
  }
  m.como("estranho@x.com"); assert.equal((await m.chamar({ ...base, fornecedor: forn() })).status, 403);
  m.como(null); assert.equal((await m.chamar({ ...base, fornecedor: forn() })).status, 401);
});
test("limite por hora vale também para o fluxo fornecedor; sem SMTP não envia; falha registra", async () => {
  let r = await montar({ enviosRecentes: async () => 20 }).chamar({ ...base, fornecedor: forn() });
  assert.equal(r.status, 429);
  r = await montar({ smtpConfigurado: () => false }).chamar({ ...base, fornecedor: forn() });
  assert.equal(r.body.error, "smtp_nao_configurado");
  const m = montar({ enviar: async () => { throw new Error("recusado"); } });
  r = await m.chamar({ ...base, fornecedor: forn() });
  assert.equal(r.status, 502); assert.equal(m.registros[0].status, "falha"); assert.deepEqual(m.registros[0].externos, ["fornecedor@empresa.com"]);
});
test("sem destinatário nenhum continua recusado", async () => {
  const m = montar();
  assert.equal((await m.chamar({ ...base, para: [] })).body.error, "sem_destinatarios");
  assert.equal((await m.chamar({ ...base })).body.error, "sem_destinatarios");
});
