-- 2026-12-22 Protótipo Recebimento de NFs: edição de Data de Vencimento na tela
-- Salva apenas na tabela de protótipo (nunca altera a planilha oficial).

ALTER TABLE public.nf_recebimento_proto
  ADD COLUMN IF NOT EXISTS vencimento_editado_proto boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.nf_recebimento_proto_definir_vencimento(
  p_id uuid,
  p_data_vencimento date DEFAULT NULL
)
 RETURNS public.nf_recebimento_proto
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  r public.nf_recebimento_proto;
BEGIN
  IF NOT public.usuario_pode_recebimento_nfs() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  UPDATE public.nf_recebimento_proto
     SET data_vencimento          = p_data_vencimento,
         data_vencimento_raw      = CASE WHEN p_data_vencimento IS NULL THEN NULL ELSE to_char(p_data_vencimento, 'DD/MM/YYYY') END,
         vencimento_editado_proto = true,
         atualizado_em            = now()
   WHERE id = p_id
   RETURNING * INTO r;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'registro_nao_encontrado' USING ERRCODE = 'P0002';
  END IF;
  RETURN r;
END;
$function$;

REVOKE ALL ON FUNCTION public.nf_recebimento_proto_definir_vencimento(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.nf_recebimento_proto_definir_vencimento(uuid, date) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
