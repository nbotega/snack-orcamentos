-- Snorder — estouro de saldo com aprovação de administrador (Daniel Zaccheu)
-- Roda DEPOIS de migrations/2026-11-27_snorder.sql (que não é alterada). Idempotente.
--
-- Regra nova:
--  * Quem NÃO é admin continua bloqueado quando o valor passa do saldo da categoria, mas pode PEDIR APROVAÇÃO:
--    a Snorder fica com status 'Pendente', recebe número de controle, NÃO desconta do saldo e não gera PDF.
--  * Administrador aprova o pedido (snorder_aprovar_estouro) ou salva direto acima do saldo (snorder_criar com
--    p_estouro = 'direto'). Fica registrado quem aprovou, quando e quanto passou do saldo.
--  * Quem pode aprovar é decidido AQUI, no banco (usuarios_acesso.admin, ativo). A tela só esconde/mostra botões.
--  * Cancelar (com motivo) também vale para pedido pendente: serve de "recusar" ou "retirar pedido".
--  * RLS igual à anterior: leitura para logados; nenhuma escrita direta, só pelas funções.

-- ---------------------------------------------------------------- colunas e status
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS estouro_aprovado_por   text;          -- e-mail do admin
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS estouro_aprovado_nome  text;
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS estouro_aprovado_em    timestamptz;
ALTER TABLE public.snorders ADD COLUMN IF NOT EXISTS estouro_excedente      numeric(14,2); -- quanto passou do saldo

ALTER TABLE public.snorders DROP CONSTRAINT IF EXISTS snorders_status_check;
ALTER TABLE public.snorders ADD CONSTRAINT snorders_status_check CHECK (status IN ('Ativa','Cancelada','Pendente'));

CREATE INDEX IF NOT EXISTS snorders_pendentes_idx ON public.snorders (criado_em DESC) WHERE status = 'Pendente';

-- ---------------------------------------------------------------- admin (só no banco)
CREATE OR REPLACE FUNCTION public.usuario_admin_snorder()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT ativo IS NOT FALSE AND admin IS TRUE
    FROM public.usuarios_acesso
    WHERE lower(email) = lower(auth.jwt()->>'email')
    LIMIT 1
  ), false);
$$;

-- ---------------------------------------------------------------- criar (substitui a versão de 5 parâmetros)
-- p_estouro: NULL  = comportamento de antes (bloqueia se passar do saldo)
--            'pedir'  = se passar do saldo, cria como 'Pendente' (qualquer usuário com a aba)
--            'direto' = se passar do saldo, cria já 'Ativa' com estouro aprovado (SÓ admin)
-- Se o valor cabe no saldo, qualquer modo cria 'Ativa' normal.
DROP FUNCTION IF EXISTS public.snorder_criar(text, text, text, numeric, text);

CREATE OR REPLACE FUNCTION public.snorder_criar(
  p_orcamento_id text,
  p_categoria    text,
  p_fornecedor   text,
  p_valor        numeric,
  p_observacoes  text DEFAULT NULL,
  p_estouro      text DEFAULT NULL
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
$$;

-- ---------------------------------------------------------------- aprovar estouro (SÓ admin)
CREATE OR REPLACE FUNCTION public.snorder_aprovar_estouro(p_id uuid)
RETURNS public.snorders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email    text := lower(auth.jwt() ->> 'email');
  v_nome     text;
  v_orc_id   text;
  o          public.orcamentos;
  s          public.snorders;
  v_previsto numeric;
  v_comprom  numeric;
  v_saldo    numeric;
  r          public.snorders;
BEGIN
  IF NOT public.usuario_pode_snorder() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF NOT public.usuario_admin_snorder() THEN
    RAISE EXCEPTION 'not_admin' USING ERRCODE = '42501';
  END IF;
  SELECT orcamento_id INTO v_orc_id FROM public.snorders WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_encontrada' USING ERRCODE = 'P0002'; END IF;

  -- mesma ordem de trava do snorder_criar: primeiro o orçamento, depois a Snorder
  SELECT * INTO o FROM public.orcamentos WHERE id = v_orc_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'orcamento_nao_encontrado' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO s FROM public.snorders WHERE id = p_id FOR UPDATE;
  IF s.status <> 'Pendente' THEN
    RAISE EXCEPTION 'snorder_nao_pendente' USING ERRCODE = 'P0002';
  END IF;
  IF o.status <> 'Aprovada' THEN
    RAISE EXCEPTION 'orcamento_nao_aprovado' USING ERRCODE = '22023';
  END IF;

  v_previsto := round(public.snorder_previsto(o, s.categoria), 2);
  SELECT COALESCE(SUM(valor), 0) INTO v_comprom
    FROM public.snorders WHERE orcamento_id = o.id AND categoria = s.categoria AND status = 'Ativa';
  v_saldo := v_previsto - v_comprom;

  SELECT COALESCE(NULLIF(btrim(nome), ''), split_part(v_email, '@', 1)) INTO v_nome
    FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;

  UPDATE public.snorders
     SET status = 'Ativa',
         saldo_antes = v_saldo, saldo_depois = v_saldo - s.valor,           -- saldo no momento da aprovação
         estouro_excedente = GREATEST(s.valor - v_saldo, 0),
         estouro_aprovado_por = v_email, estouro_aprovado_nome = COALESCE(v_nome, v_email), estouro_aprovado_em = now()
   WHERE id = p_id
   RETURNING * INTO r;
  RETURN r;
END;
$$;

-- ---------------------------------------------------------------- cancelar (agora também vale para 'Pendente')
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
   WHERE id = p_id AND status IN ('Ativa','Pendente')
   RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'snorder_nao_ativa' USING ERRCODE = 'P0002'; END IF;
  RETURN r;
END;
$$;

-- ---------------------------------------------------------------- permissões (só logados)
REVOKE ALL ON FUNCTION public.usuario_admin_snorder() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_criar(text, text, text, numeric, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_aprovar_estouro(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.snorder_cancelar(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.usuario_admin_snorder() TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_criar(text, text, text, numeric, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_aprovar_estouro(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.snorder_cancelar(uuid, text) TO authenticated;
