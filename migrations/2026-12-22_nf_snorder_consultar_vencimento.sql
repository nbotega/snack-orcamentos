-- Portal NF: nf_snorder_consultar passa a devolver data_vencimento e data_emissao da Snorder (aditivo; assinatura, auth e grants iguais)
CREATE OR REPLACE FUNCTION public.nf_snorder_consultar(p_segredo text, p_numero text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_err  text;
  v_num  text;
  s      public.snorders;
  v_fat  numeric;
  v_qtd  integer;
BEGIN
  v_err := public._nf_snorder_autoriza(p_segredo);
  IF v_err IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'erro', v_err); END IF;
  v_num := public._nf_sno_normaliza(p_numero);
  IF v_num IS NULL THEN RETURN jsonb_build_object('ok', true, 'encontrada', false, 'erro', 'formato_invalido'); END IF;
  SELECT * INTO s FROM public.snorders WHERE numero = v_num;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', true, 'encontrada', false, 'numero', v_num); END IF;
  SELECT COALESCE(SUM(valor), 0), count(*) INTO v_fat, v_qtd
    FROM public.snorder_nfs WHERE snorder_id = s.id AND status <> 'Reprovada';
  RETURN jsonb_build_object(
    'ok', true, 'encontrada', true, 'numero', s.numero, 'status', s.status, 'ativa', s.status = 'Ativa',
    'cliente', s.cliente, 'projeto', s.projeto, 'orcamento_id', s.orcamento_id, 'pais', s.pais,
    'fornecedor', s.fornecedor, 'fornecedor_cnpj', s.fornecedor_cnpj, 'categoria', s.categoria,
    'previsto', s.valor, 'faturado', v_fat, 'saldo', s.valor - v_fat, 'qtd_nfs', v_qtd,
    'data_vencimento', s.data_vencimento, 'data_emissao', s.data_emissao);
END;
$function$;
