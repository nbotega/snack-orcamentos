-- DOWN de 2026-12-22_recebimento_nfs_proto_vencimento.sql
DROP FUNCTION IF EXISTS public.nf_recebimento_proto_definir_vencimento(uuid, date);
ALTER TABLE public.nf_recebimento_proto DROP COLUMN IF EXISTS vencimento_editado_proto;
NOTIFY pgrst, 'reload schema';
