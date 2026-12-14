# Snorder × NF (14/12/2026)

Pedido do Nick (Financeiro): ligar cada NF de fornecedor à sua Snorder (SNO-AAAA-NNNN).

## Banco (Supabase, só via migration)
- `migrations/2026-12-14_snorder_nfs.sql` (aplicada em produção como `snorder_nfs`):
  - `snorders.fornecedor_cnpj` (opcional, 14 dígitos) para conferir o CNPJ da NF.
  - `snorder_nfs`: uma linha por NF recebida pelo formulário oficial (origem `db_fornecedores` + id da linha), com valor, CNPJ, datas, status (NF recebida / Aprovada / Reprovada / Paga), alertas (`saldo_excedido`, `cnpj_diferente`, `fornecedor_diferente`) e saldo antes da NF. RLS: só leitura para financeiro/admin (tudo) e para quem tem acesso a orçamentos do país (o job). Escrita só pelas funções.
  - `integracao_segredos` (hash SHA-256 do segredo compartilhado; RLS sem políticas, sem acesso para anon/authenticated) e `integracao_falhas` (tentativas com segredo errado; 20 falhas em 15 min por IP bloqueiam).
  - RPCs para o Apps Script (anon + segredo): `nf_snorder_consultar`, `nf_snorder_registrar`, `nf_snorder_status`, `nf_snorder_sem_nf`. Retornam só campos mínimos (cliente, projeto, fornecedor, job, saldo restante).
  - RPCs para o app (authenticated): `snorder_definir_cnpj`, `snorder_nf_marcar_paga` (financeiro/admin).
- Migration `snorder_nf_segredo_hash` (só em produção, fora do repo): grava o hash do segredo. Para trocar o segredo, nova migration com o novo hash (nunca o segredo em si).

## Regras
- Snorder inexistente ou cancelada: o formulário recusa.
- Valor acima do saldo, CNPJ ou fornecedor diferente: a NF entra com alerta (não bloqueia).
- Uma Snorder por contratação; várias NFs (parcelas) por Snorder.
- NF sem Snorder é permitida e marcada "sem Snorder" na planilha (não vai para o banco).
- Status "Paga" nunca volta para trás por sincronização.

## App (index.html)
- Aba Snorder: linha Faturado/Pago/Saldo e alertas no card, botões NFs / Instruções NF / CNPJ; painel com Previsto × Faturado × Pago, saldo, parcelas e status, link da carta orçamento; "Marcar como paga" (financeiro/admin).
- Financeiro (não admin) vê a aba Snorder em modo leitura.
- Detalhe do orçamento: bloco "Snorders e NFs deste job" (só leitura).
- Realizado × Orçado: bloco "Snorders × NFs por job" (só financeiro e admins), separado dos totais importados.
- PDF da Snorder e Formalização: procedimento de envio da NF com o link oficial do formulário (V1).
- Deep links: `#/snorder/SNO-AAAA-NNNN` e `#/carta/<id>` (o hash agora é lido antes de entrar(), o que também conserta `#/anexo/...`).

## Apps Script (RECEBIMENTO NFs OFICIAL)
Ver PASSO-A-PASSO.md da cópia do financeiro. Segredo fica em Script Properties (`SNORDER_SEGREDO`), nunca no código.
