#!/usr/bin/env node
/**
 * Importa linhas exportadas da aba "db_fornecedores" da planilha oficial de Recebimento de NFs
 * para a tabela de protótipo public.nf_recebimento_proto (SOMENTE LEITURA da planilha).
 *
 * Uso:
 *   SUPABASE_ORC_ACCESS_TOKEN=... node scripts/import_recebimento_nfs_proto.mjs /tmp/db_fornecedores_rows.json
 *
 * Idempotente: faz upsert por origem_chave e preserva decisões já tomadas no protótipo
 * (quando decisao_origem = 'prototipo').
 */
import fs from "node:fs";

const inputPath = process.argv[2];
if (!inputPath) {
  console.error("Uso: node scripts/import_recebimento_nfs_proto.mjs <caminho-json>");
  process.exit(1);
}
const token = process.env.SUPABASE_ORC_ACCESS_TOKEN;
if (!token) {
  console.error("Falta SUPABASE_ORC_ACCESS_TOKEN no ambiente.");
  process.exit(1);
}
const PROJECT_REF = "jibstoejwfvpzlhymoxe";

const raw = JSON.parse(fs.readFileSync(inputPath, "utf8"));
const rows = raw.rows || [];

function cleanStr(v, max = 500) {
  const s = String(v ?? "").trim();
  return s ? s.slice(0, max) : null;
}

function parseValor(v) {
  const s = String(v ?? "").trim();
  if (!s) return null;
  // Remove R$, spaces
  let t = s.replace(/[R$\s]/g, "");
  // pt-BR format: 14.251,81 -> 14251.81
  if (t.includes(",") && t.includes(".")) {
    if (t.lastIndexOf(",") > t.lastIndexOf(".")) t = t.replace(/\./g, "").replace(",", ".");
    else t = t.replace(/,/g, "");
  } else if (t.includes(",")) {
    t = t.replace(",", ".");
  }
  const n = Number(t);
  if (!Number.isFinite(n) || Math.abs(n) >= 1e12) return null;
  return Math.round(n * 100) / 100;
}

function parseDateBR(v) {
  const s = String(v ?? "").trim();
  if (!s) return null;
  let m = s.match(/^(\d{1,2})[\/\-](\d{1,2})[\/\-](\d{4})/);
  if (m) {
    const dd = Number(m[1]), mm = Number(m[2]), yyyy = Number(m[3]);
    if (yyyy >= 2000 && yyyy <= 2100 && mm >= 1 && mm <= 12 && dd >= 1 && dd <= 31) {
      const dt = new Date(Date.UTC(yyyy, mm - 1, dd));
      if (dt.getUTCDate() === dd && dt.getUTCMonth() + 1 === mm) {
        return `${yyyy}-${String(mm).padStart(2, "0")}-${String(dd).padStart(2, "0")}`;
      }
    }
  }
  m = s.match(/^(\d{4})-(\d{2})-(\d{2})/);
  if (m) return `${m[1]}-${m[2]}-${m[3]}`;
  return null;
}

function parseTimestampBR(v) {
  const s = String(v ?? "").trim();
  if (!s) return null;
  // "22-04-2023 16:26:30" or "22/04/2023 16:26:30"
  const m = s.match(/^(\d{1,2})[\/\-](\d{1,2})[\/\-](\d{4})(?:\s+(\d{1,2}):(\d{2})(?::(\d{2}))?)?/);
  if (m) {
    const dd = String(Number(m[1])).padStart(2, "0");
    const mm = String(Number(m[2])).padStart(2, "0");
    const yyyy = m[3];
    const hh = String(Number(m[4] || 0)).padStart(2, "0");
    const mi = String(Number(m[5] || 0)).padStart(2, "0");
    const ss = String(Number(m[6] || 0)).padStart(2, "0");
    if (Number(mm) >= 1 && Number(mm) <= 12 && Number(dd) >= 1 && Number(dd) <= 31) {
      return `${yyyy}-${mm}-${dd}T${hh}:${mi}:${ss}-03:00`;
    }
  }
  return null;
}

