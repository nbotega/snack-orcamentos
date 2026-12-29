-- DOWN de 2026-12-29_nf_abate_aceite.sql
-- Restaura as funções e regras anteriores. Mantém NFs e Snorders criadas; nenhuma linha de dados é apagada.
-- As colunas adicionais e os vínculos são removidos ao final: faça backup antes de reverter.
BEGIN;
DROP TRIGGER IF EXISTS nf_sno_aprovada ON public.snorders;
DROP TRIGGER IF EXISTS nf_proto_sincronizar ON public.nf_recebimento_proto;
DROP TRIGGER IF EXISTS nf_proto_sincronizar_upd ON public.nf_recebimento_proto;
DROP TRIGGER IF EXISTS nf_proto_validar_aceite ON public.nf_recebimento_proto;
DROP TRIGGER IF EXISTS nf_proto_preservar_vinculo ON public.nf_recebimento_proto;
DROP TRIGGER IF EXISTS nf_sno_depois_inserir ON public.snorder_nfs;
DROP TRIGGER IF EXISTS nf_sno_antes_gravar ON public.snorder_nfs;

CREATE OR REPLACE FUNCTION public.nf_recebimento_proto_decidir(p_id uuid, p_status text, p_nota text DEFAULT NULL::text)
 RETURNS nf_recebimento_proto
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_email text := lower(COALESCE(auth.jwt()->>'email', ''));
  v_nome  text;
  r       public.nf_recebimento_proto;
BEGIN
  IF NOT public.usuario_pode_recebimento_nfs() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('pendente','aceita','recusada') THEN
    RAISE EXCEPTION 'status_invalido' USING ERRCODE = '22023';
  END IF;
  SELECT nome INTO v_nome FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;
  UPDATE public.nf_recebimento_proto
     SET status_proto      = p_status,
         decisao_nota      = NULLIF(btrim(COALESCE(p_nota, '')), ''),
         decisao_por_email = CASE WHEN p_status = 'pendente' THEN NULL ELSE v_email END,
         decisao_por_nome  = CASE WHEN p_status = 'pendente' THEN NULL ELSE COALESCE(v_nome, v_email) END,
         decisao_em        = CASE WHEN p_status = 'pendente' THEN NULL ELSE now() END,
         decisao_origem    = CASE WHEN p_status = 'pendente' THEN 'prototipo' ELSE 'prototipo' END,
         atualizado_em     = now()
   WHERE id = p_id
   RETURNING * INTO r;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'registro_nao_encontrado' USING ERRCODE = 'P0002';
  END IF;
  RETURN r;
END;
$function$;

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

