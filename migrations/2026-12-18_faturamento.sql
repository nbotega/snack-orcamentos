-- =====================================================================
-- Módulo Faturamento (Aba confidencial) — Snack Orçamentos
-- Pedido: Daniel Financeiro (aprovado por Nelsinho em 18/12/2026)
-- Acesso estrito: Lucas, Daniel, Nick e Julio (RLS + RPC SECURITY DEFINER)
-- Reversível: migrations/rollback/2026-12-18_faturamento_down.sql
-- =====================================================================

-- 1. Controle de acesso próprio (não depende de admin nem '*')
CREATE TABLE IF NOT EXISTS public.faturamento_acesso (
  email text PRIMARY KEY CHECK (email = lower(trim(email))),
  nome text NOT NULL,
  pode_ver boolean NOT NULL DEFAULT true,
  criado_em timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.faturamento_acesso ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.faturamento_acesso FROM PUBLIC, anon, authenticated;

INSERT INTO public.faturamento_acesso (email, nome, pode_ver) VALUES
  ('faturamento@redesnack.com.br', 'Lucas Muller', true),
  ('daniel@redesnack.com.br', 'Daniel Mozart Zaccheu', true),
  ('financeiro@redesnack.com.br', 'Nick', true),
  ('julio.dias@redesnack.com.br', 'Julio Cezar Souza Dias', true)
ON CONFLICT (email) DO UPDATE
  SET nome = EXCLUDED.nome,
      pode_ver = EXCLUDED.pode_ver;

-- 2. Cabeçalho de faturamento por orçamento aprovado
CREATE TABLE IF NOT EXISTS public.faturamento_orcamentos (
  orcamento_id text PRIMARY KEY REFERENCES public.orcamentos(id) ON UPDATE CASCADE ON DELETE RESTRICT,
  pais text NOT NULL DEFAULT 'BR',
  receita_original numeric(14,2) NOT NULL,
  fee_mensal_original numeric NOT NULL,
  receita_ajustada numeric(14,2) NOT NULL CHECK (receita_ajustada > 0),
  faturado boolean NOT NULL DEFAULT true CHECK (faturado IS TRUE),
  criado_por text NOT NULL,
  criado_em timestamptz NOT NULL DEFAULT now(),
  atualizado_por text NOT NULL,
  atualizado_em timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.faturamento_orcamentos ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.faturamento_orcamentos FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS idx_fat_orc_pais ON public.faturamento_orcamentos (pais);

-- 3. Parcelas de faturamento (não alteram orcamentos.meses)
CREATE TABLE IF NOT EXISTS public.faturamento_parcelas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  orcamento_id text NOT NULL REFERENCES public.faturamento_orcamentos(orcamento_id) ON UPDATE CASCADE ON DELETE CASCADE,
  parcela_num integer NOT NULL CHECK (parcela_num >= 1),
  valor numeric(14,2) NOT NULL CHECK (valor > 0),
  data_vencimento date NOT NULL CHECK (data_vencimento BETWEEN DATE '2020-01-01' AND DATE '2100-12-31'),
  data_limite_faturamento date NOT NULL CHECK (data_limite_faturamento BETWEEN DATE '2020-01-01' AND DATE '2100-12-31'),
  data_pagamento date CHECK (data_pagamento IS NULL OR data_pagamento BETWEEN DATE '2020-01-01' AND DATE '2100-12-31'),
  numero_nf text,
  observacao text,
  criado_em timestamptz NOT NULL DEFAULT now(),
  atualizado_em timestamptz NOT NULL DEFAULT now(),
  UNIQUE (orcamento_id, parcela_num)
);

ALTER TABLE public.faturamento_parcelas ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.faturamento_parcelas FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS idx_fat_parc_orc ON public.faturamento_parcelas (orcamento_id);
CREATE INDEX IF NOT EXISTS idx_fat_parc_venc ON public.faturamento_parcelas (data_vencimento);
CREATE INDEX IF NOT EXISTS idx_fat_parc_lim ON public.faturamento_parcelas (data_limite_faturamento);

-- 4. Auditoria de faturamento
CREATE TABLE IF NOT EXISTS public.faturamento_auditoria (
  id bigserial PRIMARY KEY,
  orcamento_id text NOT NULL,
  acao text NOT NULL CHECK (acao IN ('faturar', 'atualizar', 'desfaturar')),
  detalhe jsonb NOT NULL DEFAULT '{}'::jsonb,
  por text NOT NULL,
  em timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.faturamento_auditoria ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.faturamento_auditoria FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS idx_fat_aud_orc ON public.faturamento_auditoria (orcamento_id, em DESC);

-- 5. Funções auxiliares de permissão e cálculo de receita
CREATE OR REPLACE FUNCTION public.fat_pode()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.faturamento_acesso fa
    JOIN public.usuarios_acesso ua
      ON lower(ua.email) = lower(fa.email)
    WHERE lower(fa.email) = lower(COALESCE(auth.jwt() ->> 'email', ''))
      AND fa.pode_ver IS TRUE
      AND ua.ativo IS NOT FALSE
  );
$$;

REVOKE ALL ON FUNCTION public.fat_pode() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_pode() TO authenticated;

-- Retorna apenas os IDs travados (sem dados confidenciais) para a tela de Orçamentos exibir o cadeado
CREATE OR REPLACE FUNCTION public.fat_ids_travados()
RETURNS text[]
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(array_agg(orcamento_id ORDER BY orcamento_id), '{}'::text[])
  FROM public.faturamento_orcamentos;
$$;

REVOKE ALL ON FUNCTION public.fat_ids_travados() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_ids_travados() TO authenticated;

CREATE OR REPLACE FUNCTION public.fat_comissao_item_total(o public.orcamentos)
RETURNS numeric
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT
    (COALESCE(o.caches, 0) * CASE WHEN COALESCE(o.custos_mensais, false) THEN GREATEST(COALESCE(o.meses, 1), 1) ELSE 1 END)
      * CASE WHEN (o.comissao_item ->> 'cache') ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' THEN (o.comissao_item ->> 'cache')::numeric ELSE 0 END
    + (COALESCE(o.midia, 0) * CASE WHEN COALESCE(o.custos_mensais, false) THEN GREATEST(COALESCE(o.meses, 1), 1) ELSE 1 END)
      * CASE WHEN (o.comissao_item ->> 'midia') ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' THEN (o.comissao_item ->> 'midia')::numeric ELSE 0 END
    + (COALESCE(o.producao, 0) * CASE WHEN COALESCE(o.custos_mensais, false) THEN GREATEST(COALESCE(o.meses, 1), 1) ELSE 1 END)
      * CASE WHEN (o.comissao_item ->> 'producao') ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' THEN (o.comissao_item ->> 'producao')::numeric ELSE 0 END;
$$;

REVOKE ALL ON FUNCTION public.fat_comissao_item_total(public.orcamentos) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_comissao_item_total(public.orcamentos) TO authenticated;

CREATE OR REPLACE FUNCTION public.fat_receita_bruta(o public.orcamentos)
RETURNS numeric
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT ROUND(COALESCE(o.fee_mensal, 0) * COALESCE(o.meses, 0) + public.fat_comissao_item_total(o), 2);
$$;

REVOKE ALL ON FUNCTION public.fat_receita_bruta(public.orcamentos) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_receita_bruta(public.orcamentos) TO authenticated;

-- 6. Trava no banco para orçamentos faturados (custos, receita, squad, exclusão)
CREATE OR REPLACE FUNCTION public.trg_orcamentos_bloquear_faturado()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.faturamento_orcamentos WHERE orcamento_id = OLD.id) THEN
    IF current_setting('app.faturamento_bypass', true) = 'on' AND public.fat_pode() THEN
      RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION 'Orçamento % está em faturamento e bloqueado para alterações (custos, receita ou exclusão). Desmarque "Orçamento faturado" na aba Faturamento para liberar.', OLD.id
      USING ERRCODE = '42501';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS trg_orcamentos_bloquear_faturado ON public.orcamentos;
