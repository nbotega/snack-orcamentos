// Formalização do FORNECEDOR (Nick, 14/12/2026): o fornecedor recebe SÓ a formalização da própria Snorder.
// Este módulo monta, no SERVIDOR, o PDF e o texto do e-mail a partir dos dados da Snorder lidos do banco.
// Nada que o navegador manda (assunto, mensagem, anexo SOW) entra no e-mail do fornecedor.
//
// O que entra: fornecedor (nome e CNPJ, se cadastrado), nº da Snorder, cliente (já aparece no PDF da Snorder que vai ao fornecedor),
// categoria/escopo, valor da contratação com o fornecedor e as instruções de NF (link mascarado + financeiro@).
// O que NUNCA entra: SOW, valor aprovado do orçamento, preço do cliente, saldo, margem, outras Snorders, nº do job, observações internas.

import { LOGO_SNACK_W, LOGO_SNACK_H, LOGO_SNACK_RGB_FLATE_B64, LOGO_SNACK_ALPHA_FLATE_B64 } from "./logo_snack_pdf.ts";

export const NF_FORM_URL_MASCARADO = "https://pagamento.redesnack.com.br";
export const NF_EMAIL_FINANCEIRO_FORN = "financeiro@redesnack.com.br";

export interface SnorderFornecedor {
  numero: string; fornecedor: string | null; fornecedor_cnpj: string | null; categoria: string | null;
  valor: number | string | null; cliente: string | null; pais: string | null; status: string | null;
}

const CATEGORIAS: Record<string, string> = { cache: "Cachê", producao: "Produção", midia: "Mídia", frila: "Freela" };

const limpa = (s: unknown) => String(s ?? "").replace(/[\r\n\t\u0000-\u001f\u2028\u2029]+/g, " ").replace(/\s{2,}/g, " ").trim();

export function cnpjFmt(v: unknown): string {
  const d = String(v ?? "").replace(/\D/g, "");
  return d.length === 14 ? d.replace(/^(\d{2})(\d{3})(\d{3})(\d{4})(\d{2})$/, "$1.$2.$3/$4-$5") : "";
}

export function valorFmt(v: unknown, pais: string | null): string {
  const n = Number(v) || 0;
  const pt = pais === "PT";
  const s = n.toFixed(2).split(".");
  s[0] = s[0].replace(/\B(?=(\d{3})+(?!\d))/g, pt ? "\u00a0" : ".");
  return (pt ? "€ " : "R$ ") + s[0] + "," + s[1];
}

export interface ConteudoFornecedor {
  numero: string; fornecedor: string; cnpj: string; cliente: string; categoria: string; valor: string;
  linhas: [string, string][]; condicoes: string[]; nf: string[];
}

export function montarConteudo(s: SnorderFornecedor): ConteudoFornecedor {
  const numero = limpa(s.numero);
  const fornecedor = limpa(s.fornecedor) || "Fornecedor";
  const cnpj = cnpjFmt(s.fornecedor_cnpj);
  const cliente = limpa(s.cliente);
  const categoria = CATEGORIAS[String(s.categoria ?? "")] ?? limpa(s.categoria);
  const valor = valorFmt(s.valor, s.pais);
  const linhas: [string, string][] = [["Fornecedor", fornecedor]];
  if (cnpj) linhas.push(["CNPJ", cnpj]);
  linhas.push(["Snorder nº", numero]);
  if (cliente) linhas.push(["Cliente", cliente]);
  if (categoria) linhas.push(["Serviço / escopo", categoria + ", conforme combinado com a Snack para esta contratação."]);
  linhas.push(["Valor da contratação", valor]);
  const condicoes = [
    "Pagamento conforme o combinado com a Snack para esta contratação (valor acima), após o recebimento e a aprovação da Nota Fiscal.",
    "Se o pagamento for em parcelas, cada parcela tem a sua própria NF, sempre com o mesmo nº de Snorder.",
  ];
  const nf = [
    "1) Emita a NF com o valor combinado.",
    "2) Envie a NF pelo formulário oficial: " + NF_FORM_URL_MASCARADO,
    '3) No campo "Nº da Snorder", informe ' + numero + ".",
    "4) Pagamento em parcelas: uma NF por parcela, sempre com o mesmo nº.",
    "5) Dúvidas: " + NF_EMAIL_FINANCEIRO_FORN,
  ];
  return { numero, fornecedor, cnpj, cliente, categoria, valor, linhas, condicoes, nf };
}

export function assuntoFornecedor(s: SnorderFornecedor): string {
  return "Formalização - Snorder " + limpa(s.numero);
}

