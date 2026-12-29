-- 2026-12-29 Recebimento de NFs (Brasil): NF abate a Snorder somente após Aceite.
-- Transição sem Snorder até 20/01/2027 inclusive (horário de Brasília).
BEGIN;

ALTER TABLE public.nf_recebimento_proto
  ADD COLUMN IF NOT EXISTS snorder_vinculo_preservado boolean NOT NULL DEFAULT false;
ALTER TABLE public.snorder_nfs
  ADD COLUMN IF NOT EXISTS recebimento_id uuid REFERENCES public.nf_recebimento_proto(id),
  ADD COLUMN IF NOT EXISTS abate_saldo boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX IF NOT EXISTS snorder_nfs_recebimento_uk
  ON public.snorder_nfs(recebimento_id) WHERE recebimento_id IS NOT NULL;

-- Única configuração do prazo. A tela lê este valor pelo RPC nf_recebimento_regras.
CREATE OR REPLACE FUNCTION public.nf_recebimento_snorder_opcional_ate()
RETURNS date LANGUAGE sql IMMUTABLE
SET search_path TO 'public'
AS $f$ SELECT DATE '2027-01-20' $f$;

CREATE OR REPLACE FUNCTION public.nf_recebimento_regras()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $f$
DECLARE hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  IF NOT public.usuario_pode_recebimento_nfs() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE='42501';
  END IF;
  RETURN jsonb_build_object(
    'sem_snorder_ate', public.nf_recebimento_snorder_opcional_ate(),
    'exige_snorder', hoje > public.nf_recebimento_snorder_opcional_ate(),
    'pode_criar_snorder', public.usuario_pode_snorder(),
    'admin_snorder', public.usuario_admin_snorder());
END;
$f$;

-- Calcula se a NF abate o saldo. Fora do Brasil, mantém a regra anterior.
CREATE OR REPLACE FUNCTION public._nf_sno_antes_gravar()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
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
$f$;

