-- DOWN de 2026-12-29_nf_deducao_vinculo_adm.sql
-- Volta a regra anterior (a NF só abate depois do Aceite).
-- Não apaga o job 99999, a Snorder ADM, NFs nem a recusa alinhada da SNO-2026-0004.
BEGIN;

CREATE OR REPLACE FUNCTION public._nf_sno_antes_gravar()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_pais text;
BEGIN
  SELECT pais INTO v_pais FROM public.snorders WHERE id=NEW.snorder_id;
  IF v_pais='BR' THEN
    NEW.abate_saldo := COALESCE((SELECT p.status_proto='aceita'
                                FROM public.nf_recebimento_proto p
                                WHERE p.id=NEW.recebimento_id), false)
                       AND EXISTS (SELECT 1 FROM public.snorders ss WHERE ss.id=NEW.snorder_id AND ss.status<>'Pendente');
  ELSE
    NEW.abate_saldo := NEW.status <> 'Reprovada';
  END IF;
  RETURN NEW;
END;
$function$
;

CREATE OR REPLACE FUNCTION public._nf_proto_sincronizar()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
 n public.snorder_nfs;
 s public.snorders;
 v_status text;
 v_origem text;
 v_origem_id text;
 v_fat numeric;
BEGIN
 SELECT * INTO n FROM public.snorder_nfs WHERE recebimento_id=NEW.id FOR UPDATE;
 v_status := CASE NEW.status_proto WHEN 'aceita' THEN 'Aprovada'
                                  WHEN 'recusada' THEN 'Reprovada' ELSE 'NF recebida' END;

 IF n.id IS NOT NULL THEN
   SELECT * INTO s FROM public.snorders WHERE id=n.snorder_id;
   IF s.pais IS DISTINCT FROM 'BR' THEN RETURN NULL; END IF;
   IF NEW.snorder_vinculo_preservado AND s.numero IS DISTINCT FROM NEW.snorder_numero THEN
     SELECT * INTO s FROM public.snorders WHERE numero=NEW.snorder_numero AND pais='BR';
     IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_encontrada' USING ERRCODE='P0002'; END IF;
     UPDATE public.snorder_nfs SET snorder_id=s.id,snorder_numero=s.numero,orcamento_id=s.orcamento_id
       WHERE id=n.id;
   END IF;
   IF s.status<>'Ativa' AND NEW.status_proto='aceita' THEN
     -- A criação de Snorder com estouro deixa a Snorder pendente de aprovação.
     UPDATE public.snorder_nfs SET status='NF recebida',status_em=now(),atualizado_em=now() WHERE id=n.id;
     RETURN NULL;
   END IF;
   IF n.status='Paga' AND NEW.status_proto<>'aceita' THEN
      RAISE EXCEPTION 'nf_paga: esta NF já está paga e não pode mudar de decisão.' USING ERRCODE='22023';
   END IF;
   UPDATE public.snorder_nfs
      SET status=CASE WHEN n.status='Paga' THEN 'Paga' ELSE v_status END,
          status_em=now(), atualizado_em=now()
    WHERE id=n.id;
   RETURN NULL;
 END IF;

 IF NEW.status_proto <> 'aceita' THEN RETURN NULL; END IF;
 SELECT * INTO s FROM public.snorders
   WHERE numero=public._nf_sno_normaliza(NEW.snorder_numero) FOR UPDATE;
 IF NOT FOUND OR s.pais IS DISTINCT FROM 'BR' THEN RETURN NULL; END IF;
 IF s.status='Pendente' THEN RETURN NULL; END IF;

 v_origem := 'recebimento';
 v_origem_id := NEW.id::text;
 IF NEW.origem_id IS NOT NULL AND NEW.origem_chave=NEW.origem_id
    AND NOT EXISTS (SELECT 1 FROM public.snorder_nfs x WHERE x.origem='form' AND x.origem_id=NEW.origem_id) THEN
    v_origem := 'form';
    v_origem_id := NEW.origem_id;
 END IF;
 SELECT COALESCE(SUM(valor),0) INTO v_fat FROM public.snorder_nfs WHERE snorder_id=s.id AND abate_saldo;
 INSERT INTO public.snorder_nfs
   (origem,origem_id,snorder_id,snorder_numero,orcamento_id,numero_nf,valor,cnpj,razao_social,
    data_emissao,data_vencimento,arquivo_url,status,alertas,saldo_antes,recebida_em,status_em,recebimento_id)
 VALUES
   (v_origem,v_origem_id,s.id,s.numero,s.orcamento_id,NEW.numero_nf,round(NEW.valor,2),
    NULLIF(regexp_replace(COALESCE(NEW.cnpj,''),'[^0-9]','','g'),''),NEW.razao_social,
    NEW.data_emissao,NEW.data_vencimento,NEW.arquivo_url,'Aprovada',
    CASE WHEN v_fat+NEW.valor>s.valor+0.005 THEN ARRAY['saldo_excedido']::text[] ELSE '{}'::text[] END,
    s.valor-v_fat,COALESCE(NEW.recebida_em,now()),now(),NEW.id);
 RETURN NULL;
