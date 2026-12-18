-- Faturamento como permissão no cadastro de usuários (pedido do Daniel, 18/12/2026)
-- Só quem já tem Faturamento pode conceder ou tirar; admin e "Todas as abas" não concedem.
-- Reversível: migrations/rollback/2026-12-18_faturamento_permissao_usuarios_down.sql

ALTER TABLE public.faturamento_acesso ADD COLUMN IF NOT EXISTS concedido_por text;
ALTER TABLE public.faturamento_acesso ADD COLUMN IF NOT EXISTS concedido_em timestamptz;
ALTER TABLE public.faturamento_acesso ADD COLUMN IF NOT EXISTS revogado_por text;
ALTER TABLE public.faturamento_acesso ADD COLUMN IF NOT EXISTS revogado_em timestamptz;

ALTER TABLE public.faturamento_auditoria DROP CONSTRAINT IF EXISTS faturamento_auditoria_acao_check;
ALTER TABLE public.faturamento_auditoria ADD CONSTRAINT faturamento_auditoria_acao_check
  CHECK (acao IN ('faturar','atualizar','desfaturar','conceder_acesso','revogar_acesso'));

-- Lista de quem tem Faturamento (só para quem tem Faturamento)
CREATE OR REPLACE FUNCTION public.fat_acesso_listar()
RETURNS TABLE (email text, pode_ver boolean, concedido_por text, concedido_em timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF NOT public.fat_pode() THEN
    RAISE EXCEPTION 'Acesso negado: só quem tem a permissão de Faturamento pode ver quem tem acesso.' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT fa.email, fa.pode_ver, fa.concedido_por, fa.concedido_em FROM public.faturamento_acesso fa;
END;
$$;
REVOKE ALL ON FUNCTION public.fat_acesso_listar() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_acesso_listar() TO authenticated;

-- Concede ou tira Faturamento
CREATE OR REPLACE FUNCTION public.fat_acesso_definir(p_email text, p_pode boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_quem text := lower(COALESCE(auth.jwt() ->> 'email', ''));
  v_alvo text := lower(trim(COALESCE(p_email, '')));
  v_nome text;
  v_tinha boolean := false;
  v_ativos integer;
BEGIN
  IF NOT public.fat_pode() THEN
    RAISE EXCEPTION 'Acesso negado: só quem já tem a permissão de Faturamento pode conceder ou tirar essa permissão.' USING ERRCODE = '42501';
  END IF;
  IF v_alvo = '' OR p_pode IS NULL THEN
    RAISE EXCEPTION 'Informe o usuário e se a permissão deve ser concedida ou tirada.' USING ERRCODE = '22023';
  END IF;

  -- serializa mudanças de acesso (evita corrida ao remover o último)
  PERFORM pg_advisory_xact_lock(hashtext('faturamento_acesso'));

  SELECT u.nome INTO v_nome FROM public.usuarios_acesso u WHERE lower(u.email) = v_alvo LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Usuário % não está no cadastro de usuários.', v_alvo USING ERRCODE = 'P0002';
  END IF;

  SELECT COALESCE(fa.pode_ver, false) INTO v_tinha FROM public.faturamento_acesso fa WHERE fa.email = v_alvo;
  v_tinha := COALESCE(v_tinha, false);

  IF p_pode THEN
    IF v_tinha THEN
      RETURN jsonb_build_object('ok', true, 'email', v_alvo, 'pode_ver', true, 'sem_mudanca', true);
    END IF;
    INSERT INTO public.faturamento_acesso (email, nome, pode_ver, concedido_por, concedido_em)
    VALUES (v_alvo, COALESCE(NULLIF(v_nome, ''), v_alvo), true, v_quem, now())
    ON CONFLICT (email) DO UPDATE
      SET pode_ver = true, concedido_por = EXCLUDED.concedido_por, concedido_em = EXCLUDED.concedido_em;
    INSERT INTO public.faturamento_auditoria (orcamento_id, acao, detalhe, por)
    VALUES ('-', 'conceder_acesso', jsonb_build_object('alvo', v_alvo), v_quem);
    RETURN jsonb_build_object('ok', true, 'email', v_alvo, 'pode_ver', true);
  END IF;

  IF NOT v_tinha THEN
    RETURN jsonb_build_object('ok', true, 'email', v_alvo, 'pode_ver', false, 'sem_mudanca', true);
  END IF;

  SELECT count(*) INTO v_ativos
  FROM public.faturamento_acesso fa
  JOIN public.usuarios_acesso ua ON lower(ua.email) = fa.email
  WHERE fa.pode_ver IS TRUE AND ua.ativo IS NOT FALSE;

  IF v_ativos <= 1 THEN
    RAISE EXCEPTION 'Não dá para tirar a permissão do último usuário com acesso ao Faturamento.' USING ERRCODE = '22023';
  END IF;

  UPDATE public.faturamento_acesso
  SET pode_ver = false, revogado_por = v_quem, revogado_em = now()
  WHERE email = v_alvo;
  INSERT INTO public.faturamento_auditoria (orcamento_id, acao, detalhe, por)
  VALUES ('-', 'revogar_acesso', jsonb_build_object('alvo', v_alvo), v_quem);
  RETURN jsonb_build_object('ok', true, 'email', v_alvo, 'pode_ver', false);
END;
$$;
REVOKE ALL ON FUNCTION public.fat_acesso_definir(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fat_acesso_definir(text, boolean) TO authenticated;
