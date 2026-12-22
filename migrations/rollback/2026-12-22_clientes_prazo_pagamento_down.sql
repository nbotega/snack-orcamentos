-- DOWN de 2026-12-22_clientes_prazo_pagamento.sql
ALTER TABLE public.clientes_cadastro DROP COLUMN IF EXISTS prazo_pagamento;
NOTIFY pgrst, 'reload schema';
