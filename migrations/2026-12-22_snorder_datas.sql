-- 2026-12-22 Snorder: Data de Vencimento e Data de Emissão (pedido Daniel Financeiro)
-- Colunas nullable; linhas existentes não são alteradas.
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS data_vencimento date;
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS data_emissao date;

-- Mesmas regras de permissão do snorder_definir_cnpj
CREATE OR REPLACE FUNCTION public.snorder_definir_datas(p_id uuid, p_data_vencimento date, p_data_emissao date)
 RETURNS snorders
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  r public.snorders;
BEGIN
  IF NOT (public.usuario_pode_snorder() OR public.usuario_financeiro_ou_admin()) THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  UPDATE public.snorders SET data_vencimento = p_data_vencimento, data_emissao = p_data_emissao
   WHERE id = p_id AND status IN ('Ativa','Pendente') RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_ativa' USING ERRCODE = 'P0002'; END IF;
  RETURN r;
END;
$function$;
REVOKE ALL ON FUNCTION public.snorder_definir_datas(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.snorder_definir_datas(uuid, date, date) TO authenticated, service_role;
NOTIFY pgrst, 'reload schema';
