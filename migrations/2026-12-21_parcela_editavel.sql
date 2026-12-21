-- Parcela editável inline no Validar NF Rápida (pedido do Nick, 21/12/2026). Projeto jibstoejwfvpzlhymoxe.
-- 1) Limite do total de parcelas sobe de 21 para 99 (a edição inline aceita X/Y com 1 <= X <= Y <= 99).
-- 2) Backfill: só linhas com parcela vazia e OBS no padrão explícito "parcela X de Y" / "parcela X/Y". Não sobrescreve nada.
ALTER TABLE public.pagamentos DROP CONSTRAINT IF EXISTS pagamentos_parcela_chk;
ALTER TABLE public.pagamentos ADD CONSTRAINT pagamentos_parcela_chk CHECK (
  (parcela_num IS NULL AND parcela_total IS NULL)
  OR (parcela_total BETWEEN 1 AND 99 AND parcela_num BETWEEN 1 AND parcela_total)
);
COMMENT ON COLUMN public.pagamentos.parcela_total IS 'Total de parcelas (1 a 99). Editável inline no Validar NF Rápida.';
WITH m AS (
  SELECT id, (regexp_match(obs, 'parc(?:ela)?\.?\s*(\d{1,2})\s*(?:de|/)\s*(\d{1,2})', 'i')) r
  FROM public.pagamentos WHERE parcela_total IS NULL AND parcela_num IS NULL AND obs IS NOT NULL
)
UPDATE public.pagamentos p SET parcela_num = m.r[1]::int, parcela_total = m.r[2]::int, updated_at = now()
FROM m WHERE p.id = m.id AND m.r IS NOT NULL AND m.r[1]::int >= 1 AND m.r[2]::int >= m.r[1]::int AND m.r[2]::int <= 99;
