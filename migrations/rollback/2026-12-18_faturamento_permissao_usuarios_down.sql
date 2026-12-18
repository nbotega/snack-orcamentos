-- Desfaz 2026-12-18_faturamento_permissao_usuarios.sql
-- Volta a lista de acesso ao estado anterior (somente os 4 originais com pode_ver = true).
DROP FUNCTION IF EXISTS public.fat_acesso_definir(text, boolean);
DROP FUNCTION IF EXISTS public.fat_acesso_listar();

DELETE FROM public.faturamento_auditoria WHERE acao IN ('conceder_acesso','revogar_acesso');
ALTER TABLE public.faturamento_auditoria DROP CONSTRAINT IF EXISTS faturamento_auditoria_acao_check;
ALTER TABLE public.faturamento_auditoria ADD CONSTRAINT faturamento_auditoria_acao_check
  CHECK (acao IN ('faturar','atualizar','desfaturar'));

DELETE FROM public.faturamento_acesso
 WHERE email NOT IN ('faturamento@redesnack.com.br','daniel@redesnack.com.br','financeiro@redesnack.com.br','julio.dias@redesnack.com.br');
UPDATE public.faturamento_acesso SET pode_ver = true;

ALTER TABLE public.faturamento_acesso DROP COLUMN IF EXISTS concedido_por;
ALTER TABLE public.faturamento_acesso DROP COLUMN IF EXISTS concedido_em;
ALTER TABLE public.faturamento_acesso DROP COLUMN IF EXISTS revogado_por;
ALTER TABLE public.faturamento_acesso DROP COLUMN IF EXISTS revogado_em;