CREATE TRIGGER trg_orcamentos_bloquear_faturado
  BEFORE UPDATE OR DELETE ON public.orcamentos
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_orcamentos_bloquear_faturado();

CREATE OR REPLACE FUNCTION public.trg_squad_bloquear_faturado()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_orc_id text := COALESCE(NEW.orcamento_id, OLD.orcamento_id);
BEGIN
  IF EXISTS (SELECT 1 FROM public.faturamento_orcamentos WHERE orcamento_id = v_orc_id) THEN
    IF current_setting('app.faturamento_bypass', true) = 'on' AND public.fat_pode() THEN
      RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION 'Orçamento % está em faturamento; o squad não pode ser alterado. Desmarque "Orçamento faturado" na aba Faturamento para liberar.', v_orc_id
      USING ERRCODE = '42501';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;

DROP TRIGGER IF EXISTS trg_squad_bloquear_faturado ON public.orcamento_squad;
CREATE TRIGGER trg_squad_bloquear_faturado
  BEFORE INSERT OR UPDATE OR DELETE ON public.orcamento_squad
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_squad_bloquear_faturado();

-- 7. RPCs confidenciais (todas validam fat_pode())
CREATE OR REPLACE FUNCTION public.fat_listar(p_pais text DEFAULT 'BR')
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_res jsonb;
BEGIN
  IF NOT public.fat_pode() THEN
    RAISE EXCEPTION 'Acesso negado ao módulo Faturamento.' USING ERRCODE = '42501';
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(t)::jsonb ORDER BY t.orcamento_id), '[]'::jsonb)
  INTO v_res
  FROM (
    SELECT
      f.orcamento_id,
      f.pais,
      f.receita_original,
      f.fee_mensal_original,
      f.receita_ajustada,
      f.faturado,
      f.criado_por,
      f.criado_em,
      f.atualizado_por,
      f.atualizado_em,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', p.id,
          'parcela_num', p.parcela_num,
          'valor', p.valor,
          'data_vencimento', p.data_vencimento,
          'data_limite_faturamento', p.data_limite_faturamento,
          'data_pagamento', p.data_pagamento,
          'numero_nf', p.numero_nf,
          'observacao', p.observacao
        ) ORDER BY p.parcela_num)
        FROM public.faturamento_parcelas p
        WHERE p.orcamento_id = f.orcamento_id
      ), '[]'::jsonb) AS parcelas
    FROM public.faturamento_orcamentos f
    WHERE f.pais = COALESCE(NULLIF(trim(p_pais), ''), 'BR')
  ) t;

  RETURN v_res;
