-- Custos por Job — libera a aba nova 'custos-job' só para o usuário do financeiro (Nick). Idempotente.
-- Só mexe em public.usuarios_acesso.abas (acrescenta 'custos-job' a UMA linha). Não altera RLS, tabelas nem outros usuários.
--
-- Como o usuário é identificado (sem e-mail no arquivo): ativo, com a área 'Financeiro' e cujo nome ou parte local do
-- e-mail começa com "nick". Só atualiza se houver EXATAMENTE 1 linha assim; se houver 0 ou mais de 1, não faz nada
-- e avisa (RAISE NOTICE) — nesse caso conceder em Configuração → Usuários (aba "Custos por Job").
-- Rodar de novo não duplica: a linha que já tem 'custos-job' é ignorada.
-- A tela exige a marcação explícita: administrador e "Todas as abas" NÃO liberam a aba (ver podeAba em index.html).

DO $$
DECLARE
  v_alvos int;
BEGIN
  SELECT count(*) INTO v_alvos
    FROM public.usuarios_acesso
   WHERE ativo IS NOT FALSE
     AND 'Financeiro' = ANY (COALESCE(areas, '{}'))
     AND (nome ILIKE 'nick%' OR split_part(email, '@', 1) ILIKE 'nick%');

  IF v_alvos <> 1 THEN
    RAISE NOTICE 'custos-job: % usuários batem com o critério (esperado 1) — nada foi alterado; conceda pela tela de Usuários.', v_alvos;
    RETURN;
  END IF;

  UPDATE public.usuarios_acesso
     SET abas = COALESCE(abas, '{}') || ARRAY['custos-job']::text[],
         updated_at = now()
   WHERE ativo IS NOT FALSE
     AND 'Financeiro' = ANY (COALESCE(areas, '{}'))
     AND (nome ILIKE 'nick%' OR split_part(email, '@', 1) ILIKE 'nick%')
     AND NOT ('custos-job' = ANY (COALESCE(abas, '{}')));
END
$$;
