-- 2026-12-22 Nova Snorder liberada para o Nick (Financeiro), pedido dele.
-- usuario_pode_snorder() exige admin ou 'snorder' em abas; o '*' não conta no banco.
-- Só adiciona 'snorder' ao usuário Nick (Financeiro). Não mexe em Faturamento nem em outros usuários.
UPDATE public.usuarios_acesso SET abas = array_append(abas, 'snorder'), updated_at = now()
 WHERE nome = 'Nick' AND 'Financeiro' = ANY(areas) AND NOT ('snorder' = ANY(abas));