function mapStatus(aceitoRaw) {
  const a = String(aceitoRaw ?? "").trim().toUpperCase();
  if (!a) return "pendente";
  if (a === "SIM" || a === "RISCO SACADO") return "aceita";
  if (a.startsWith("N")) return "recusada";
  return "pendente";
}

function sqlLit(v) {
  if (v === null || v === undefined) return "NULL";
  if (typeof v === "number") return Number.isFinite(v) ? String(v) : "NULL";
  return "'" + String(v).replace(/'/g, "''") + "'";
}

const seen = new Map();
const records = [];
let unmappedDates = 0, unmappedValores = 0;

for (let i = 0; i < rows.length; i++) {
  const r = rows[i];
  const lineNum = i + 2; // 1-based sheet row (row 1 = header)
  const rawId = cleanStr(r[0], 60) || `ROW-${lineNum}`;
  const count = seen.get(rawId) || 0;
  seen.set(rawId, count + 1);
  const origem_chave = count === 0 ? rawId : `${rawId}#L${lineNum}`;

  const valor = parseValor(r[4]);
  if (r[4] && String(r[4]).trim() && valor === null) unmappedValores++;

  const dtVenc = parseDateBR(r[3]);
  const dtEm = parseDateBR(r[7]);
  const dtUlt = parseDateBR(r[8]);
  const dtPago = parseDateBR(r[28]);
  if ((r[3] && String(r[3]).trim() && !dtVenc) || (r[7] && String(r[7]).trim() && !dtEm)) unmappedDates++;

  const cnpjDigits = String(r[9] ?? "").replace(/\D/g, "");
  const aceito = cleanStr(r[17], 40);

  records.push({
    origem_chave,
    origem_id: rawId,
    planilha_linha: lineNum,
    nome_remetente: cleanStr(r[1], 200),
    talento: cleanStr(r[2], 200),
    data_vencimento: dtVenc,
    data_vencimento_raw: cleanStr(r[3], 40),
    valor,
    valor_raw: cleanStr(r[4], 40),
    job: cleanStr(r[5], 100),
    numero_nf: cleanStr(r[6], 80),
    data_emissao: dtEm,
    data_emissao_raw: cleanStr(r[7], 40),
    data_ultimo_dia_servico: dtUlt,
    cnpj: cnpjDigits || cleanStr(r[9], 30),
    razao_social: cleanStr(r[10], 250),
    arquivo_url: cleanStr(r[11], 600),
    uf_emissao: cleanStr(r[12], 10),
    email_remetente: cleanStr(r[13], 200),
    recebida_em: parseTimestampBR(r[14]),
    recebida_em_raw: cleanStr(r[14], 60),
    responsavel_interno: cleanStr(r[15], 200),
    retorno_resp_interno: cleanStr(r[16], 160),
    aceito_planilha: aceito,
    motivo_planilha: cleanStr(r[18], 1000),
    data_acao_planilha: cleanStr(r[19], 60),
    enviar_email_planilha: cleanStr(r[20], 40),
    enviado_em_planilha: cleanStr(r[21], 60),
    taskrow: cleanStr(r[22], 120),
    snorder_numero: cleanStr(r[23], 40),
    orcamento_snorder: cleanStr(r[24], 40),
    cliente_projeto_snorder: cleanStr(r[25], 250),
    categoria_snorder: cleanStr(r[26], 80),
    alerta_snorder: cleanStr(r[27], 250),
    pago_em: dtPago,
    sync_snorder: cleanStr(r[29], 120),
    status_proto: mapStatus(aceito),
    decisao_nota: cleanStr(r[18], 1000)
  });
}

const COLS = [
  "origem_chave","origem_id","planilha_linha","nome_remetente","talento",
  "data_vencimento","data_vencimento_raw","valor","valor_raw","job","numero_nf",
  "data_emissao","data_emissao_raw","data_ultimo_dia_servico","cnpj","razao_social",
  "arquivo_url","uf_emissao","email_remetente","recebida_em","recebida_em_raw",
  "responsavel_interno","retorno_resp_interno","aceito_planilha","motivo_planilha",
  "data_acao_planilha","enviar_email_planilha","enviado_em_planilha","taskrow",
  "snorder_numero","orcamento_snorder","cliente_projeto_snorder","categoria_snorder",
  "alerta_snorder","pago_em","sync_snorder","status_proto","decisao_nota"
];

async function runSql(query) {
  const res = await fetch(`https://api.supabase.com/v1/projects/${PROJECT_REF}/database/query`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ query })
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`HTTP ${res.status}: ${text.slice(0, 400)}`);
  return JSON.parse(text);
}