export function textoFornecedor(s: SnorderFornecedor): string {
  const c = montarConteudo(s);
  return [
    "Olá, " + c.fornecedor + "!", "",
    "Segue a formalização da sua contratação com a Snack (Snorder " + c.numero + "), também em PDF anexo.", "",
    ...c.linhas.map(([k, v]) => k + ": " + v), "",
    "Condições de pagamento:", ...c.condicoes.map((t) => "- " + t), "",
    "Como enviar a Nota Fiscal:", ...c.nf, "",
    "Obrigado!",
  ].join("\n");
}

// base64 -> string binária (1 caractere = 1 byte), para embutir streams comprimidos no PDF
function binDe(b64: string): string { return atob(b64); }

// ---------------- PDF mínimo (fontes padrão Helvetica, WinAnsi) ----------------
const WINANSI_EXTRA: Record<string, number> = {
  "\u20ac": 0x80, "\u201a": 0x82, "\u0192": 0x83, "\u201e": 0x84, "\u2026": 0x85, "\u2020": 0x86, "\u2021": 0x87, "\u02c6": 0x88,
  "\u2030": 0x89, "\u0160": 0x8a, "\u2039": 0x8b, "\u0152": 0x8c, "\u017d": 0x8e, "\u2018": 0x91, "\u2019": 0x92, "\u201c": 0x93,
  "\u201d": 0x94, "\u2022": 0x95, "\u2013": 0x96, "\u2014": 0x97, "\u02dc": 0x98, "\u2122": 0x99, "\u0161": 0x9a, "\u203a": 0x9b,
  "\u0153": 0x9c, "\u017e": 0x9e, "\u0178": 0x9f,
};
function winAnsi(s: string): number[] {
  const out: number[] = [];
  for (const ch of s.normalize("NFC")) {
    const c = ch.codePointAt(0)!;
    if (c >= 0x20 && c <= 0x7e) out.push(c);
    else if (c >= 0xa0 && c <= 0xff) out.push(c);
    else if (WINANSI_EXTRA[ch] != null) out.push(WINANSI_EXTRA[ch]);
    else if (c === 0xa0) out.push(0x20);
    else out.push(0x3f); // '?'
  }
  return out;
}
function pdfStr(s: string): string {
  let r = "(";
  for (const b of winAnsi(s)) {
    if (b === 0x28 || b === 0x29 || b === 0x5c) r += "\\" + String.fromCharCode(b);
    else if (b < 0x20 || b > 0x7e) r += "\\" + b.toString(8).padStart(3, "0");
    else r += String.fromCharCode(b);
  }
  return r + ")";
}
// largura aproximada (Helvetica ≈ 0.52 em médio; negrito um pouco mais)
const largura = (s: string, tam: number, negrito: boolean) => winAnsi(s).length * tam * (negrito ? 0.56 : 0.52);
function quebrar(s: string, tam: number, negrito: boolean, max: number): string[] {
  const palavras = s.split(" "); const out: string[] = []; let atual = "";
  for (const p of palavras) {
    const t = atual ? atual + " " + p : p;
    if (largura(t, tam, negrito) <= max) atual = t;
    else { if (atual) out.push(atual); atual = p; }
  }
  if (atual) out.push(atual);
  return out.length ? out : [""];
}

