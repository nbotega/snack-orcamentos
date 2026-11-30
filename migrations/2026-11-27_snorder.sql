-- Módulo Snorder — previsão de custos externos por orçamento aprovado (Asana "Snorder", Daniel Zaccheu)
-- Rodar no Supabase (projeto jibstoejwfvpzlhymoxe) ANTES ou logo depois do merge. Idempotente.
-- Enquanto não rodar, a aba abre e mostra um aviso ("falta ativar no banco") em vez de quebrar.
--
-- Regras (todas no banco, a tela só mostra):
--  * só orçamento com status 'Aprovada';
--  * uma categoria por Snorder: cache, producao, midia ou frila;
--  * saldo da categoria = custo previsto da categoria no orçamento (mesma conta do app: itens de cachê/produção,
--    mídia, freelas; × meses se "custos mensais"; categoria marcada como repasse não tem saldo)
--    menos a soma das Snorders ATIVAS da mesma categoria no mesmo orçamento;
--  * não salva se o valor passar do saldo;
--  * número de controle SNO-AAAA-NNNN, sequencial por ano, nunca reaproveitado;
--  * cancelar = status 'Cancelada' (devolve o saldo); não existe exclusão.
-- Quem usa: administradores ou quem tiver a aba 'snorder' marcada em Configuração → Usuários
-- (liberada à parte, como Pipeline e SnackFlow: "Todas as abas" (*) NÃO inclui a Snorder).
-- Sem e-mails fixos no código.

-- ---------------------------------------------------------------- tabelas
CREATE TABLE IF NOT EXISTS public.snorders (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ano                  integer NOT NULL,
  seq                  integer NOT NULL,
  numero               text NOT NULL UNIQUE,                 -- 'SNO-2026-0001'
  orcamento_id         text NOT NULL,                        -- orcamentos.id (sem FK, igual aos outros módulos)
  categoria            text NOT NULL CHECK (categoria IN ('cache','producao','midia','frila')),
  fornecedor           text NOT NULL CHECK (length(btrim(fornecedor)) > 0),
  valor                numeric(14,2) NOT NULL CHECK (valor > 0),
  cliente              text NOT NULL,                        -- cópia do orçamento no momento da emissão
  projeto              text,                                 -- nome do orçamento (idem)
  pais                 text NOT NULL DEFAULT 'BR',
  observacoes          text,
  saldo_antes          numeric(14,2) NOT NULL,               -- saldo da categoria antes desta Snorder (auditoria)
  saldo_depois         numeric(14,2) NOT NULL,
  status               text NOT NULL DEFAULT 'Ativa' CHECK (status IN ('Ativa','Cancelada')),
  criado_por_email     text NOT NULL,
  criado_por_nome      text NOT NULL,
  criado_em            timestamptz NOT NULL DEFAULT now(),
  cancelado_por_email  text,
  cancelado_por_nome   text,
  cancelado_em         timestamptz,
  motivo_cancelamento  text,
  CONSTRAINT snorders_ano_seq UNIQUE (ano, seq)
);

CREATE INDEX IF NOT EXISTS snorders_orcamento_idx ON public.snorders (orcamento_id, categoria) WHERE status = 'Ativa';
CREATE INDEX IF NOT EXISTS snorders_criado_em_idx ON public.snorders (criado_em DESC);

-- contador por ano (uma linha por ano; trava a linha enquanto a transação roda, então não repete número)
CREATE TABLE IF NOT EXISTS public.snorder_contador (
  ano     integer PRIMARY KEY,
  ultimo  integer NOT NULL DEFAULT 0
);