CREATE OR REPLACE FUNCTION public.nf_snorder_registrar(p_segredo text, p_origem_id text, p_numero text, p_valor numeric, p_numero_nf text DEFAULT NULL::text, p_cnpj text DEFAULT NULL::text, p_razao_social text DEFAULT NULL::text, p_data_emissao date DEFAULT NULL::date, p_data_vencimento date DEFAULT NULL::date, p_arquivo_url text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_err     text;
  v_num     text;
  s         public.snorders;
  v_valor   numeric(14,2);
  v_cnpj    text := NULLIF(regexp_replace(COALESCE(p_cnpj, ''), '[^0-9]', '', 'g'), '');
  v_fat     numeric;
  v_alertas text[] := '{}';
  v_id      uuid;
  v_parcela integer;
  v_recebida timestamptz;
BEGIN
  v_err := public._nf_snorder_autoriza(p_segredo);
  IF v_err IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'erro', v_err); END IF;
  IF p_origem_id IS NULL OR btrim(p_origem_id) = '' OR length(p_origem_id) > 64 THEN
    RETURN jsonb_build_object('ok', false, 'erro', 'origem_invalida');
  END IF;
  IF p_valor IS NULL OR p_valor <= 0 OR p_valor > 100000000 THEN RETURN jsonb_build_object('ok', false, 'erro', 'valor_invalido'); END IF;
  v_valor := round(p_valor, 2);
  v_num := public._nf_sno_normaliza(p_numero);
  IF v_num IS NULL THEN RETURN jsonb_build_object('ok', false, 'erro', 'formato_invalido'); END IF;

  SELECT * INTO s FROM public.snorders WHERE numero = v_num FOR UPDATE;   -- trava: duas NFs ao mesmo tempo não furam o saldo
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'erro', 'snorder_nao_encontrada', 'numero', v_num); END IF;
  IF s.status = 'Cancelada' THEN RETURN jsonb_build_object('ok', false, 'erro', 'snorder_cancelada', 'numero', v_num); END IF;
  IF s.status <> 'Ativa' THEN RETURN jsonb_build_object('ok', false, 'erro', 'snorder_nao_ativa', 'numero', v_num); END IF;

  SELECT COALESCE(SUM(valor), 0) INTO v_fat FROM public.snorder_nfs
   WHERE snorder_id = s.id AND status <> 'Reprovada' AND NOT (origem = 'form' AND origem_id = btrim(p_origem_id));
  IF v_fat + v_valor > s.valor + 0.005 THEN v_alertas := array_append(v_alertas, 'saldo_excedido'::text); END IF;
  IF s.fornecedor_cnpj IS NOT NULL AND v_cnpj IS DISTINCT FROM s.fornecedor_cnpj THEN v_alertas := array_append(v_alertas, 'cnpj_diferente'::text); END IF;
  IF NOT public._nf_nome_bate(s.fornecedor, p_razao_social) THEN v_alertas := array_append(v_alertas, 'fornecedor_diferente'::text); END IF;

  INSERT INTO public.snorder_nfs AS n (origem, origem_id, snorder_id, snorder_numero, orcamento_id, numero_nf, valor, cnpj,
                                       razao_social, data_emissao, data_vencimento, arquivo_url, alertas, saldo_antes)
  VALUES ('form', btrim(p_origem_id), s.id, s.numero, s.orcamento_id, left(NULLIF(btrim(COALESCE(p_numero_nf, '')), ''), 60),
          v_valor, v_cnpj, left(NULLIF(btrim(COALESCE(p_razao_social, '')), ''), 200), p_data_emissao, p_data_vencimento,
          left(NULLIF(btrim(COALESCE(p_arquivo_url, '')), ''), 500), v_alertas, s.valor - v_fat)
  ON CONFLICT (origem, origem_id) DO UPDATE
     SET snorder_id = EXCLUDED.snorder_id, snorder_numero = EXCLUDED.snorder_numero, orcamento_id = EXCLUDED.orcamento_id,
         numero_nf = EXCLUDED.numero_nf, valor = EXCLUDED.valor, cnpj = EXCLUDED.cnpj, razao_social = EXCLUDED.razao_social,
         data_emissao = EXCLUDED.data_emissao, data_vencimento = EXCLUDED.data_vencimento, arquivo_url = EXCLUDED.arquivo_url,
         alertas = EXCLUDED.alertas, saldo_antes = EXCLUDED.saldo_antes, atualizado_em = now()
  RETURNING n.id, n.recebida_em INTO v_id, v_recebida;

  SELECT count(*) INTO v_parcela FROM public.snorder_nfs
   WHERE snorder_id = s.id AND status <> 'Reprovada' AND (recebida_em, id) <= (v_recebida, v_id);

  RETURN jsonb_build_object('ok', true, 'id', v_id, 'numero', s.numero, 'parcela', v_parcela, 'alertas', to_jsonb(v_alertas),
    'categoria', s.categoria, 'cliente', s.cliente, 'projeto', s.projeto, 'orcamento_id', s.orcamento_id, 'fornecedor', s.fornecedor,
    'previsto', s.valor, 'faturado', v_fat + v_valor, 'saldo', s.valor - v_fat - v_valor);
END;
$function$;

