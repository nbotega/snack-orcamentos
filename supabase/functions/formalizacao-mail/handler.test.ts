// Testes locais do handler (sem rede, sem SMTP): node --test supabase/functions/formalizacao-mail/handler.test.ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { writeFileSync, mkdirSync } from "node:fs";
import { criarHandler, type Deps, type Mensagem, type Registro } from "./handler.ts";

const PDF = Buffer.from("%PDF-1.4\n%fake SOW STATEMENT OF WORK\n").toString("base64");
const USUARIOS = [
  { email: "nick@redesnack.com.br", nome: "Nick", ativo: true, admin: false, areas: ["Financeiro"], abas: [] },
  { email: "dev@redesnack.com.br", nome: "Dev", ativo: true, admin: true, areas: [], abas: [] },
  { email: "ana@redesnack.com.br", nome: "Ana", ativo: true, admin: false, areas: ["Criação"], abas: ["snorder"] },
  { email: "leo@redesnack.com.br", nome: "Leo", ativo: true, admin: false, areas: ["Criação"], abas: ["orcamentos"] },
];
// Snorder sintética com valores distintos. O "banco" devolve SÓ os campos que a consulta real seleciona; os campos internos
// (saldo, observações, job, outras Snorders, valor aprovado) existem só no cenário e nunca são buscados.
const SNO = { numero: "SNO-2026-0001", fornecedor: "Fornecedora Sintética Ltda", fornecedor_cnpj: "12345678000190", categoria: "producao", valor: 4321.09, cliente: "Marca Sintética", pais: "BR", status: "Ativa" };
const SNO2 = { ...SNO, numero: "SNO-2026-0002", fornecedor: "Outro Fornecedor SA", valor: 777.77 };
function montar(over: Partial<Deps> = {}) {
  const enviados: Mensagem[] = []; const registros: Registro[] = [];
  let caller: string | null = "nick@redesnack.com.br";
  const deps: Deps = {
    smtpConfigurado: () => true,
    emailDoToken: async () => caller,
    listarUsuarios: async () => USUARIOS,
    orcamentoExiste: async (id) => id === "ORC-1",
    snorderAtiva: async (o, n) => (o === "ORC-1" && n === SNO.numero ? { ...SNO } : o === "ORC-1" && n === SNO2.numero ? { ...SNO2 } : null),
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

test("fluxo antigo: só usuários cadastrados; externo continua recusado; anexo do cliente segue igual", async () => {
  const m = montar();
  let r = await m.chamar({ ...base, para: ["dev@redesnack.com.br"] });
  assert.equal(r.status, 200); assert.equal(m.enviados.length, 1);
  assert.equal(m.enviados[0].anexo.base64, PDF); assert.equal(m.enviados[0].anexo.nome, "SOW-1.pdf");
  assert.deepEqual(m.registros[0].externos, []); assert.equal(m.registros[0].snorder_numero, null);
  assert.match(m.enviados[0].texto, /Não responda esse email/);
  r = await m.chamar({ ...base, para: ["fornecedor@empresa.com"] });
  assert.equal(r.status, 400); assert.equal(r.body.error, "destinatario_nao_cadastrado");
  r = await m.chamar({ ...base, para: ["dev@redesnack.com.br", "fornecedor@empresa.com"], fornecedor: undefined });
  assert.equal(r.body.error, "destinatario_nao_cadastrado"); assert.equal(m.enviados.length, 1);
  // fluxo antigo continua exigindo assunto, texto e PDF
  assert.equal((await m.chamar({ ...base, para: ["dev@redesnack.com.br"], assunto: "" })).body.error, "assunto_vazio");
  assert.equal((await m.chamar({ ...base, para: ["dev@redesnack.com.br"], pdfBase64: "" })).body.error, "anexo_invalido");
});
test("fornecedor: envia com confirmação, registra externos + snorder, rodapé fala da formalização (não da SOW)", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, para: ["dev@redesnack.com.br"], fornecedor: forn() });
  assert.equal(r.status, 200); assert.deepEqual(r.body.externos, ["fornecedor@empresa.com"]);
  assert.deepEqual(m.enviados[0].para, ["dev@redesnack.com.br", "fornecedor@empresa.com"]);
  assert.match(m.enviados[0].texto, /Dúvidas: financeiro@redesnack.com.br/); assert.doesNotMatch(m.enviados[0].texto, /Não responda/);
  assert.doesNotMatch(m.enviados[0].texto + m.enviados[0].html, /SOW/);
  assert.deepEqual(m.registros[0].externos, ["fornecedor@empresa.com"]); assert.equal(m.registros[0].snorder_numero, "SNO-2026-0001");
  assert.equal(m.registros[0].status, "enviado"); assert.equal(m.registros[0].anexo_nome, "Formalizacao-SNO-2026-0001.pdf");
});
test("fornecedor sozinho (sem usuários internos) vale, mesmo sem assunto/texto/anexo do navegador", async () => {
  const m = montar();
  const r = await m.chamar({ orcamentoId: "ORC-1", fornecedor: forn() });
  assert.equal(r.status, 200); assert.deepEqual(m.enviados[0].para, ["fornecedor@empresa.com"]);
});
test("dry-run não envia nem registra", async () => {
  const m = montar();
  const r = await m.chamar({ ...base, fornecedor: forn(), dryRun: true });
  assert.equal(r.status, 200); assert.equal(r.body.dryRun, true); assert.deepEqual(r.body.externos, ["fornecedor@empresa.com"]);
  assert.equal(r.body.anexo, "Formalizacao-SNO-2026-0001.pdf");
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
  ];
  for (const [nome, over, st, err] of casos) { const r = await m.chamar({ ...base, ...over }); assert.equal(r.status, st, nome); assert.equal(r.body.error, err, nome); }
  assert.equal(m.enviados.length, 0); assert.equal(m.registros.length, 0);
});
test("snorder devolvida com status diferente de Ativa é recusada", async () => {
  const m = montar({ snorderAtiva: async () => ({ ...SNO, status: "Cancelada" }) });
  const r = await m.chamar({ ...base, fornecedor: forn() });
  assert.equal(r.body.error, "fornecedor_snorder_invalida"); assert.equal(m.enviados.length, 0);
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

// ---------- conteúdo: o fornecedor só recebe a própria formalização ----------
const OUT = "/workspace/snorder-nf-appsscript/check";
function textoPdf(b64: string, nome: string): string {
  mkdirSync(OUT, { recursive: true });
  const p = OUT + "/" + nome;
  writeFileSync(p, Buffer.from(b64, "base64"));
  return execFileSync("pdftotext", ["-layout", p, "-"]).toString();
}
// valores/campos internos distintos do cenário sintético
const INTERNOS: [string, RegExp][] = [
  ["valor aprovado do orçamento (R$ 987.654,32)", /987[.\s]?654,32|987654/],
  ["preço do cliente (R$ 123.456,78)", /123[.\s]?456,78|123456/],
  ["saldo (R$ 55.555,55)", /55[.\s]?555,55|55555/],
  ["margem (31,7%)", /31,7|margem/i],
  ["título/conteúdo da SOW", /SOW|STATEMENT OF WORK|Escopo do trabalho|carta orçamento/i],
  ["observação interna", /NOTA-INTERNA|observaç(ão|ões) interna/i],
  ["nº do job / orçamento", /\bJOB\b|orçamento n|ORC-1\b|\b4242\b/i],
  ["outra Snorder", /SNO-2026-0002/],
  ["outro fornecedor", /Outro Fornecedor/],
  ["valor de outra Snorder", /777,77/],
  ["saldo da categoria", /saldo/i],
];
test("PDF e e-mail do fornecedor não trazem nenhum campo interno, mesmo com o navegador mandando a SOW e texto interno", async () => {
  const m = montar();
  const sowPdf = Buffer.from("%PDF-1.4\nSOW STATEMENT OF WORK Cliente Marca Sintética Valor aprovado R$ 987.654,32 Preço do cliente R$ 123.456,78\n").toString("base64");
  const r = await m.chamar({
    orcamentoId: "ORC-1", para: [], fornecedor: forn(),
    assunto: "Formalização ORC-1 - JOB 4242 - valor aprovado R$ 987.654,32",
    texto: "SOW em anexo. Valor aprovado R$ 987.654,32. Preço do cliente R$ 123.456,78. Saldo R$ 55.555,55. Margem 31,7%. NOTA-INTERNA. Outras: SNO-2026-0002 Outro Fornecedor SA R$ 777,77.",
    arquivo: "SOW-ORC-1.pdf", pdfBase64: sowPdf,
  });
  assert.equal(r.status, 200);
  const msg = m.enviados[0];
  assert.notEqual(msg.anexo.base64, sowPdf, "o anexo do navegador não pode ser usado");
  assert.equal(msg.anexo.nome, "Formalizacao-SNO-2026-0001.pdf");
  const pdfTxt = textoPdf(msg.anexo.base64, "formalizacao-fornecedor-teste.pdf");
  const emailTxt = msg.assunto + "\n" + msg.texto + "\n" + msg.html;
  assert.ok(Buffer.from(msg.anexo.base64, "base64").subarray(0, 5).toString() === "%PDF-", "anexo é PDF");
  for (const [nome, re] of INTERNOS) {
    assert.doesNotMatch(pdfTxt, re, "PDF contém " + nome);
    assert.doesNotMatch(emailTxt, re, "e-mail contém " + nome);
  }
  // e traz o que é do fornecedor
  for (const [onde, txt] of [["PDF", pdfTxt], ["e-mail", msg.texto]] as const) {
    for (const esperado of ["Fornecedora Sintética Ltda", "12.345.678/0001-90", "SNO-2026-0001", "R$ 4.321,09", "https://pagamento.redesnack.com.br", "financeiro@redesnack.com.br", "Produção"]) assert.ok(txt.includes(esperado), onde + " sem " + esperado);
  }
  assert.equal(msg.assunto, "Formalização - Snorder SNO-2026-0001");
  console.log("---- texto extraído do PDF do fornecedor ----\n" + pdfTxt + "---- texto do e-mail ----\n" + msg.texto);
});
test("cada fornecedor recebe a própria Snorder (a segunda não vaza para a primeira)", async () => {
  const m = montar();
  await m.chamar({ orcamentoId: "ORC-1", fornecedor: forn({ snorder: "SNO-2026-0002" }) });
  const t = textoPdf(m.enviados[0].anexo.base64, "formalizacao-fornecedor-teste-2.pdf");
  assert.ok(t.includes("SNO-2026-0002") && t.includes("Outro Fornecedor SA") && t.includes("R$ 777,77"));
  assert.ok(!t.includes("SNO-2026-0001") && !t.includes("Fornecedora Sintética") && !t.includes("4.321,09"));
});
test("PDF do fornecedor em Portugal usa € e sem CNPJ não mostra a linha", async () => {
  const m = montar({ snorderAtiva: async () => ({ ...SNO, pais: "PT", fornecedor_cnpj: null, valor: 1234.5 }) });
  await m.chamar({ orcamentoId: "ORC-1", fornecedor: forn() });
  const t = textoPdf(m.enviados[0].anexo.base64, "formalizacao-fornecedor-teste-pt.pdf");
  assert.ok(t.includes("€ 1.234,50") || t.includes("€ 1 234,50"), t); assert.ok(!t.includes("CNPJ"));
});