END;
$function$
;

CREATE OR REPLACE FUNCTION public._nf_sno_aprovada()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE p public.nf_recebimento_proto;
        v_fat numeric;
BEGIN
 FOR p IN SELECT * FROM public.nf_recebimento_proto x
          WHERE x.snorder_numero=NEW.numero AND x.status_proto='aceita'
 LOOP
   IF EXISTS (SELECT 1 FROM public.snorder_nfs n WHERE n.recebimento_id=p.id) THEN
     UPDATE public.snorder_nfs SET status=CASE WHEN status='Paga' THEN status ELSE 'Aprovada' END,
            status_em=now(),atualizado_em=now() WHERE recebimento_id=p.id;
   ELSE
     SELECT COALESCE(SUM(valor),0) INTO v_fat FROM public.snorder_nfs WHERE snorder_id=NEW.id AND abate_saldo;
     INSERT INTO public.snorder_nfs
       (origem,origem_id,snorder_id,snorder_numero,orcamento_id,numero_nf,valor,cnpj,razao_social,
        data_emissao,data_vencimento,arquivo_url,status,alertas,saldo_antes,recebida_em,status_em,recebimento_id)
     VALUES ('recebimento',p.id::text,NEW.id,NEW.numero,NEW.orcamento_id,p.numero_nf,round(p.valor,2),
             NULLIF(regexp_replace(COALESCE(p.cnpj,''),'[^0-9]','','g'),''),p.razao_social,
             p.data_emissao,p.data_vencimento,p.arquivo_url,'Aprovada','{}',NEW.valor-v_fat,
             COALESCE(p.recebida_em,now()),now(),p.id);
   END IF;
 END LOOP;
 RETURN NULL;
END;
$function$
;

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
  IF EXISTS (SELECT 1 FROM public.snorder_nfs n JOIN public.snorders s ON s.id=n.snorder_id
              WHERE n.id=p_id AND s.pais='BR' AND NOT n.abate_saldo AND n.status<>'Paga') THEN
    RAISE EXCEPTION 'nf_nao_aceita: dê o Aceite na aba Recebimento de NFs antes de marcar como paga.' USING ERRCODE='22023';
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
$function$
;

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
    FROM public.snorder_nfs WHERE snorder_id = s.id AND abate_saldo;
  RETURN jsonb_build_object(
    'ok', true, 'encontrada', true, 'numero', s.numero, 'status', s.status, 'ativa', s.status = 'Ativa',
    'cliente', s.cliente, 'projeto', s.projeto, 'orcamento_id', s.orcamento_id, 'pais', s.pais,
    'fornecedor', s.fornecedor, 'fornecedor_cnpj', s.fornecedor_cnpj, 'categoria', s.categoria,
    'previsto', s.valor, 'faturado', v_fat, 'saldo', s.valor - v_fat, 'qtd_nfs', v_qtd,
    'data_vencimento', s.data_vencimento, 'data_emissao', s.data_emissao);
