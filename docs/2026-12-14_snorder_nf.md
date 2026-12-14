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

## Atualização 14/12 (respostas do Nick)
- **Link do formulário**: o texto de Formalização, o PDF da Snorder e o botão "Instruções NF" agora usam o link mascarado `https://pagamento.redesnack.com.br` (redireciona para a implantação V1 do Apps Script). O endereço `/exec` não aparece mais no app. Constante única: `NF_FORM_URL` (index.html).
- **Formalização, duas maneiras** (convivem):
  - (a) o time encaminha o PDF + instruções, como antes (texto da Formalização e botão "Instruções NF" → "Abrir no e-mail"/"Copiar texto");
  - (b) **envio direto ao fornecedor**: no modal da Formalização, caixa "Enviar também direto ao fornecedor (e-mail fora da Snack)" (aparece para Financeiro, administradores e quem tem a aba Snorder, quando o orçamento tem Snorder ativa). Escolhe-se a Snorder, digita-se **um** e-mail, o app mostra o destinatário na tela e abre um aviso de confirmação ("este e-mail vai sair da Snack para um endereço EXTERNO…") antes de enviar. Nada é enviado sem o clique em Enviar + OK no aviso.
  - O texto padrão do fornecedor é o das Instruções da Snorder escolhida (o texto automático da Formalização lista todas as Snorders do job e **não** pode ir ao fornecedor: a mensagem não pode citar outra Snorder; o app e o servidor bloqueiam).
  - Anexo: o PDF da SOW do orçamento (o mesmo da Formalização). O aviso do app lembra disso.
- **Edge Function `formalizacao-mail`** (v5): a regra "só usuários ativos do cadastro" continua para tudo. Única exceção: `body.fornecedor = { email, snorder, confirmado: true }`, aceita só se (1) quem chama é admin, Financeiro ou tem a aba `snorder`; (2) `confirmado === true` (o app só manda depois do OK no aviso); (3) a Snorder está **Ativa** e é do orçamento informado; (4) um único e-mail válido; (5) assunto/texto não citam outra Snorder. Mesmos limites de antes (20 destinatários, PDF ≤ 5 MB, 20 envios/hora). Rodapé do e-mail externo: "Dúvidas: financeiro@redesnack.com.br" (em vez de "Não responda"). Registro em `formalizacao_envios` (colunas novas `externos` e `snorder_numero`, migration `2026-12-14_formalizacao_envios_externos.sql`).
- **Testes**: `node --test supabase/functions/formalizacao-mail/handler.test.ts` (9 testes, transporte falso: nenhum e-mail real).
- **Painel Snorder × NF — acesso (decisão do Nick)**: continua visível para quem tem acesso a orçamentos no país (RLS por país), **sem controle por job por enquanto**. Financeiro/admin continuam vendo tudo. Se um dia for preciso restringir por job, é uma mudança de política RLS em `snorder_nfs` (não precisa mexer no app).
- **Apps Script**: o campo "Nº da Snorder" é **opcional** (vazio ou "Sem Snorder" passam; só a planilha marca "SEM SNORDER (classificar)"). As colunas novas ficam no fim de `db_fornecedores`; R/S/T de `backlog fornecedores` não são tocadas (ver PASSO-A-PASSO.md da cópia do financeiro).


## Atualização 14/12 (Nick): o fornecedor recebe SÓ a formalização da própria Snorder
- No envio "direto ao fornecedor", o **servidor** (`formalizacao-mail`) ignora o assunto, a mensagem e o anexo (SOW) que o navegador manda e monta ele mesmo o assunto, o texto e o PDF a partir da Snorder lida do banco (`fornecedor_pdf.ts`). A SOW nunca é anexada nesse fluxo.
- O PDF/e-mail do fornecedor traz: fornecedor (nome e CNPJ, se cadastrado), nº da Snorder, cliente (já aparece no PDF da Snorder entregue ao fornecedor), serviço/escopo (categoria), valor da contratação com o fornecedor, condições de pagamento (genéricas: conforme combinado; parcelas = uma NF por parcela) e as instruções de NF com `https://pagamento.redesnack.com.br` e financeiro@.
- Não traz: SOW, valor aprovado do orçamento, preço do cliente, saldo, margem, outras Snorders, nº do job, observações internas.
- O app não envia mais a SOW/assunto/mensagem nesse fluxo e o aviso de confirmação explica o que o fornecedor recebe. Pessoas da Snack marcadas no mesmo envio recebem essa mesma versão do fornecedor.
- Testes: `node --test supabase/functions/formalizacao-mail/handler.test.ts` (12 testes; extrai o texto do PDF com pdftotext e confere que nada interno aparece).
