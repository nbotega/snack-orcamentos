-- Snorder × NF (pedido do Nick, Financeiro, 14/12/2026). Roda DEPOIS das migrações de Snorder. Idempotente.
--
-- O que faz:
--  * Cada NF enviada pelo formulário "RECEBIMENTO NFs OFICIAL" (Apps Script) com Nº da Snorder vira uma linha em
--    snorder_nfs. Uma Snorder por contratação, várias NFs (parcelas 1, 2, 3…) controladas pelo saldo da Snorder.
--  * O Apps Script fala com o banco por 4 funções RPC (nf_snorder_*), chamadas com a chave pública (anon) MAIS um
--    segredo compartilhado. O segredo fica só nas Propriedades do script (Apps Script) e, aqui, só o HASH SHA-256
--    (tabela integracao_segredos, sem acesso pela API). Segredo errado = recusa; 20 erros em 15 min do mesmo IP = bloqueio.
--  * A NF entra mesmo acima do saldo, ou com CNPJ / fornecedor diferentes da Snorder: entra COM ALERTA (não bloqueia).
--    Snorder inexistente, cancelada ou aguardando aprovação é recusada.
--  * Leitura pelo app (RLS): administradores e área Financeiro veem tudo; quem tem acesso a orçamentos vê as NFs dos
--    jobs do(s) país(es) liberado(s). Ninguém grava direto: só as funções (Apps Script) e "marcar paga" (financeiro/admin).
--  * snorders.fornecedor_cnpj (opcional, só números): quando preenchido, o CNPJ da NF é conferido.
-- Sem e-mails nem segredos neste arquivo. O hash do segredo é gravado à parte (ver docs/2026-12-14_snorder_nf.md).

-- ---------------------------------------------------------------- CNPJ do fornecedor na Snorder (opcional)
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS fornecedor_cnpj text;
ALTER TABLE public.snorders DROP CONSTRAINT IF EXISTS snorders_fornecedor_cnpj_check;
ALTER TABLE public.snorders ADD CONSTRAINT snorders_fornecedor_cnpj_check
  CHECK (fornecedor_cnpj IS NULL OR fornecedor_cnpj ~ '^[0-9]{14}$');

-- ---------------------------------------------------------------- NFs ligadas às Snorders
CREATE TABLE IF NOT EXISTS public.snorder_nfs (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  origem           text NOT NULL DEFAULT 'form',            -- 'form' = formulário RECEBIMENTO NFs OFICIAL
  origem_id        text NOT NULL,                           -- ID da linha na aba db_fornecedores (coluna A)
  snorder_id       uuid NOT NULL REFERENCES public.snorders(id),
  snorder_numero   text NOT NULL,
  orcamento_id     text NOT NULL,                           -- cópia da Snorder (orcamentos.id), para RLS e somas por job
  numero_nf        text,
  valor            numeric(14,2) NOT NULL CHECK (valor > 0),
  cnpj             text,                                    -- só números
  razao_social     text,
  data_emissao     date,
  data_vencimento  date,
  arquivo_url      text,                                    -- link do Drive (pasta do financeiro)
  status           text NOT NULL DEFAULT 'NF recebida' CHECK (status IN ('NF recebida','Aprovada','Reprovada','Paga')),
  alertas          text[] NOT NULL DEFAULT '{}',            -- saldo_excedido | cnpj_diferente | fornecedor_diferente
  saldo_antes      numeric(14,2),                           -- saldo da Snorder quando a NF chegou (auditoria)
  recebida_em      timestamptz NOT NULL DEFAULT now(),
  status_em        timestamptz,
  pago_em          date,
  pago_por_email   text,                                    -- quando marcada paga pelo app
  atualizado_em    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT snorder_nfs_origem_uk UNIQUE (origem, origem_id)
);
CREATE INDEX IF NOT EXISTS snorder_nfs_snorder_idx ON public.snorder_nfs (snorder_id, recebida_em);
CREATE INDEX IF NOT EXISTS snorder_nfs_orc_idx ON public.snorder_nfs (orcamento_id);

