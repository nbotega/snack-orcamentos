-- Validador (Validar NF Rápida): coluna "Registrado por" = quem subiu/criou a despesa.
-- O dado JÁ existe: pagamentos.created_by (uuid do usuário do Auth, gravado pelo app ao criar a nota rápida).
-- Esta migração NÃO cria coluna nem altera dados: só cria uma função de LEITURA que traduz created_by -> nome do
-- cadastro de Usuários (usuarios_acesso.nome) e e-mail (auth.users.email), com a mesma regra de nome do relatório
-- de Nota rápida (nf_rapida_relatorio). Idempotente.

CREATE OR REPLACE FUNCTION public.usuario_pode_validar_nf()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  -- Mesma regra do app (usuarioPodeValidar): e-mails validadores fixos OU flag "Valida NF" em usuarios_acesso.
  SELECT lower(coalesce(auth.jwt()->>'email', '')) IN ('financeiro@redesnack.com.br', 'daniel@redesnack.com.br', 'administracao@redesnack.com.br')
      OR COALESCE((
           SELECT validador AND ativo IS NOT FALSE
           FROM public.usuarios_acesso
           WHERE lower(email) = lower(auth.jwt()->>'email')
           LIMIT 1
         ), false);
$$;

CREATE OR REPLACE FUNCTION public.nf_rapida_registrado_por()
RETURNS TABLE (id uuid, nome text, email text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.usuario_pode_validar_nf() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT
    p.id,
    COALESCE(
      nullif(trim(ua.nome), ''),
      nullif(trim(u.raw_user_meta_data->>'nome'), ''),
      nullif(trim(u.raw_user_meta_data->>'name'), '')
    ),
    lower(u.email)
  FROM public.pagamentos p
  LEFT JOIN auth.users u ON u.id = p.created_by
  LEFT JOIN public.usuarios_acesso ua ON lower(ua.email) = lower(u.email)
  WHERE p.origem = 'nota_rapida';
END;
$$;

REVOKE ALL ON FUNCTION public.usuario_pode_validar_nf() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nf_rapida_registrado_por() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.usuario_pode_validar_nf() TO authenticated;
GRANT EXECUTE ON FUNCTION public.nf_rapida_registrado_por() TO authenticated;