-- Espelha na aba Recebimento as NFs que o portal registra com Snorder.
CREATE OR REPLACE FUNCTION public._nf_sno_espelhar(p_nf uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
DECLARE
 n public.snorder_nfs;
 s public.snorders;
 v_p uuid;
 v_chave text;
BEGIN
 SELECT * INTO n FROM public.snorder_nfs WHERE id=p_nf;
 IF NOT FOUND OR n.recebimento_id IS NOT NULL THEN RETURN; END IF;
 SELECT * INTO s FROM public.snorders WHERE id=n.snorder_id;
 IF NOT FOUND OR s.pais IS DISTINCT FROM 'BR' OR n.origem <> 'form' THEN RETURN; END IF;

 v_chave := n.origem_id;
 SELECT id INTO v_p FROM public.nf_recebimento_proto WHERE origem_chave=v_chave FOR UPDATE;
 IF v_p IS NOT NULL THEN
   -- Não associa automaticamente registros legados ambíguos ou de outra Snorder.
   IF EXISTS (SELECT 1 FROM public.snorder_nfs x WHERE x.recebimento_id=v_p)
      OR EXISTS (SELECT 1 FROM public.nf_recebimento_proto p WHERE p.id=v_p
                 AND (p.valor IS DISTINCT FROM n.valor
                      OR (NULLIF(btrim(p.snorder_numero),'') IS NOT NULL
                          AND p.snorder_numero IS DISTINCT FROM s.numero))) THEN
      v_chave := 'snorder_nfs:' || n.id::text;
      v_p := NULL;
   END IF;
 END IF;

 IF v_p IS NULL THEN
   INSERT INTO public.nf_recebimento_proto
     (origem_chave,origem_id,nome_remetente,data_vencimento,valor,job,numero_nf,data_emissao,
      cnpj,razao_social,arquivo_url,recebida_em,snorder_numero,orcamento_snorder,
      cliente_projeto_snorder,categoria_snorder,alerta_snorder,pago_em,status_proto,decisao_origem)
   VALUES
     (v_chave,n.origem_id,n.razao_social,n.data_vencimento,n.valor,s.orcamento_id,n.numero_nf,n.data_emissao,
      n.cnpj,n.razao_social,n.arquivo_url,n.recebida_em,s.numero,s.orcamento_id,
      concat_ws(' / ',nullif(s.cliente,''),nullif(s.projeto,'')),
      CASE s.categoria WHEN 'cache' THEN 'Cachê' WHEN 'producao' THEN 'Produção'
                       WHEN 'midia' THEN 'Mídia' WHEN 'frila' THEN 'Freela' ELSE s.categoria END,
      nullif(array_to_string(ARRAY(
         SELECT CASE a WHEN 'saldo_excedido' THEN 'Acima do saldo'
                       WHEN 'cnpj_diferente' THEN 'CNPJ diferente da Snorder'
                       WHEN 'fornecedor_diferente' THEN 'Razão social diferente do fornecedor'
                       ELSE a END FROM unnest(n.alertas) a),' | '),''),
      n.pago_em,
      CASE WHEN n.status='Reprovada' THEN 'recusada' ELSE 'pendente' END,
      'planilha')
   RETURNING id INTO v_p;
 ELSIF EXISTS (SELECT 1 FROM public.nf_recebimento_proto p WHERE p.id=v_p AND nullif(btrim(p.snorder_numero),'') IS NULL) THEN
   UPDATE public.nf_recebimento_proto SET snorder_numero=s.numero,orcamento_snorder=s.orcamento_id WHERE id=v_p;
 END IF;

 UPDATE public.snorder_nfs SET recebimento_id=v_p WHERE id=n.id;
END;
$f$;

CREATE OR REPLACE FUNCTION public._nf_sno_depois_inserir()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
BEGIN
 IF NEW.recebimento_id IS NULL THEN
   PERFORM public._nf_sno_espelhar(NEW.id);
 END IF;
 RETURN NULL;
END;
$f$;

-- Preserva o vínculo criado pela tela Recebimento quando a planilha é reimportada.
CREATE OR REPLACE FUNCTION public._nf_proto_preservar_vinculo()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
BEGIN
 IF OLD.snorder_vinculo_preservado AND COALESCE(current_setting('snack.nf_vinculo',true),'') <> 'on' THEN
   NEW.snorder_numero := OLD.snorder_numero;
   NEW.orcamento_snorder := OLD.orcamento_snorder;
   NEW.cliente_projeto_snorder := OLD.cliente_projeto_snorder;
   NEW.categoria_snorder := OLD.categoria_snorder;
   NEW.snorder_vinculo_preservado := true;
 END IF;
 -- Uma NF que veio do portal mantém a Snorder se a importação vier sem ela.
 IF EXISTS (SELECT 1 FROM public.snorder_nfs n WHERE n.recebimento_id=OLD.id)
    AND NULLIF(btrim(NEW.snorder_numero),'') IS NULL THEN
   NEW.snorder_numero := OLD.snorder_numero;
 END IF;
 RETURN NEW;
END;
$f$;

-- Valida o aceite no servidor, inclusive para aceite em lote e importações.
CREATE OR REPLACE FUNCTION public._nf_proto_validar_aceite()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
DECLARE
 s public.snorders;
 v_pais text;
BEGIN
 IF NEW.status_proto <> 'aceita' THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' THEN
   IF OLD.status_proto='aceita' AND OLD.snorder_numero IS NOT DISTINCT FROM NEW.snorder_numero THEN
     RETURN NEW;
   END IF;
 END IF;

 IF EXISTS (SELECT 1 FROM public.snorder_nfs n WHERE n.recebimento_id=NEW.id) THEN
   SELECT s2.* INTO s FROM public.snorder_nfs n JOIN public.snorders s2 ON s2.id=n.snorder_id
    WHERE n.recebimento_id=NEW.id;
 ELSE
   SELECT * INTO s FROM public.snorders WHERE numero=public._nf_sno_normaliza(NEW.snorder_numero);
 END IF;

 IF s.id IS NOT NULL THEN
   v_pais := s.pais;
   IF v_pais IS DISTINCT FROM 'BR' THEN RETURN NEW; END IF;
   IF s.status='Pendente' AND COALESCE(current_setting('snack.nf_vinculo',true),'')='on' THEN
     RETURN NEW;
   END IF;
   IF s.status='Ativa' THEN
     IF NEW.valor IS NULL OR NEW.valor<=0 THEN
       RAISE EXCEPTION 'valor_invalido: a NF precisa ter um valor maior que zero.' USING ERRCODE='22023';
     END IF;
     SELECT * INTO s FROM public.snorders WHERE id=s.id FOR UPDATE;
     IF s.status<>'Ativa' THEN
       RAISE EXCEPTION 'snorder_nao_ativa: a Snorder desta NF não está ativa.' USING ERRCODE='22023';
     END IF;
     RETURN NEW;
   END IF;
   RAISE EXCEPTION 'snorder_nao_ativa: a Snorder % está %.',s.numero,
       CASE WHEN s.status='Cancelada' THEN 'cancelada' ELSE 'aguardando aprovação' END USING ERRCODE='22023';
 END IF;

 SELECT o.pais INTO v_pais FROM public.orcamentos o WHERE o.id=btrim(NEW.job) LIMIT 1;
 IF v_pais IS NOT NULL AND v_pais<>'BR' THEN RETURN NEW; END IF;

 IF (now() AT TIME ZONE 'America/Sao_Paulo')::date > public.nf_recebimento_snorder_opcional_ate() THEN
   RAISE EXCEPTION 'snorder_obrigatoria: desde %, o aceite exige uma Snorder. Use Criar Snorder na NF.',
       to_char(public.nf_recebimento_snorder_opcional_ate()+1,'DD/MM/YYYY') USING ERRCODE='22023';
 END IF;
 RETURN NEW;
END;
$f$;

-- Leva a decisão para o registro de NFs da Snorder, sem duplicar.
CREATE OR REPLACE FUNCTION public._nf_proto_sincronizar()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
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
$f$;

CREATE TRIGGER nf_sno_antes_gravar
 BEFORE INSERT OR UPDATE ON public.snorder_nfs
 FOR EACH ROW EXECUTE FUNCTION public._nf_sno_antes_gravar();

CREATE TRIGGER nf_sno_depois_inserir
 AFTER INSERT ON public.snorder_nfs
 FOR EACH ROW EXECUTE FUNCTION public._nf_sno_depois_inserir();

CREATE TRIGGER nf_proto_preservar_vinculo
 BEFORE UPDATE ON public.nf_recebimento_proto
 FOR EACH ROW EXECUTE FUNCTION public._nf_proto_preservar_vinculo();

-- Disponibiliza para Aceite as NFs com Snorder que já chegaram pelo portal.
DO $f$
DECLARE r record;
BEGIN
 FOR r IN SELECT n.id FROM public.snorder_nfs n JOIN public.snorders s ON s.id=n.snorder_id
           WHERE s.pais='BR' AND n.recebimento_id IS NULL
 LOOP
   PERFORM public._nf_sno_espelhar(r.id);
 END LOOP;
END;
$f$;

CREATE TRIGGER nf_proto_validar_aceite
 BEFORE INSERT OR UPDATE OF status_proto, snorder_numero ON public.nf_recebimento_proto
 FOR EACH ROW EXECUTE FUNCTION public._nf_proto_validar_aceite();

CREATE TRIGGER nf_proto_sincronizar
 AFTER INSERT ON public.nf_recebimento_proto
 FOR EACH ROW WHEN (NEW.status_proto='aceita')
 EXECUTE FUNCTION public._nf_proto_sincronizar();

CREATE TRIGGER nf_proto_sincronizar_upd
 AFTER UPDATE OF status_proto, snorder_numero, decisao_origem ON public.nf_recebimento_proto
 FOR EACH ROW
 WHEN (OLD.status_proto IS DISTINCT FROM NEW.status_proto
       OR OLD.snorder_numero IS DISTINCT FROM NEW.snorder_numero
       OR OLD.decisao_origem IS DISTINCT FROM NEW.decisao_origem)
 EXECUTE FUNCTION public._nf_proto_sincronizar();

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
  IF p_status IS NULL OR p_status NOT IN ('pendente','aceita','recusada') THEN
    RAISE EXCEPTION 'status_invalido' USING ERRCODE = '22023';
  END IF;
  SELECT nome INTO v_nome FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;
  PERFORM 1 FROM public.nf_recebimento_proto WHERE id=p_id FOR UPDATE;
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
    FROM public.snorder_nfs WHERE snorder_id = s.id AND abate_saldo;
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
  -- Brasil: decisão tomada no Recebimento de NFs prevalece sobre a sincronização do portal.
  IF p_status <> 'Paga' AND EXISTS (
       SELECT 1 FROM public.nf_recebimento_proto p
       JOIN public.snorders s ON s.id=n.snorder_id
       WHERE p.id=n.recebimento_id AND s.pais='BR' AND p.decisao_origem='prototipo') THEN
     RETURN jsonb_build_object('ok',true,'ignorado',true,'status',n.status);
  END IF;
  IF n.status = 'Paga' AND p_status <> 'Paga' THEN
    RETURN jsonb_build_object('ok', true, 'ignorado', true, 'status', n.status);   -- paga não volta atrás pela planilha
  END IF;
  IF n.status = p_status AND (p_status <> 'Paga' OR n.pago_em IS NOT DISTINCT FROM COALESCE(p_pago_em, n.pago_em)) THEN
    RETURN jsonb_build_object('ok', true, 'ignorado', true, 'status', n.status);
  END IF;
  -- Recusa vinda do portal também aparece no Recebimento, se o Financeiro ainda não decidiu lá.
  IF p_status='Reprovada' AND n.recebimento_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.snorders s WHERE s.id=n.snorder_id AND s.pais='BR') THEN
     UPDATE public.nf_recebimento_proto
        SET status_proto='recusada', atualizado_em=now()
      WHERE id=n.recebimento_id AND decisao_origem='planilha' AND status_proto='pendente';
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
$function$;