END;
$function$
;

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
  v_vinculada public.snorders;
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
   WHERE snorder_id = s.id AND abate_saldo AND NOT (origem = 'form' AND origem_id = btrim(p_origem_id));
  IF v_fat + v_valor > s.valor + 0.005 THEN v_alertas := array_append(v_alertas, 'saldo_excedido'::text); END IF;
  IF s.fornecedor_cnpj IS NOT NULL AND v_cnpj IS DISTINCT FROM s.fornecedor_cnpj THEN v_alertas := array_append(v_alertas, 'cnpj_diferente'::text); END IF;
  IF NOT public._nf_nome_bate(s.fornecedor, p_razao_social) THEN v_alertas := array_append(v_alertas, 'fornecedor_diferente'::text); END IF;

  -- Vínculo criado no Recebimento prevalece sobre o envio original do portal.
  IF s.pais='BR' THEN
    SELECT s2.* INTO v_vinculada
      FROM public.nf_recebimento_proto p
      JOIN public.snorders s2 ON s2.numero=p.snorder_numero
     WHERE p.origem_chave=btrim(p_origem_id) AND p.snorder_vinculo_preservado;
    IF v_vinculada.id IS NOT NULL AND v_vinculada.pais='BR' THEN
      s := v_vinculada;
      PERFORM 1 FROM public.snorders WHERE id=s.id FOR UPDATE;
    END IF;
    IF EXISTS (SELECT 1 FROM public.nf_recebimento_proto p
                JOIN public.snorder_nfs x ON x.recebimento_id=p.id
               WHERE p.origem_chave=btrim(p_origem_id)
                 AND (x.origem<>'form' OR x.origem_id<>btrim(p_origem_id))) THEN
      RETURN jsonb_build_object('ok',false,'erro','nf_ja_vinculada','numero',s.numero);
    END IF;
    SELECT COALESCE(SUM(valor),0) INTO v_fat FROM public.snorder_nfs
     WHERE snorder_id=s.id AND abate_saldo AND NOT (origem='form' AND origem_id=btrim(p_origem_id));
  END IF;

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
    'previsto', s.valor, 'faturado', CASE WHEN s.pais='BR' THEN
          (SELECT COALESCE(SUM(valor),0) FROM public.snorder_nfs WHERE snorder_id=s.id AND abate_saldo)
          ELSE v_fat + v_valor END,
    'saldo', CASE WHEN s.pais='BR' THEN s.valor -
          (SELECT COALESCE(SUM(valor),0) FROM public.snorder_nfs WHERE snorder_id=s.id AND abate_saldo)
          ELSE s.valor - v_fat - v_valor END,
    'faturado_antes', v_fat,
    'abate_saldo', (SELECT abate_saldo FROM public.snorder_nfs WHERE id=v_id));
END;
$function$
;

