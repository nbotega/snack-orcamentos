-- DOWN de 2026-12-22_snorder_nick.sql
UPDATE public.usuarios_acesso SET abas = array_remove(abas, 'snorder'), updated_at = now()
 WHERE nome = 'Nick' AND 'Financeiro' = ANY(areas);