CREATE OR REPLACE FUNCTION public.nf_snorder_status(p_segredo text, p_origem_id text, p_status text, p_pago_em date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_err text;
  n     public.snorder_nfs;
BEGIN
  v_err := public._nf_snorder_autoriza(p_segredo);
  IF v_err IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'erro', v_err); END IF;
  IF p_status IS NULL OR p_status NOT IN ('NF recebida','Aprovada','Reprovada','Paga') THEN
    RETURN jsonb_build_object('ok', false, 'erro', 'status_invalido');
  END IF;
  SELECT * INTO n FROM public.snorder_nfs WHERE origem = 'form' AND origem_id = btrim(COALESCE(p_origem_id, '')) FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'erro', 'nf_nao_encontrada'); END IF;
  IF n.status = 'Paga' AND p_status <> 'Paga' THEN
    RETURN jsonb_build_object('ok', true, 'ignorado', true, 'status', n.status);   -- paga não volta atrás pela planilha
  END IF;
  IF n.status = p_status AND (p_status <> 'Paga' OR n.pago_em IS NOT DISTINCT FROM COALESCE(p_pago_em, n.pago_em)) THEN
    RETURN jsonb_build_object('ok', true, 'ignorado', true, 'status', n.status);
  END IF;
  UPDATE public.snorder_nfs
     SET status = p_status, status_em = now(), atualizado_em = now(),
         pago_em = CASE WHEN p_status = 'Paga' THEN COALESCE(p_pago_em, pago_em, (now() AT TIME ZONE 'America/Sao_Paulo')::date) ELSE NULL END
   WHERE id = n.id;
  RETURN jsonb_build_object('ok', true, 'status', p_status);
END;
$function$;

CREATE OR REPLACE FUNCTION public.snorder_nf_marcar_paga(p_id uuid, p_pago_em date DEFAULT NULL::date)
 RETURNS snorder_nfs
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  r public.snorder_nfs;
BEGIN
  IF NOT public.usuario_financeiro_ou_admin() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  UPDATE public.snorder_nfs
     SET status = 'Paga', status_em = now(), atualizado_em = now(),
         pago_em = COALESCE(p_pago_em, (now() AT TIME ZONE 'America/Sao_Paulo')::date),
         pago_por_email = lower(auth.jwt() ->> 'email')
   WHERE id = p_id AND status <> 'Reprovada'
   RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'nf_nao_encontrada' USING ERRCODE = 'P0002'; END IF;
  RETURN r;
END;
$function$;

-- No modelo anterior, toda NF diferente de 'Reprovada' abatia o saldo.
-- Para que as NFs pendentes no Brasil continuem sem reduzir o saldo após reverter,
-- não há um status equivalente no modelo anterior. Antes de reverter, avalie este ponto.
-- As NFs pendentes permanecem com status 'NF recebida'; nenhuma linha é apagada.

DROP FUNCTION IF EXISTS public.nf_recebimento_criar_snorder(uuid,text,text,text,numeric,text);
DROP FUNCTION IF EXISTS public.nf_recebimento_regras();
DROP FUNCTION IF EXISTS public.nf_recebimento_snorder_opcional_ate();
DROP FUNCTION IF EXISTS public._nf_sno_antes_gravar();
DROP FUNCTION IF EXISTS public._nf_sno_espelhar(uuid);
DROP FUNCTION IF EXISTS public._nf_sno_depois_inserir();
DROP FUNCTION IF EXISTS public._nf_proto_preservar_vinculo();
DROP FUNCTION IF EXISTS public._nf_proto_validar_aceite();
DROP FUNCTION IF EXISTS public._nf_proto_sincronizar();
DROP FUNCTION IF EXISTS public._nf_sno_aprovada();

DROP INDEX IF EXISTS public.snorder_nfs_recebimento_uk;
ALTER TABLE public.snorder_nfs DROP COLUMN IF EXISTS recebimento_id, DROP COLUMN IF EXISTS abate_saldo;
ALTER TABLE public.nf_recebimento_proto DROP COLUMN IF EXISTS snorder_vinculo_preservado;
NOTIFY pgrst,'reload schema';
COMMIT;