-- segredo da integração (só o hash) e registro de tentativas com segredo errado
CREATE TABLE IF NOT EXISTS public.integracao_segredos (
  nome       text PRIMARY KEY,
  hash       text NOT NULL CHECK (hash ~ '^[0-9a-f]{64}$'),   -- sha256 em hex
  criado_em  timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.integracao_falhas (
  id      bigserial PRIMARY KEY,
  nome    text NOT NULL,
  origem  text NOT NULL,
  em      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS integracao_falhas_idx ON public.integracao_falhas (nome, origem, em DESC);

ALTER TABLE public.snorder_nfs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integracao_segredos ENABLE ROW LEVEL SECURITY;   -- sem política: ninguém acessa pela API
ALTER TABLE public.integracao_falhas ENABLE ROW LEVEL SECURITY;     -- idem
REVOKE ALL ON public.integracao_segredos FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.integracao_falhas FROM PUBLIC, anon, authenticated;
REVOKE ALL ON SEQUENCE public.integracao_falhas_id_seq FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.snorder_nfs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.snorder_nfs TO authenticated;

-- ---------------------------------------------------------------- permissões de leitura (app)
CREATE OR REPLACE FUNCTION public.usuario_financeiro_ou_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT ativo IS NOT FALSE AND (admin IS TRUE OR 'Financeiro' = ANY(COALESCE(areas, '{}')))
    FROM public.usuarios_acesso
    WHERE lower(email) = lower(auth.jwt()->>'email')
    LIMIT 1
  ), false);
$$;

CREATE OR REPLACE FUNCTION public.usuario_pode_ver_nf_snorder(p_orcamento_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT u.ativo IS NOT FALSE AND (
             u.admin IS TRUE
          OR 'Financeiro' = ANY(COALESCE(u.areas, '{}'))
          OR ( ('*' = ANY(COALESCE(u.abas, '{}')) OR 'orcamentos' = ANY(COALESCE(u.abas, '{}')) OR 'snorder' = ANY(COALESCE(u.abas, '{}')))
               AND EXISTS (SELECT 1 FROM public.orcamentos o
                            WHERE o.id = p_orcamento_id AND o.pais = ANY(COALESCE(u.paises, '{}'))) )
           )
    FROM public.usuarios_acesso u
    WHERE lower(u.email) = lower(auth.jwt()->>'email')
    LIMIT 1
  ), false);
$$;

DROP POLICY IF EXISTS snorder_nfs_leitura ON public.snorder_nfs;
CREATE POLICY snorder_nfs_leitura ON public.snorder_nfs FOR SELECT TO authenticated
  USING (public.usuario_pode_ver_nf_snorder(orcamento_id));

-- ---------------------------------------------------------------- auxiliares (não expostas)
CREATE OR REPLACE FUNCTION public._nf_snorder_autoriza(p_segredo text)
RETURNS text            -- NULL = autorizado; senão o código do erro
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_ip     text := '';
  v_hash   text;
  v_falhas integer;
BEGIN
  BEGIN
    v_ip := split_part(COALESCE(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ''), ',', 1);
  EXCEPTION WHEN others THEN v_ip := '';
  END;
  v_ip := left(COALESCE(NULLIF(btrim(v_ip), ''), '?'), 64);
  SELECT count(*) INTO v_falhas FROM public.integracao_falhas
   WHERE nome = 'nf_snorder' AND origem = v_ip AND em > now() - interval '15 minutes';
  IF v_falhas >= 20 THEN RETURN 'muitas_tentativas'; END IF;
  SELECT hash INTO v_hash FROM public.integracao_segredos WHERE nome = 'nf_snorder';
  IF v_hash IS NULL THEN RETURN 'nao_configurado'; END IF;
  IF p_segredo IS NULL OR length(p_segredo) < 32 OR encode(extensions.digest(p_segredo, 'sha256'), 'hex') <> v_hash THEN
    INSERT INTO public.integracao_falhas (nome, origem) VALUES ('nf_snorder', v_ip);
    DELETE FROM public.integracao_falhas WHERE em < now() - interval '2 days';
    RETURN 'nao_autorizado';
  END IF;
  RETURN NULL;