-- Cria e vincula uma nova Snorder atomicamente, reutilizando as regras e permissões de snorder_criar.
CREATE OR REPLACE FUNCTION public.nf_recebimento_criar_snorder(
 p_id uuid,
 p_orcamento_id text,
 p_categoria text,
 p_fornecedor text,
 p_valor numeric,
 p_estouro text DEFAULT NULL
)
RETURNS public.nf_recebimento_proto
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
DECLARE
 p public.nf_recebimento_proto;
 s public.snorders;
 anterior public.snorders;
 n public.snorder_nfs;
 v_cnpj text;
BEGIN
 IF NOT public.usuario_pode_recebimento_nfs() OR NOT public.usuario_pode_snorder() THEN
   RAISE EXCEPTION 'not_authorized' USING ERRCODE='42501';
 END IF;
 SELECT * INTO p FROM public.nf_recebimento_proto WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'registro_nao_encontrado' USING ERRCODE='P0002'; END IF;
 IF p.status_proto='recusada' THEN
   RAISE EXCEPTION 'nf_recusada: volte a NF para pendente antes de criar uma Snorder.' USING ERRCODE='22023';
 END IF;
 IF NOT EXISTS (SELECT 1 FROM public.orcamentos o WHERE o.id=p_orcamento_id AND o.pais='BR') THEN
   RAISE EXCEPTION 'orcamento_fora_brasil: escolha um orçamento do Brasil.' USING ERRCODE='22023';
 END IF;
 IF p.valor IS NULL OR p.valor<=0 OR p_valor IS NULL OR round(p_valor,2)<p.valor THEN
   RAISE EXCEPTION 'valor_menor_nf: o valor da Snorder não pode ser menor que o valor da NF.' USING ERRCODE='22023';
 END IF;

 SELECT * INTO n FROM public.snorder_nfs WHERE recebimento_id=p.id;
 IF n.id IS NOT NULL THEN
   SELECT * INTO anterior FROM public.snorders WHERE id=n.snorder_id;
 ELSE
   SELECT * INTO anterior FROM public.snorders WHERE numero=public._nf_sno_normaliza(p.snorder_numero);
 END IF;
 IF anterior.id IS NOT NULL AND anterior.status<>'Cancelada' THEN
   RAISE EXCEPTION 'nf_ja_tem_snorder: esta NF já está vinculada à %.',anterior.numero USING ERRCODE='22023';
 END IF;
 IF n.status='Paga' THEN
   RAISE EXCEPTION 'nf_paga: esta NF já está paga.' USING ERRCODE='22023';
 END IF;
 IF anterior.pais IS NOT NULL AND anterior.pais<>'BR' THEN
   RAISE EXCEPTION 'orcamento_fora_brasil: esta NF está vinculada a outro país.' USING ERRCODE='22023';
 END IF;

 s := public.snorder_criar(p_orcamento_id,p_categoria,p_fornecedor,p_valor,
        'Criada a partir do Recebimento de NFs' || COALESCE(' - NF '||nullif(p.numero_nf,''),''),p_estouro);

 v_cnpj := regexp_replace(COALESCE(p.cnpj,''),'[^0-9]','','g');
 IF length(v_cnpj)=14 THEN
   UPDATE public.snorders SET fornecedor_cnpj=v_cnpj WHERE id=s.id;
 END IF;

 PERFORM set_config('snack.nf_vinculo','on',true);
 UPDATE public.nf_recebimento_proto
    SET snorder_numero=s.numero,
        orcamento_snorder=s.orcamento_id,
        cliente_projeto_snorder=concat_ws(' / ',nullif(s.cliente,''),nullif(s.projeto,'')),
        categoria_snorder=CASE s.categoria WHEN 'cache' THEN 'Cachê' WHEN 'producao' THEN 'Produção'
                           WHEN 'midia' THEN 'Mídia' WHEN 'frila' THEN 'Freela' ELSE s.categoria END,
        snorder_vinculo_preservado=true,
        atualizado_em=now()
  WHERE id=p.id
  RETURNING * INTO p;
 PERFORM set_config('snack.nf_vinculo','',true);

 RETURN p;
