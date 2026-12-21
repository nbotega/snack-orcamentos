-- Rollback de 2026-12-21_parcela_editavel.sql
-- Linhas com total > 21 ou alteradas depois: restaurar parcela_num/parcela_total do backup
-- /workspace/backups/2026-12-21_pagamentos_parcela_pre.json (id, parcela_num, parcela_total) antes de recriar a constraint.
UPDATE public.pagamentos SET parcela_num = NULL, parcela_total = NULL WHERE parcela_total > 21;
ALTER TABLE public.pagamentos DROP CONSTRAINT IF EXISTS pagamentos_parcela_chk;
ALTER TABLE public.pagamentos ADD CONSTRAINT pagamentos_parcela_chk CHECK (
  (parcela_num IS NULL AND parcela_total IS NULL)
  OR (parcela_total BETWEEN 1 AND 21 AND parcela_num BETWEEN 1 AND parcela_total)
);
COMMENT ON COLUMN public.pagamentos.parcela_total IS 'Nota rápida parcelada: total de parcelas (1 a 21).';
