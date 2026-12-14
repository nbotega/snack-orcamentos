-- Formalização direto ao fornecedor (Nick, 14/12/2026): registra os destinatários externos e a Snorder do envio.
-- Só acrescenta colunas (com padrão), sem mexer nos registros existentes.
ALTER TABLE public.formalizacao_envios ADD COLUMN IF NOT EXISTS externos text[] NOT NULL DEFAULT '{}';
ALTER TABLE public.formalizacao_envios ADD COLUMN IF NOT EXISTS snorder_numero text;
COMMENT ON COLUMN public.formalizacao_envios.externos IS 'Destinatários fora do cadastro de usuários (só o fluxo fornecedor da Formalização).';
COMMENT ON COLUMN public.formalizacao_envios.snorder_numero IS 'Snorder (SNO-AAAA-NNNN) do envio ao fornecedor.';
