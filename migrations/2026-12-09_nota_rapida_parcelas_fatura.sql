-- Nota rápida: parcelamento, fatura do cartão e categorias extras do "O que é".
-- Pedido do Nick (Financeiro), 09/12/2026. Idempotente. Projeto jibstoejwfvpzlhymoxe.
--
-- 1) pagamentos: cada parcela é uma linha própria.
--    parcela_grupo liga as parcelas da mesma compra; parcela_num/parcela_total = "3/10".
--    Linhas sem parcelamento (todas as 175 já existentes) ficam com as 3 colunas nulas.
-- 2) pagamentos.fatura_cartao: mês da fatura do cartão ('AAAA-MM'), definido no Validar NF Rápida.
-- 3) usuarios_acesso.nota_rapida_categorias_extras: mostra as categorias extras no "O que é"
--    (Viagens, Ferramentas, Capex, Portugal, Manutenção de Imóvel, Material de Escritório,
--    Tarifa Bancária, New Business). Liberado para Luciene, Daniel e Nick (contas identificadas pelo id do Auth).
-- 4) nf_rapida_relatorio(): passa a devolver parcela e fatura do cartão (mesmos filtros, mesma permissão).
-- Não altera nem apaga dados existentes (só o UPDATE da flag nova das 3 contas).

ALTER TABLE public.pagamentos
  ADD COLUMN IF NOT EXISTS parcela_grupo uuid,
  ADD COLUMN IF NOT EXISTS parcela_num smallint,
  ADD COLUMN IF NOT EXISTS parcela_total smallint,
  ADD COLUMN IF NOT EXISTS fatura_cartao text;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pagamentos_parcela_chk') THEN
    ALTER TABLE public.pagamentos ADD CONSTRAINT pagamentos_parcela_chk CHECK (
      (parcela_num IS NULL AND parcela_total IS NULL)
      OR (parcela_total BETWEEN 1 AND 21 AND parcela_num BETWEEN 1 AND parcela_total)
    );
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'pagamentos_fatura_cartao_chk') THEN
    ALTER TABLE public.pagamentos ADD CONSTRAINT pagamentos_fatura_cartao_chk CHECK (
      fatura_cartao IS NULL OR fatura_cartao ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
    );
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS pagamentos_parcela_grupo_idx ON public.pagamentos (parcela_grupo) WHERE parcela_grupo IS NOT NULL;

COMMENT ON COLUMN public.pagamentos.parcela_grupo IS 'Nota rápida parcelada: id comum a todas as parcelas da mesma compra.';
COMMENT ON COLUMN public.pagamentos.parcela_num IS 'Nota rápida parcelada: número desta parcela (1..parcela_total).';
COMMENT ON COLUMN public.pagamentos.parcela_total IS 'Nota rápida parcelada: total de parcelas (1 a 21).';
COMMENT ON COLUMN public.pagamentos.fatura_cartao IS 'Mês da fatura do cartão a que a despesa pertence (AAAA-MM). Definido no Validar NF Rápida.';

ALTER TABLE public.usuarios_acesso
  ADD COLUMN IF NOT EXISTS nota_rapida_categorias_extras boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN public.usuarios_acesso.nota_rapida_categorias_extras IS
  'Mostra as categorias extras no "O que é" da Nota rápida. Liberado em Configuração → Usuários.';

-- Luciene: e3a07c48-5692-4563-8eb4-316e29194342
-- Daniel:  dd535254-2a3c-44c6-8ba2-cf3f14059bc7
-- Nick (conta financeiro da plataforma): bbb20865-ecfe-4e49-a7f1-984ac3fe281b
UPDATE public.usuarios_acesso ua
SET nota_rapida_categorias_extras = true
FROM auth.users u
WHERE lower(u.email) = lower(ua.email)
  AND u.id IN (
    'e3a07c48-5692-4563-8eb4-316e29194342',
    'dd535254-2a3c-44c6-8ba2-cf3f14059bc7',
    'bbb20865-ecfe-4e49-a7f1-984ac3fe281b'
  )
  AND ua.nota_rapida_categorias_extras IS NOT TRUE;

-- O tipo de retorno muda (colunas novas), então a função é recriada com a mesma assinatura e os mesmos grants.
DROP FUNCTION IF EXISTS public.nf_rapida_relatorio(text, date, date, text);

CREATE FUNCTION public.nf_rapida_relatorio(
  p_status text DEFAULT 'todas',
  p_de date DEFAULT NULL,
  p_ate date DEFAULT NULL,
  p_pais text DEFAULT NULL
)
RETURNS TABLE (
  id uuid, orcamento_id text, valor numeric, tipo text, final_cartao text, data_compra date,
  observacoes text, status text, registrado_por text, registrado_em timestamptz, anexo_path text, pais text,
  parcela_num smallint, parcela_total smallint, fatura_cartao text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text := lower(coalesce(nullif(trim(p_status), ''), 'todas'));
BEGIN
  IF NOT public.usuario_pode_relatorio_nf_rapida() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF v_status NOT IN ('todas', 'pendente', 'validada') THEN
    RAISE EXCEPTION 'invalid_status' USING ERRCODE = '22023';
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    p.orcamento_id,
    p.valor,
    p.descricao,
    p.final_cartao,
    p.data_compra,
    p.obs,
    CASE WHEN p.validado THEN 'Validada'::text ELSE 'Pendente'::text END,
    COALESCE(
      nullif(trim(ua.nome), ''),
      nullif(trim(u.raw_user_meta_data->>'nome'), ''),
      nullif(trim(u.raw_user_meta_data->>'name'), ''),
      '—'
    ),
    COALESCE(p.created_at, (p.data_pagamento::timestamp AT TIME ZONE 'UTC')),
    p.anexo_url,
    p.pais,
    p.parcela_num,
    p.parcela_total,
    p.fatura_cartao
  FROM public.pagamentos p
  LEFT JOIN auth.users u ON u.id = p.created_by
  LEFT JOIN public.usuarios_acesso ua ON lower(ua.email) = lower(u.email)
  WHERE p.origem = 'nota_rapida'
    AND (p_pais IS NULL OR p_pais = '' OR p.pais = p_pais)
    AND (
      v_status = 'todas'
      OR (v_status = 'pendente' AND p.validado IS NOT TRUE)
      OR (v_status = 'validada' AND p.validado IS TRUE)
    )
    AND (p_de IS NULL OR p.data_compra >= p_de)
    AND (p_ate IS NULL OR p.data_compra <= p_ate)
  ORDER BY p.data_compra DESC NULLS LAST, p.created_at DESC, p.parcela_grupo, p.parcela_num;
END;
$$;

REVOKE ALL ON FUNCTION public.nf_rapida_relatorio(text, date, date, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nf_rapida_relatorio(text, date, date, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.nf_rapida_relatorio(text, date, date, text) TO authenticated;
