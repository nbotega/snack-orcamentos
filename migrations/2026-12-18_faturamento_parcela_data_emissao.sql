-- Data de emissão por parcela no Faturamento (pedido do Daniel, 18/12/2026). Campo opcional.
-- Reversível: migrations/rollback/2026-12-18_faturamento_parcela_data_emissao_down.sql
ALTER TABLE public.faturamento_parcelas ADD COLUMN IF NOT EXISTS data_emissao date
  CHECK (data_emissao IS NULL OR data_emissao BETWEEN DATE '2020-01-01' AND DATE '2100-12-31');

CREATE OR REPLACE FUNCTION public.fat_listar(p_pais text DEFAULT 'BR'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
          'data_emissao', p.data_emissao,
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
$function$
;

CREATE OR REPLACE FUNCTION public.fat_salvar_orcamento(p_orcamento_id text, p_receita_ajustada numeric, p_parcelas jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  v_emi date;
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

    IF NULLIF(trim(COALESCE(v_elem ->> 'data_emissao', '')), '') IS NOT NULL THEN
      v_emi := (v_elem ->> 'data_emissao')::date;
      IF v_emi < DATE '2020-01-01' OR v_emi > DATE '2100-12-31' THEN
        RAISE EXCEPTION 'Parcela %: data de emissão fora do intervalo válido.', v_idx USING ERRCODE = '22023';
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

  PERFORM set_config('app.faturamento_bypass', 'on', true);
  BEGIN
    UPDATE public.orcamentos
    SET fee_mensal = v_novo_fee,
        updated_at = now()
    WHERE id = p_orcamento_id;
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('app.faturamento_bypass', 'off', true);
    RAISE;
  END;
  PERFORM set_config('app.faturamento_bypass', 'off', true);

  DELETE FROM public.faturamento_parcelas WHERE orcamento_id = p_orcamento_id;
  v_idx := 0;
  FOR v_elem IN SELECT * FROM jsonb_array_elements(p_parcelas) LOOP
    v_idx := v_idx + 1;
    v_val := ROUND((v_elem ->> 'valor')::numeric, 2);
    v_venc := (v_elem ->> 'data_vencimento')::date;
    v_lim := (v_elem ->> 'data_limite_faturamento')::date;
    v_pag := CASE WHEN NULLIF(trim(COALESCE(v_elem ->> 'data_pagamento', '')), '') IS NOT NULL THEN (v_elem ->> 'data_pagamento')::date ELSE NULL END;
    v_emi := CASE WHEN NULLIF(trim(COALESCE(v_elem ->> 'data_emissao', '')), '') IS NOT NULL THEN (v_elem ->> 'data_emissao')::date ELSE NULL END;
    v_nf := NULLIF(trim(COALESCE(v_elem ->> 'numero_nf', '')), '');
    v_obs := NULLIF(trim(COALESCE(v_elem ->> 'observacao', '')), '');

    INSERT INTO public.faturamento_parcelas (
      orcamento_id, parcela_num, valor, data_vencimento,
      data_limite_faturamento, data_pagamento, data_emissao, numero_nf, observacao
    ) VALUES (
      p_orcamento_id, v_idx, v_val, v_venc, v_lim, v_pag, v_emi, v_nf, v_obs
    );
  END LOOP;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id', p.id,
    'parcela_num', p.parcela_num,
    'valor', p.valor,
    'data_vencimento', p.data_vencimento,
    'data_limite_faturamento', p.data_limite_faturamento,
    'data_pagamento', p.data_pagamento,
    'data_emissao', p.data_emissao,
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
$function$
;
