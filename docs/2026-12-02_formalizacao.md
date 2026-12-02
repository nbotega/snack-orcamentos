# Formalização (SD-32) — e-mail com a SOW em PDF

## Como funciona
1. Botão **Formalização** na tela do orçamento (ao lado de "SOW") e na barra da própria carta.
2. O modal gera o PDF **no navegador**, a partir do mesmo `renderCarta()` da tela (com os `carta_overrides` já aplicados: valores, introdução, escopo, itens, subitens, nomes de linha) e das mesmas regras do `@media print` (fundo branco, texto preto, sem botões). Bibliotecas `html2canvas` e `jsPDF`, carregadas só ao abrir o modal, com SRI. O nome do arquivo e o link de pré-visualização aparecem no modal.
3. Destinatários: lista de `usuarios_acesso` (a mesma da tela Usuários), só usuários ativos, com busca (sem acento) e chips. Máximo de 20.
4. Assunto vem pronto: `Formalização - {nº do orçamento/JOB} - {cliente} - {projeto}` (editável). Mensagem em texto livre (obrigatória).
5. **Enviar** chama a Edge Function `formalizacao-mail` com o JWT do usuário logado.

## Segurança (tudo conferido no servidor — `supabase/functions/formalizacao-mail/handler.ts`)
- JWT do Supabase obrigatório (`verify_jwt = true` no gateway e `auth.getUser()` dentro da função); quem chama precisa estar em `usuarios_acesso` e ativo.
- Todo destinatário precisa existir em `usuarios_acesso` (ativo). E-mail de fora, formato "Nome <email>" ou vários numa string são recusados.
- Limites: 20 destinatários, PDF de até 5 MB (e precisa começar com `%PDF-`), mensagem de até 10.000 caracteres, 20 envios por hora por usuário.
- Assunto e nome do anexo sem quebra de linha (sem injeção de cabeçalho); o texto vai escapado no HTML do e-mail.
- Remetente: a conta SMTP da plataforma; `Reply-To` = quem enviou.
- Credenciais só em secrets da função; nada no repositório.

## Transporte de e-mail (nodemailer, não denomailer)
A função envia por SMTP com **nodemailer** (`supabase/functions/formalizacao-mail/smtp.ts`). O denomailer 1.6.0 (usado pelo `sc-mail`) quebra o MIME quando o **assunto tem acento e passa de ~74 caracteres codificados**: ele usa o codificador de *corpo* (quoted-printable com quebra `=\r\n` a cada 74 caracteres, até no meio de `=c3=a7`) no *cabeçalho* `Subject`; a linha de continuação fica sem espaço no começo, o cliente de e-mail acha que os cabeçalhos terminaram ali e mostra From/To/Date, os boundaries, o texto, o HTML e o PDF em base64 como corpo da mensagem. O nome do anexo também saía cru (acento e espaço sem aspas). Assuntos curtos do `sc-mail` escapam do problema; o `sc-mail` não foi alterado.

## Registro de envios
Migração `migrations/2026-12-02_formalizacao_envios.sql`: tabela `formalizacao_envios` (quem, quando, para quem, assunto, nome/tamanho do anexo, status, erro). Não guarda o PDF nem o texto. Só a função (service role) grava; só administradores leem; ninguém altera ou apaga pelo app. Sem a migração o envio funciona (o limite por hora fica sem contagem e o registro não é gravado — a resposta traz `registrado:false`).

## O que precisa existir no Supabase (projeto jibstoejwfvpzlhymoxe) para o envio funcionar
1. Rodar a migração acima.
2. Publicar a função: `supabase functions deploy formalizacao-mail` (verify_jwt ligado, que é o padrão) ou pelo conector do Supabase.
3. Secrets da função (Edge Functions > Secrets): `ORC_SMTP_USER` e `ORC_SMTP_PASS` (senha de app da conta remetente); opcionais `ORC_SMTP_HOST` (padrão `smtp.gmail.com`) e `ORC_SMTP_PORT` (padrão `465`).
   Sem os secrets a tela mostra "O e-mail da plataforma ainda não foi configurado".

## Teste sem enviar e-mail
`POST /functions/v1/formalizacao-mail` com `"dryRun": true` no corpo valida tudo (login, destinatários, limites, PDF) e responde `{ok:true,dryRun:true}` sem enviar nem registrar. A tela nunca manda `dryRun`.

## SOW (antiga "Carta Cliente") — 02/12
- "Carta Cliente" / "Carta pro Cliente" / "carta" passam a **SOW** em todo o texto visível (botões, título da tela, tooltips, mensagens, modal de Formalização, "Premissas"). Nomes internos (`renderCarta`, `carta_overrides`, rota `carta`, coluna `carta_ia`) **não mudaram**.
- Anexo do e-mail: `SOW-<número do orçamento>.pdf` (ex.: `SOW-C31894.pdf`). "Imprimir / PDF" também sugere `SOW-<número>` (document.title durante a impressão); o PDF gerado para o e-mail leva `title = SOW-<número>` nos metadados.
- Rodapé do e-mail (HTML **e** texto), frase exata: `Enviado por <nome> <<email>> pela plataforma Snack Orçamentos, com a SOW em anexo (PDF). Não responda esse email.` (nome/e-mail de quem enviou). `Reply-To` continua = quem enviou.
- **Frase embaixo de cada item da SOW editável** (Cachês, Produção, Mídia, Impostos, Fee Snack; itens adicionados à mão têm "+ frase"). Fica em `orcamentos.carta_overrides.descricoes[campo]` (item extra: `extras[].desc`) — jsonb que já existe, **sem migration**. Sem a chave, mostra o padrão (orçamentos antigos não mudam). Apagar o texto ou voltar ao padrão remove o override. "Limpar edições" também zera as frases.