export function gerarPdfFornecedor(s: SnorderFornecedor): Uint8Array {
  const c = montarConteudo(s);
  const ops: string[] = [];
  const texto = (x: number, y: number, t: string, tam: number, negrito = false, cor = "0 0 0") =>
    ops.push("BT /" + (negrito ? "F2" : "F1") + " " + tam + " Tf " + cor + " rg " + x.toFixed(1) + " " + y.toFixed(1) + " Td " + pdfStr(t) + " Tj ET");
  const linha = (x1: number, y1: number, x2: number, y2: number, cor: string, w: number) =>
    ops.push(cor + " RG " + w + " w " + x1 + " " + y1.toFixed(1) + " m " + x2 + " " + y2.toFixed(1) + " l S");
  const ROXO = "0.31 0.07 0.88";
  const M = 54, DIR = 541, LARG = DIR - M;
  let y = 790;
  // logo oficial Snack (o mesmo do PDF da Snorder), no lugar da palavra "snack"
  const logoW = 124, logoH = logoW * LOGO_SNACK_H / LOGO_SNACK_W;
  ops.push("q " + logoW.toFixed(2) + " 0 0 " + logoH.toFixed(2) + " " + M + " " + (y - 6).toFixed(2) + " cm /Im1 Do Q");
  texto(DIR - largura("FORMALIZAÇÃO DO FORNECEDOR", 11, true), y + 12, "FORMALIZAÇÃO DO FORNECEDOR", 11, true, ROXO);
  texto(DIR - largura("Snorder " + c.numero, 13, true), y - 5, "Snorder " + c.numero, 13, true, "0.07 0.07 0.07");
  y -= 18; linha(M, y, DIR, y, ROXO, 2.2);
  y -= 40; texto(M, y, "FORMALIZAÇÃO DA CONTRATAÇÃO", 14, true);
  y -= 26;
  for (const [k, v] of c.linhas) {
    const partes = quebrar(v, 11, k === "Valor da contratação", LARG - 150);
    texto(M, y, k.toUpperCase(), 8.5, true, "0.4 0.4 0.4");
    for (const p of partes) { texto(M + 150, y, p, k === "Valor da contratação" ? 13 : 11, k === "Valor da contratação"); y -= 15; }
    y -= 3; linha(M, y + 6, DIR, y + 6, "0.87 0.87 0.87", 0.5); y -= 8;
  }
  y -= 10; texto(M, y, "CONDIÇÕES DE PAGAMENTO", 10, true, ROXO); y -= 16;
  for (const t of c.condicoes) for (const p of quebrar(t, 10, false, LARG - 12)) { texto(M + (p === quebrar(t, 10, false, LARG - 12)[0] ? 0 : 12), y, (p === quebrar(t, 10, false, LARG - 12)[0] ? "• " : "") + p, 10); y -= 14; }
  y -= 10;
  // caixa das instruções de NF
  const nfLinhas = c.nf.flatMap((t) => quebrar(t, 10, false, LARG - 24));
  const alt = 30 + nfLinhas.length * 14;
  ops.push("0.31 0.07 0.88 RG 0.8 w " + M + " " + (y - alt).toFixed(1) + " " + LARG + " " + alt.toFixed(1) + " re S");
  texto(M + 12, y - 18, "Como enviar a Nota Fiscal", 11, true, ROXO);
  let yy = y - 34;
  for (const p of nfLinhas) { texto(M + 12, yy, p, 10, false, p.includes(NF_FORM_URL_MASCARADO) ? ROXO : "0.13 0.13 0.13"); yy -= 14; }
  y = y - alt - 40;
  texto(M, 60, "Snack · Snorder " + c.numero, 8, false, "0.5 0.5 0.5");
  texto(DIR - largura("Documento da contratação do fornecedor", 8, false), 60, "Documento da contratação do fornecedor", 8, false, "0.5 0.5 0.5");
  linha(M, 72, DIR, 72, "0.87 0.87 0.87", 0.5);

  const conteudo = ops.join("\n");
  const objs = [
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 5 0 R /F2 6 0 R >> /XObject << /Im1 8 0 R >> >> /Contents 4 0 R >>",
    "<< /Length " + conteudo.length + " >>\nstream\n" + conteudo + "\nendstream",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>",
    "<< /Title " + pdfStr("Formalização Snorder " + c.numero) + " /Creator " + pdfStr("Snack Orçamentos") + " >>",
    "<< /Type /XObject /Subtype /Image /Width " + LOGO_SNACK_W + " /Height " + LOGO_SNACK_H + " /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /SMask 9 0 R /Length " + binDe(LOGO_SNACK_RGB_FLATE_B64).length + " >>\nstream\n" + binDe(LOGO_SNACK_RGB_FLATE_B64) + "\nendstream",
    "<< /Type /XObject /Subtype /Image /Width " + LOGO_SNACK_W + " /Height " + LOGO_SNACK_H + " /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode /Length " + binDe(LOGO_SNACK_ALPHA_FLATE_B64).length + " >>\nstream\n" + binDe(LOGO_SNACK_ALPHA_FLATE_B64) + "\nendstream",
  ];
  let pdf = "%PDF-1.4\n%\xe2\xe3\xcf\xd3\n";
  const offs: number[] = [];
  objs.forEach((o, i) => { offs.push(pdf.length); pdf += (i + 1) + " 0 obj\n" + o + "\nendobj\n"; });
  const xref = pdf.length;
  pdf += "xref\n0 " + (objs.length + 1) + "\n0000000000 65535 f \n" + offs.map((o) => String(o).padStart(10, "0") + " 00000 n \n").join("");
  pdf += "trailer\n<< /Size " + (objs.length + 1) + " /Root 1 0 R /Info 7 0 R >>\nstartxref\n" + xref + "\n%%EOF\n";
  const bytes = new Uint8Array(pdf.length);
  for (let i = 0; i < pdf.length; i++) bytes[i] = pdf.charCodeAt(i) & 0xff;
  return bytes;
}

export function base64De(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x2000) s += String.fromCharCode(...bytes.subarray(i, i + 0x2000));
  return btoa(s);
}
export function nomeArquivoFornecedor(numero: string): string {
  return "Formalizacao-" + limpa(numero).replace(/[^A-Za-z0-9-]/g, "") + ".pdf";
}
