-- 2026-12-22 Prazo de pagamento do cliente (texto livre, referência), pedido Nick Financeiro.
-- Coluna nullable; linhas existentes não são alteradas. RLS existente (cc_all) cobre a coluna.
ALTER TABLE public.clientes_cadastro ADD COLUMN IF NOT EXISTS prazo_pagamento text;
NOTIFY pgrst, 'reload schema';