const BATCH = 200;
let upserted = 0;
for (let i = 0; i < records.length; i += BATCH) {
  const slice = records.slice(i, i + BATCH);
  const valuesSql = slice.map(rec => "(" + COLS.map(c => sqlLit(rec[c])).join(",") + ")").join(",\n");
  const sql = `
INSERT INTO public.nf_recebimento_proto (${COLS.join(",")})
VALUES
${valuesSql}
ON CONFLICT (origem_chave) DO UPDATE SET
  origem_id = EXCLUDED.origem_id,
  planilha_linha = EXCLUDED.planilha_linha,
  nome_remetente = EXCLUDED.nome_remetente,
  talento = EXCLUDED.talento,
  data_vencimento = CASE WHEN public.nf_recebimento_proto.vencimento_editado_proto THEN public.nf_recebimento_proto.data_vencimento ELSE EXCLUDED.data_vencimento END,
  data_vencimento_raw = CASE WHEN public.nf_recebimento_proto.vencimento_editado_proto THEN public.nf_recebimento_proto.data_vencimento_raw ELSE EXCLUDED.data_vencimento_raw END,
  valor = EXCLUDED.valor,
  valor_raw = EXCLUDED.valor_raw,
  job = EXCLUDED.job,
  numero_nf = EXCLUDED.numero_nf,
  data_emissao = EXCLUDED.data_emissao,
  data_emissao_raw = EXCLUDED.data_emissao_raw,
  data_ultimo_dia_servico = EXCLUDED.data_ultimo_dia_servico,
  cnpj = EXCLUDED.cnpj,
  razao_social = EXCLUDED.razao_social,
  arquivo_url = EXCLUDED.arquivo_url,
  uf_emissao = EXCLUDED.uf_emissao,
  email_remetente = EXCLUDED.email_remetente,
  recebida_em = EXCLUDED.recebida_em,
  recebida_em_raw = EXCLUDED.recebida_em_raw,
  responsavel_interno = EXCLUDED.responsavel_interno,
  retorno_resp_interno = EXCLUDED.retorno_resp_interno,
  aceito_planilha = EXCLUDED.aceito_planilha,
  motivo_planilha = EXCLUDED.motivo_planilha,
  data_acao_planilha = EXCLUDED.data_acao_planilha,
  enviar_email_planilha = EXCLUDED.enviar_email_planilha,
  enviado_em_planilha = EXCLUDED.enviado_em_planilha,
  taskrow = EXCLUDED.taskrow,
  snorder_numero = EXCLUDED.snorder_numero,
  orcamento_snorder = EXCLUDED.orcamento_snorder,
  cliente_projeto_snorder = EXCLUDED.cliente_projeto_snorder,
  categoria_snorder = EXCLUDED.categoria_snorder,
  alerta_snorder = EXCLUDED.alerta_snorder,
  pago_em = EXCLUDED.pago_em,
  sync_snorder = EXCLUDED.sync_snorder,
  status_proto = CASE WHEN public.nf_recebimento_proto.decisao_origem = 'prototipo' THEN public.nf_recebimento_proto.status_proto ELSE EXCLUDED.status_proto END,
  decisao_nota = CASE WHEN public.nf_recebimento_proto.decisao_origem = 'prototipo' THEN public.nf_recebimento_proto.decisao_nota ELSE EXCLUDED.decisao_nota END,
  importado_em = now(),
  atualizado_em = now();
`;
  await runSql(sql);
  upserted += slice.length;
}

const summary = await runSql(`SELECT status_proto, count(*)::int AS total FROM public.nf_recebimento_proto GROUP BY 1 ORDER BY 1`);
console.log(JSON.stringify({ upserted, unmappedDates, unmappedValores, summary }));
