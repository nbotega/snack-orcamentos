-- Rollback da migration 2026-12-18_faturamento.sql
-- Restaura fee_mensal original de qualquer orçamento faturado antes de remover as tabelas.

DO $$
BEGIN
  IF to_regclass('public.faturamento_orcamentos') IS NOT NULL THEN
    PERFORM set_config('app.faturamento_bypass', 'on', true);
    -- Remove triggers primeiro para restaurar sem bloqueio
    DROP TRIGGER IF EXISTS trg_orcamentos_bloquear_faturado ON public.orcamentos;
    DROP TRIGGER IF EXISTS trg_squad_bloquear_faturado ON public.orcamento_squad;
    UPDATE public.orcamentos o
    SET fee_mensal = f.fee_mensal_original,
        updated_at = now()
    FROM public.faturamento_orcamentos f
    WHERE f.orcamento_id = o.id;
  END IF;
END $$;

DROP TRIGGER IF EXISTS trg_orcamentos_bloquear_faturado ON public.orcamentos;
DROP TRIGGER IF EXISTS trg_squad_bloquear_faturado ON public.orcamento_squad;

DROP FUNCTION IF EXISTS public.fat_desfaturar_orcamento(text);
DROP FUNCTION IF EXISTS public.fat_salvar_orcamento(text, numeric, jsonb);
DROP FUNCTION IF EXISTS public.fat_listar(text);
DROP FUNCTION IF EXISTS public.trg_squad_bloquear_faturado();
DROP FUNCTION IF EXISTS public.trg_orcamentos_bloquear_faturado();
DROP FUNCTION IF EXISTS public.fat_receita_bruta(public.orcamentos);
DROP FUNCTION IF EXISTS public.fat_comissao_item_total(public.orcamentos);
DROP FUNCTION IF EXISTS public.fat_ids_travados();
DROP FUNCTION IF EXISTS public.fat_pode();

DROP TABLE IF EXISTS public.faturamento_auditoria;
DROP TABLE IF EXISTS public.faturamento_parcelas;
DROP TABLE IF EXISTS public.faturamento_orcamentos;
DROP TABLE IF EXISTS public.faturamento_acesso;