-- RLS: usuário autenticado só LÊ as Snorders; criar e cancelar só pelas funções abaixo (valida saldo e permissão).
ALTER TABLE public.snorders ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS snorders_leitura ON public.snorders;
CREATE POLICY snorders_leitura ON public.snorders FOR SELECT TO authenticated USING (true);
ALTER TABLE public.snorder_contador ENABLE ROW LEVEL SECURITY;   -- sem política: ninguém acessa direto
REVOKE ALL ON public.snorder_contador FROM anon, authenticated;
REVOKE ALL ON public.snorders FROM anon;
REVOKE INSERT, UPDATE, DELETE ON public.snorders FROM authenticated;
GRANT SELECT ON public.snorders TO authenticated;

-- ---------------------------------------------------------------- permissão
CREATE OR REPLACE FUNCTION public.usuario_pode_snorder()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT ativo IS NOT FALSE AND (admin OR 'snorder' = ANY(abas))
    FROM public.usuarios_acesso
    WHERE lower(email) = lower(auth.jwt()->>'email')
    LIMIT 1
  ), false);
$$;

-- ---------------------------------------------------------------- previsto da categoria (mesma conta do app: previstoPorCategoria)
CREATE OR REPLACE FUNCTION public.snorder_previsto(o public.orcamentos, p_cat text)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $$
DECLARE
  v_mult  numeric := CASE WHEN COALESCE(o.custos_mensais, false) THEN COALESCE(NULLIF(o.meses, 0), 1) ELSE 1 END;
  v_itens jsonb;
  v_soma  numeric;
BEGIN
  IF p_cat NOT IN ('cache','producao','midia','frila') THEN RETURN 0; END IF;
  -- categoria marcada como repasse não é custo da Snack
  IF COALESCE((o.repasse ->> p_cat) IN ('true','t'), false) THEN RETURN 0; END IF;

  IF p_cat = 'midia' THEN
    RETURN COALESCE(o.midia, 0) * v_mult;
  END IF;

  IF p_cat = 'frila' THEN
    v_itens := COALESCE(o.frilas, '[]'::jsonb);
  ELSIF p_cat = 'cache' THEN
    v_itens := COALESCE(o.caches_itens, '[]'::jsonb);
  ELSE
    v_itens := COALESCE(o.producao_itens, '[]'::jsonb);
  END IF;
  IF jsonb_typeof(v_itens) <> 'array' THEN v_itens := '[]'::jsonb; END IF;

  -- cachê e produção: se há itens detalhados, vale a soma deles; senão o total digitado. Freela: só itens.
  IF p_cat = 'frila' OR jsonb_array_length(v_itens) > 0 THEN
    SELECT COALESCE(SUM(CASE WHEN jsonb_typeof(e -> 'valor') IN ('number','string')
                              AND (e ->> 'valor') ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$'
                             THEN (e ->> 'valor')::numeric ELSE 0 END), 0)
      INTO v_soma
      FROM jsonb_array_elements(v_itens) AS e;
    RETURN v_soma * v_mult;
  END IF;
  RETURN COALESCE(CASE WHEN p_cat = 'cache' THEN o.caches ELSE o.producao END, 0) * v_mult;
END;
$$;

-- ---------------------------------------------------------------- saldo por categoria de um orçamento
CREATE OR REPLACE FUNCTION public.snorder_saldo(p_orcamento_id text)
RETURNS TABLE (categoria text, previsto numeric, comprometido numeric, saldo numeric)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  o public.orcamentos;
BEGIN
  IF NOT public.usuario_pode_snorder() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO o FROM public.orcamentos WHERE id = p_orcamento_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'orcamento_nao_encontrado' USING ERRCODE = 'P0002'; END IF;
  RETURN QUERY
  SELECT c.cat,
         round(public.snorder_previsto(o, c.cat), 2),
         COALESCE((SELECT SUM(s.valor) FROM public.snorders s
                    WHERE s.orcamento_id = o.id AND s.categoria = c.cat AND s.status = 'Ativa'), 0),
         round(public.snorder_previsto(o, c.cat), 2)
           - COALESCE((SELECT SUM(s.valor) FROM public.snorders s
                        WHERE s.orcamento_id = o.id AND s.categoria = c.cat AND s.status = 'Ativa'), 0)
    FROM (VALUES ('cache'),('producao'),('midia'),('frila')) AS c(cat);
