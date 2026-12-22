-- DOWN de 2026-12-22_snorder_datas.sql
DROP FUNCTION IF EXISTS public.snorder_definir_datas(uuid, date, date);
ALTER TABLE public.snorders DROP COLUMN IF EXISTS data_vencimento;
ALTER TABLE public.snorders DROP COLUMN IF EXISTS data_emissao;
NOTIFY pgrst, 'reload schema';