END;
$f$;

CREATE OR REPLACE FUNCTION public._nf_sno_aprovada()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $f$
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
$f$;

CREATE TRIGGER nf_sno_aprovada
 AFTER UPDATE OF status ON public.snorders
 FOR EACH ROW WHEN (OLD.status='Pendente' AND NEW.status='Ativa' AND NEW.pais='BR')
 EXECUTE FUNCTION public._nf_sno_aprovada();

REVOKE ALL ON FUNCTION public._nf_sno_antes_gravar() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_sno_espelhar(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_sno_depois_inserir() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_proto_preservar_vinculo() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_proto_validar_aceite() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_proto_sincronizar() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._nf_sno_aprovada() FROM PUBLIC,anon,authenticated;

REVOKE ALL ON FUNCTION public.nf_recebimento_snorder_opcional_ate() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.nf_recebimento_snorder_opcional_ate() TO authenticated,service_role;
REVOKE ALL ON FUNCTION public.nf_recebimento_regras() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.nf_recebimento_regras() TO authenticated,service_role;
REVOKE ALL ON FUNCTION public.nf_recebimento_criar_snorder(uuid,text,text,text,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.nf_recebimento_criar_snorder(uuid,text,text,text,numeric,text) TO authenticated,service_role;

NOTIFY pgrst,'reload schema';
COMMIT;