END;
$$;

-- ---------------------------------------------------------------- criar
CREATE OR REPLACE FUNCTION public.snorder_criar(
  p_orcamento_id text,
  p_categoria    text,
  p_fornecedor   text,
  p_valor        numeric,
  p_observacoes  text DEFAULT NULL
)
RETURNS public.snorders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  o          public.orcamentos;
  v_email    text := lower(auth.jwt() ->> 'email');
  v_nome     text;
  v_valor    numeric(14,2);
  v_previsto numeric;
  v_comprom  numeric;
  v_saldo    numeric;
  v_ano      integer := extract(year FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_seq      integer;
  r          public.snorders;
BEGIN
  IF NOT public.usuario_pode_snorder() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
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
    FROM public.snorders WHERE orcamento_id = o.id AND categoria = p_categoria AND status = 'Ativa';
  v_saldo := v_previsto - v_comprom;
  IF v_valor > v_saldo THEN
    RAISE EXCEPTION 'saldo_insuficiente' USING ERRCODE = '22023',
      DETAIL = format('saldo=%s;valor=%s;previsto=%s', v_saldo, v_valor, v_previsto);
  END IF;

  SELECT COALESCE(NULLIF(btrim(nome), ''), split_part(v_email, '@', 1)) INTO v_nome
    FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;

  INSERT INTO public.snorder_contador AS c (ano, ultimo) VALUES (v_ano, 1)
    ON CONFLICT (ano) DO UPDATE SET ultimo = c.ultimo + 1
    RETURNING c.ultimo INTO v_seq;

  INSERT INTO public.snorders (ano, seq, numero, orcamento_id, categoria, fornecedor, valor, cliente, projeto, pais,
                               observacoes, saldo_antes, saldo_depois, criado_por_email, criado_por_nome)
  VALUES (v_ano, v_seq, 'SNO-' || v_ano || '-' || lpad(v_seq::text, 4, '0'), o.id, p_categoria, btrim(p_fornecedor),
          v_valor, o.cliente, o.projeto, o.pais, NULLIF(btrim(COALESCE(p_observacoes, '')), ''),
          v_saldo, v_saldo - v_valor, v_email, COALESCE(v_nome, v_email))
  RETURNING * INTO r;
  RETURN r;
END;
$$;

-- ---------------------------------------------------------------- cancelar (soft; devolve o saldo)
CREATE OR REPLACE FUNCTION public.snorder_cancelar(p_id uuid, p_motivo text)
RETURNS public.snorders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email text := lower(auth.jwt() ->> 'email');
  v_nome  text;
  r       public.snorders;
BEGIN
  IF NOT public.usuario_pode_snorder() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF p_motivo IS NULL OR length(btrim(p_motivo)) = 0 THEN
    RAISE EXCEPTION 'motivo_obrigatorio' USING ERRCODE = '22023';
  END IF;
  SELECT COALESCE(NULLIF(btrim(nome), ''), split_part(v_email, '@', 1)) INTO v_nome
    FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;
  UPDATE public.snorders
     SET status = 'Cancelada', cancelado_em = now(), cancelado_por_email = v_email,
         cancelado_por_nome = COALESCE(v_nome, v_email), motivo_cancelamento = btrim(p_motivo)
   WHERE id = p_id AND status = 'Ativa'
   RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_ativa' USING ERRCODE = 'P0002'; END IF;
  RETURN r;
END;
$$;

-- só usuários logados chamam as funções (anon não)
REVOKE ALL ON FUNCTION public.usuario_pode_snorder() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_previsto(public.orcamentos, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_saldo(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_criar(text, text, text, numeric, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_cancelar(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.usuario_pode_snorder() TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_previsto(public.orcamentos, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_saldo(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_criar(text, text, text, numeric, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_cancelar(uuid, text) TO authenticated;