CREATE OR REPLACE FUNCTION public.snorder_criar(p_orcamento_id text, p_categoria text, p_fornecedor text, p_valor numeric, p_observacoes text DEFAULT NULL::text, p_estouro text DEFAULT NULL::text)
 RETURNS snorders
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  o          public.orcamentos;
  v_email    text := lower(auth.jwt() ->> 'email');
  v_nome     text;
  v_valor    numeric(14,2);
  v_previsto numeric;
  v_comprom  numeric;
  v_saldo    numeric;
  v_estoura  boolean;
  v_status   text := 'Ativa';
  v_ano      integer := extract(year FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_seq      integer;
  r          public.snorders;
BEGIN
  IF NOT public.usuario_pode_snorder() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF p_estouro IS NOT NULL AND p_estouro NOT IN ('pedir','direto') THEN
    RAISE EXCEPTION 'estouro_invalido' USING ERRCODE = '22023';
  END IF;
  IF p_categoria IS NULL OR p_categoria NOT IN ('cache','producao','midia','frila') THEN
    RAISE EXCEPTION 'categoria_invalida' USING ERRCODE = '22023';
  END IF;
  IF p_fornecedor IS NULL OR length(btrim(p_fornecedor)) = 0 THEN
    RAISE EXCEPTION 'fornecedor_obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF p_valor IS NULL OR p_valor <= 0 THEN
    RAISE EXCEPTION 'valor_invalido' USING ERRCODE = '22023';
  END IF;
  v_valor := round(p_valor, 2);

  -- trava o orçamento: duas Snorders ao mesmo tempo no mesmo orçamento não passam do saldo
  SELECT * INTO o FROM public.orcamentos WHERE id = p_orcamento_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'orcamento_nao_encontrado' USING ERRCODE = 'P0002'; END IF;
  IF o.status <> 'Aprovada' THEN
    RAISE EXCEPTION 'orcamento_nao_aprovado' USING ERRCODE = '22023';
  END IF;

  v_previsto := round(public.snorder_previsto(o, p_categoria), 2);
  SELECT COALESCE(SUM(valor), 0) INTO v_comprom
    FROM public.snorders WHERE orcamento_id = o.id AND categoria = p_categoria AND status = 'Ativa';  -- pendente não conta
  v_saldo := v_previsto - v_comprom;
  v_estoura := v_valor > v_saldo;

  IF v_estoura THEN
    IF p_estouro = 'direto' THEN
      IF NOT public.usuario_admin_snorder() THEN
        RAISE EXCEPTION 'not_admin' USING ERRCODE = '42501';
      END IF;
    ELSIF p_estouro = 'pedir' THEN
      v_status := 'Pendente';
    ELSE
      RAISE EXCEPTION 'saldo_insuficiente' USING ERRCODE = '22023',
        DETAIL = format('saldo=%s;valor=%s;previsto=%s', v_saldo, v_valor, v_previsto);
    END IF;
  END IF;

  SELECT COALESCE(NULLIF(btrim(nome), ''), split_part(v_email, '@', 1)) INTO v_nome
    FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;

  INSERT INTO public.snorder_contador AS c (ano, ultimo) VALUES (v_ano, 1)
    ON CONFLICT (ano) DO UPDATE SET ultimo = c.ultimo + 1
    RETURNING c.ultimo INTO v_seq;

  INSERT INTO public.snorders (ano, seq, numero, orcamento_id, categoria, fornecedor, valor, cliente, projeto, pais,
                               observacoes, saldo_antes, saldo_depois, status, criado_por_email, criado_por_nome,
                               estouro_aprovado_por, estouro_aprovado_nome, estouro_aprovado_em, estouro_excedente)
  VALUES (v_ano, v_seq, 'SNO-' || v_ano || '-' || lpad(v_seq::text, 4, '0'), o.id, p_categoria, btrim(p_fornecedor),
          v_valor, o.cliente, o.projeto, o.pais, NULLIF(btrim(COALESCE(p_observacoes, '')), ''),
          v_saldo, v_saldo - v_valor, v_status, v_email, COALESCE(v_nome, v_email),
          CASE WHEN v_estoura AND v_status = 'Ativa' THEN v_email END,
          CASE WHEN v_estoura AND v_status = 'Ativa' THEN COALESCE(v_nome, v_email) END,
          CASE WHEN v_estoura AND v_status = 'Ativa' THEN now() END,
          CASE WHEN v_estoura THEN v_valor - v_saldo END)
  RETURNING * INTO r;
  RETURN r;
END;
$function$
;

DROP TRIGGER IF EXISTS nf_proto_sincronizar ON public.nf_recebimento_proto;
CREATE TRIGGER nf_proto_sincronizar
 AFTER INSERT ON public.nf_recebimento_proto
 FOR EACH ROW WHEN (NEW.status_proto='aceita')
 EXECUTE FUNCTION public._nf_proto_sincronizar();

DROP FUNCTION IF EXISTS public.nf_recebimento_vincular_adm(uuid, text);
DROP FUNCTION IF EXISTS public.snorder_adm_garantir(integer);

UPDATE public.snorder_nfs SET atualizado_em=now();

ALTER TABLE public.snorder_nfs DROP CONSTRAINT IF EXISTS snorder_nfs_categoria_adm_check;
ALTER TABLE public.snorder_nfs DROP COLUMN IF EXISTS categoria_adm;
ALTER TABLE public.snorders DROP COLUMN IF EXISTS sem_limite;
NOTIFY pgrst, 'reload schema';
COMMIT;
