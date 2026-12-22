-- DOWN de 2026-12-22_recebimento_nfs_proto.sql
UPDATE public.usuarios_acesso
   SET abas = array_remove(abas, 'recebimento-nfs'), updated_at = now()
 WHERE nome = 'Nick' AND 'Financeiro' = ANY(areas);

DROP FUNCTION IF EXISTS public.nf_recebimento_proto_decidir(uuid, text, text);
DROP TABLE IF EXISTS public.nf_recebimento_proto;
DROP FUNCTION IF EXISTS public.usuario_pode_recebimento_nfs();

NOTIFY pgrst, 'reload schema';