END;
$$;

REVOKE ALL ON FUNCTION public.fat_listar(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_listar(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.fat_salvar_orcamento(
  p_orcamento_id text,
  p_receita_ajustada numeric,
  p_parcelas jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email text := lower(COALESCE(auth.jwt() ->> 'email', ''));
  v_orc public.orcamentos%ROWTYPE;
  v_fat public.faturamento_orcamentos%ROWTYPE;
  v_existe boolean := false;
  v_receita_ajust numeric(14,2);
  v_receita_orig numeric(14,2);
  v_k numeric;
  v_novo_fee numeric;
  v_soma numeric(14,2) := 0;
  v_elem jsonb;
  v_idx integer := 0;
  v_val numeric(14,2);
  v_venc date;
  v_lim date;
  v_pag date;
  v_nf text;
  v_obs text;
  v_parcelas_out jsonb;
BEGIN
  IF NOT public.fat_pode() THEN
    RAISE EXCEPTION 'Acesso negado ao módulo Faturamento.' USING ERRCODE = '42501';
  END IF;

  IF NULLIF(trim(COALESCE(p_orcamento_id, '')), '') IS NULL THEN
    RAISE EXCEPTION 'ID do orçamento é obrigatório.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_orc
  FROM public.orcamentos
  WHERE id = p_orcamento_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Orçamento % não encontrado.', p_orcamento_id USING ERRCODE = 'P0002';
  END IF;

  IF v_orc.status IS DISTINCT FROM 'Aprovada' THEN
    RAISE EXCEPTION 'Apenas orçamentos com status "Aprovada" podem ser faturados (atual: %).', COALESCE(v_orc.status, 'vazio') USING ERRCODE = '22023';
  END IF;

  IF p_receita_ajustada IS NULL OR ROUND(p_receita_ajustada, 2) <= 0 THEN
    RAISE EXCEPTION 'O valor da receita ajustada deve ser maior que zero.' USING ERRCODE = '22023';
  END IF;
  v_receita_ajust := ROUND(p_receita_ajustada, 2);

  IF p_parcelas IS NULL OR jsonb_typeof(p_parcelas) <> 'array' OR jsonb_array_length(p_parcelas) < 1 THEN
    RAISE EXCEPTION 'Informe pelo menos uma parcela de faturamento.' USING ERRCODE = '22023';
  END IF;

  -- Validação prévia das parcelas
  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_parcelas) LOOP
    v_idx := v_idx + 1;
    IF v_elem ->> 'valor' IS NULL OR trim(v_elem ->> 'valor') = '' THEN
      RAISE EXCEPTION 'Parcela %: informe o valor.', v_idx USING ERRCODE = '22023';
    END IF;
    v_val := ROUND((v_elem ->> 'valor')::numeric, 2);
    IF v_val <= 0 THEN
      RAISE EXCEPTION 'Parcela %: o valor deve ser maior que zero.', v_idx USING ERRCODE = '22023';
    END IF;

    IF NULLIF(trim(COALESCE(v_elem ->> 'data_vencimento', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Parcela %: data de vencimento é obrigatória.', v_idx USING ERRCODE = '22023';
    END IF;
    v_venc := (v_elem ->> 'data_vencimento')::date;
    IF v_venc < DATE '2020-01-01' OR v_venc > DATE '2100-12-31' THEN
      RAISE EXCEPTION 'Parcela %: data de vencimento fora do intervalo válido.', v_idx USING ERRCODE = '22023';
    END IF;

    IF NULLIF(trim(COALESCE(v_elem ->> 'data_limite_faturamento', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Parcela %: data limite para faturamento é obrigatória.', v_idx USING ERRCODE = '22023';
    END IF;
    v_lim := (v_elem ->> 'data_limite_faturamento')::date;
    IF v_lim < DATE '2020-01-01' OR v_lim > DATE '2100-12-31' THEN
      RAISE EXCEPTION 'Parcela %: data limite para faturamento fora do intervalo válido.', v_idx USING ERRCODE = '22023';
    END IF;

    IF NULLIF(trim(COALESCE(v_elem ->> 'data_pagamento', '')), '') IS NOT NULL THEN
      v_pag := (v_elem ->> 'data_pagamento')::date;
      IF v_pag < DATE '2020-01-01' OR v_pag > DATE '2100-12-31' THEN
        RAISE EXCEPTION 'Parcela %: data de pagamento fora do intervalo válido.', v_idx USING ERRCODE = '22023';
      END IF;
    END IF;

    v_soma := v_soma + v_val;
  END LOOP;

  IF v_soma <> v_receita_ajust THEN
    RAISE EXCEPTION 'A soma das parcelas (%) não bate com a receita ajustada (%).', v_soma, v_receita_ajust
      USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_fat
  FROM public.faturamento_orcamentos
  WHERE orcamento_id = p_orcamento_id
  FOR UPDATE;
  v_existe := FOUND;

  v_k := public.fat_comissao_item_total(v_orc);
  v_novo_fee := (v_receita_ajust - v_k) / GREATEST(COALESCE(v_orc.meses, 1), 1);

  PERFORM set_config('app.faturamento_bypass', 'on', true);

  IF NOT v_existe THEN
    v_receita_orig := public.fat_receita_bruta(v_orc);
    INSERT INTO public.faturamento_orcamentos (
      orcamento_id, pais, receita_original, fee_mensal_original,
      receita_ajustada, faturado, criado_por, atualizado_por
    ) VALUES (
      p_orcamento_id, COALESCE(v_orc.pais, 'BR'), v_receita_orig, COALESCE(v_orc.fee_mensal, 0),
      v_receita_ajust, true, v_email, v_email
    );
  ELSE
    v_receita_orig := v_fat.receita_original;
    UPDATE public.faturamento_orcamentos
    SET receita_ajustada = v_receita_ajust,
        atualizado_por = v_email,
        atualizado_em = now()
    WHERE orcamento_id = p_orcamento_id;
  END IF;

  -- Assume a receita ajustada no orçamento sem alterar meses nem data_inicio
  UPDATE public.orcamentos
  SET fee_mensal = v_novo_fee,
      updated_at = now()
  WHERE id = p_orcamento_id;

  -- Recria parcelas
  DELETE FROM public.faturamento_parcelas WHERE orcamento_id = p_orcamento_id;
  v_idx := 0;
  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_parcelas) LOOP
    v_idx := v_idx + 1;
    v_val := ROUND((v_elem ->> 'valor')::numeric, 2);
    v_venc := (v_elem ->> 'data_vencimento')::date;
    v_lim := (v_elem ->> 'data_limite_faturamento')::date;
    v_pag := CASE WHEN NULLIF(trim(COALESCE(v_elem ->> 'data_pagamento', '')), '') IS NOT NULL THEN (v_elem ->> 'data_pagamento')::date ELSE NULL END;
    v_nf := NULLIF(trim(COALESCE(v_elem ->> 'numero_nf', '')), '');
    v_obs := NULLIF(trim(COALESCE(v_elem ->> 'observacao', '')), '');

    INSERT INTO public.faturamento_parcelas (
      orcamento_id, parcela_num, valor, data_vencimento,
      data_limite_faturamento, data_pagamento, numero_nf, observacao
    ) VALUES (
      p_orcamento_id, v_idx, v_val, v_venc, v_lim, v_pag, v_nf, v_obs
    );
  END LOOP;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', p.id,
    'parcela_num', p.parcela_num,
    'valor', p.valor,
    'data_vencimento', p.data_vencimento,
    'data_limite_faturamento', p.data_limite_faturamento,
    'data_pagamento', p.data_pagamento,
    'numero_nf', p.numero_nf,
    'observacao', p.observacao
  ) ORDER BY p.parcela_num), '[]'::jsonb)
  INTO v_parcelas_out
  FROM public.faturamento_parcelas p
  WHERE p.orcamento_id = p_orcamento_id;

  INSERT INTO public.faturamento_auditoria (orcamento_id, acao, detalhe, por)
  VALUES (
    p_orcamento_id,
    CASE WHEN v_existe THEN 'atualizar' ELSE 'faturar' END,
    jsonb_build_object(
      'receita_original', v_receita_orig,
      'receita_ajustada', v_receita_ajust,
      'fee_mensal_novo', v_novo_fee,
      'qtd_parcelas', v_idx
    ),
    v_email
  );

  RETURN jsonb_build_object(
    'ok', true,
    'orcamento_id', p_orcamento_id,
    'receita_original', v_receita_orig,
    'receita_ajustada', v_receita_ajust,
    'fee_mensal', v_novo_fee,
    'parcelas', v_parcelas_out
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fat_salvar_orcamento(text, numeric, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_salvar_orcamento(text, numeric, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.fat_desfaturar_orcamento(p_orcamento_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_email text := lower(COALESCE(auth.jwt() ->> 'email', ''));
  v_fat public.faturamento_orcamentos%ROWTYPE;
  v_parcelas_snap jsonb;
BEGIN
  IF NOT public.fat_pode() THEN
    RAISE EXCEPTION 'Acesso negado ao módulo Faturamento.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_fat
  FROM public.faturamento_orcamentos
  WHERE orcamento_id = p_orcamento_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', true, 'ja_desfaturado', true, 'orcamento_id', p_orcamento_id);
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(p)::jsonb ORDER BY p.parcela_num), '[]'::jsonb)
  INTO v_parcelas_snap
  FROM public.faturamento_parcelas p
  WHERE p.orcamento_id = p_orcamento_id;

  -- Apaga faturamento e parcelas (cascade) — destrava o orçamento
  DELETE FROM public.faturamento_orcamentos WHERE orcamento_id = p_orcamento_id;

  -- Restaura o fee_mensal original para não perder o valor de antes do ajuste
  UPDATE public.orcamentos
  SET fee_mensal = v_fat.fee_mensal_original,
      updated_at = now()
  WHERE id = p_orcamento_id;

  INSERT INTO public.faturamento_auditoria (orcamento_id, acao, detalhe, por)
  VALUES (
    p_orcamento_id,
    'desfaturar',
    jsonb_build_object(
      'receita_original_restaurada', v_fat.receita_original,
      'fee_mensal_restaurado', v_fat.fee_mensal_original,
      'receita_ajustada_anterior', v_fat.receita_ajustada,
      'parcelas_apagadas', v_parcelas_snap
    ),
    v_email
  );

  RETURN jsonb_build_object(
    'ok', true,
    'orcamento_id', p_orcamento_id,
    'fee_mensal_restaurado', v_fat.fee_mensal_original,
    'receita_restaurada', v_fat.receita_original
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fat_desfaturar_orcamento(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_desfaturar_orcamento(text) TO authenticated;