END;
$$;

-- 'sno-2026-1', 'SNO 2026 0001', '2026-0001' -> 'SNO-2026-0001'
CREATE OR REPLACE FUNCTION public._nf_sno_normaliza(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE WHEN m IS NULL THEN NULL ELSE 'SNO-' || m[1] || '-' || lpad(ltrim(m[2], '0'), 4, '0') END
  FROM (SELECT regexp_match(upper(btrim(COALESCE(p, ''))), '^(?:SNO)?[^0-9]*([0-9]{4})[^0-9]*([0-9]{1,4})$') AS m) x;
$$;

CREATE OR REPLACE FUNCTION public._nf_norm_nome(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT btrim(regexp_replace(
           regexp_replace(
             regexp_replace(
               lower(translate(COALESCE(p, ''), 'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
                                                'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn')),
               '[^a-z0-9]+', ' ', 'g'),
             '(^| )(ltda|me|mei|epp|eireli|sa|s a|cia|e|de|da|do|das|dos|servicos|producoes|producao|comunicacao|digital)(?= |$)', ' ', 'g'),
           ' +', ' ', 'g'));
$$;

-- fornecedor da Snorder × razão social da NF: igual, um contém o outro, ou metade das palavras em comum
CREATE OR REPLACE FUNCTION public._nf_nome_bate(a text, b text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  na text := public._nf_norm_nome(a);
  nb text := public._nf_norm_nome(b);
  ta text[]; tb text[]; comuns integer; menor integer;
BEGIN
  IF na = '' OR nb = '' THEN RETURN true; END IF;     -- sem dado para comparar: não acusa
  IF na = nb OR position(na IN nb) > 0 OR position(nb IN na) > 0 THEN RETURN true; END IF;
  ta := ARRAY(SELECT DISTINCT w FROM unnest(string_to_array(na, ' ')) w WHERE length(w) >= 3);
  tb := ARRAY(SELECT DISTINCT w FROM unnest(string_to_array(nb, ' ')) w WHERE length(w) >= 3);
  menor := LEAST(COALESCE(array_length(ta, 1), 0), COALESCE(array_length(tb, 1), 0));
  IF menor = 0 THEN RETURN false; END IF;
  SELECT count(*) INTO comuns FROM unnest(ta) x WHERE x = ANY(tb);
  RETURN comuns * 2 >= menor AND comuns >= 1;
END;
$$;

-- ---------------------------------------------------------------- RPC 1: consultar a Snorder (formulário)
CREATE OR REPLACE FUNCTION public.nf_snorder_consultar(p_segredo text, p_numero text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
    'previsto', s.valor, 'faturado', v_fat, 'saldo', s.valor - v_fat, 'qtd_nfs', v_qtd);
END;
$$;

-- ---------------------------------------------------------------- RPC 2: registrar a NF (no envio do formulário)
CREATE OR REPLACE FUNCTION public.nf_snorder_registrar(
  p_segredo         text,
  p_origem_id       text,
  p_numero          text,
  p_valor           numeric,
  p_numero_nf       text DEFAULT NULL,
  p_cnpj            text DEFAULT NULL,
  p_razao_social    text DEFAULT NULL,
  p_data_emissao    date DEFAULT NULL,
  p_data_vencimento date DEFAULT NULL,
  p_arquivo_url     text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

-- ---------------------------------------------------------------- RPC 3: mudança de status (aprovar / reprovar / paga)
CREATE OR REPLACE FUNCTION public.nf_snorder_status(p_segredo text, p_origem_id text, p_status text, p_pago_em date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

-- ---------------------------------------------------------------- RPC 4: Snorders ativas sem NF há X dias (resumo diário)
CREATE OR REPLACE FUNCTION public.nf_snorder_sem_nf(p_segredo text, p_dias integer DEFAULT 15)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_err text;
BEGIN
  v_err := public._nf_snorder_autoriza(p_segredo);
  IF v_err IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'erro', v_err); END IF;
  RETURN jsonb_build_object('ok', true, 'itens', COALESCE((
    SELECT jsonb_agg(jsonb_build_object('numero', s.numero, 'fornecedor', s.fornecedor, 'cliente', s.cliente, 'projeto', s.projeto,
                                        'orcamento_id', s.orcamento_id, 'categoria', s.categoria, 'valor', s.valor,
                                        'dias', (current_date - (s.criado_em AT TIME ZONE 'America/Sao_Paulo')::date))
                     ORDER BY s.criado_em)
      FROM public.snorders s
     WHERE s.status = 'Ativa' AND s.pais = 'BR'
       AND s.criado_em < now() - make_interval(days => GREATEST(COALESCE(p_dias, 15), 0))
       AND NOT EXISTS (SELECT 1 FROM public.snorder_nfs n WHERE n.snorder_id = s.id AND n.status <> 'Reprovada')
  ), '[]'::jsonb));
END;
$$;

-- ---------------------------------------------------------------- app: CNPJ da Snorder e "marcar paga"
CREATE OR REPLACE FUNCTION public.snorder_definir_cnpj(p_id uuid, p_cnpj text)
RETURNS public.snorders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cnpj text := NULLIF(regexp_replace(COALESCE(p_cnpj, ''), '[^0-9]', '', 'g'), '');
  r      public.snorders;
BEGIN
  IF NOT (public.usuario_pode_snorder() OR public.usuario_financeiro_ou_admin()) THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF v_cnpj IS NOT NULL AND length(v_cnpj) <> 14 THEN RAISE EXCEPTION 'cnpj_invalido' USING ERRCODE = '22023'; END IF;
  UPDATE public.snorders SET fornecedor_cnpj = v_cnpj WHERE id = p_id AND status IN ('Ativa','Pendente') RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_ativa' USING ERRCODE = 'P0002'; END IF;
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION public.snorder_nf_marcar_paga(p_id uuid, p_pago_em date DEFAULT NULL)
RETURNS public.snorder_nfs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

-- ---------------------------------------------------------------- permissões
-- (o Supabase dá EXECUTE a anon/authenticated por padrão em funções novas: tira tudo e libera só o necessário)
REVOKE ALL ON FUNCTION public._nf_snorder_autoriza(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._nf_sno_normaliza(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._nf_norm_nome(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._nf_nome_bate(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.usuario_financeiro_ou_admin() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.usuario_pode_ver_nf_snorder(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.nf_snorder_consultar(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nf_snorder_registrar(text, text, text, numeric, text, text, text, date, date, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nf_snorder_status(text, text, text, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nf_snorder_sem_nf(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.snorder_definir_cnpj(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_nf_marcar_paga(uuid, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.usuario_financeiro_ou_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.usuario_pode_ver_nf_snorder(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_definir_cnpj(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_nf_marcar_paga(uuid, date) TO authenticated;
-- Apps Script: chave pública (anon) + segredo conferido dentro de cada função
GRANT EXECUTE ON FUNCTION public.nf_snorder_consultar(text, text) TO anon;
GRANT EXECUTE ON FUNCTION public.nf_snorder_registrar(text, text, text, numeric, text, text, text, date, date, text) TO anon;
GRANT EXECUTE ON FUNCTION public.nf_snorder_status(text, text, text, date) TO anon;
GRANT EXECUTE ON FUNCTION public.nf_snorder_sem_nf(text, integer) TO anon;
