-- Formalização (SD-32) — registro dos e-mails de formalização enviados pela plataforma. Idempotente.
-- Quem grava: SÓ a Edge Function formalizacao-mail (service role). O app não grava aqui.
-- Quem lê: administradores (conferem quem mandou o quê). Ninguém mais, nem anon.
-- Não guarda o PDF nem o texto do e-mail: só quem enviou, quando, para quem, assunto e o nome/tamanho do anexo.
CREATE TABLE IF NOT EXISTS public.formalizacao_envios (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  criado_em     timestamptz NOT NULL DEFAULT now(),
  orcamento_id  text,                                   -- orcamentos.id (sem FK, igual aos outros módulos)
  enviado_por   text NOT NULL,                          -- e-mail de quem clicou em Enviar
  destinatarios text[] NOT NULL,
  assunto       text NOT NULL,
  anexo_nome    text,
  anexo_bytes   integer,
  status        text NOT NULL DEFAULT 'enviado' CHECK (status IN ('enviado','falha')),
  erro          text
);
CREATE INDEX IF NOT EXISTS formalizacao_envios_orc_idx ON public.formalizacao_envios (orcamento_id, criado_em DESC);
CREATE INDEX IF NOT EXISTS formalizacao_envios_quem_idx ON public.formalizacao_envios (enviado_por, criado_em DESC);

ALTER TABLE public.formalizacao_envios ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS formalizacao_envios_leitura_admin ON public.formalizacao_envios;
CREATE POLICY formalizacao_envios_leitura_admin ON public.formalizacao_envios FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.usuarios_acesso u
                  WHERE lower(u.email) = lower(auth.jwt() ->> 'email') AND u.admin IS TRUE AND u.ativo IS NOT FALSE));
-- sem política de INSERT/UPDATE/DELETE: só a service role (Edge Function) grava, e ninguém apaga pelo app
REVOKE ALL ON public.formalizacao_envios FROM PUBLIC, anon;
GRANT SELECT ON public.formalizacao_envios TO authenticated;
