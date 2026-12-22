-- 2026-12-22 Protótipo Recebimento de NFs (pedido Nick Financeiro)
-- Tabela isolada de protótipo (nunca grava de volta na planilha nem em snorder_nfs).
-- Visível apenas para administradores e usuários com a aba 'recebimento-nfs'.

CREATE OR REPLACE FUNCTION public.usuario_pode_recebimento_nfs()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE((
    SELECT ativo IS NOT FALSE AND (admin OR 'recebimento-nfs' = ANY(abas))
    FROM public.usuarios_acesso
    WHERE lower(email) = lower(auth.jwt()->>'email')
    LIMIT 1
  ), false);
$function$;

CREATE TABLE IF NOT EXISTS public.nf_recebimento_proto (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  origem_chave            text UNIQUE NOT NULL,
  origem_id               text,
  planilha_linha          integer,
  nome_remetente          text,
  talento                 text,
  data_vencimento         date,
  data_vencimento_raw     text,
  valor                   numeric(14,2),
  valor_raw               text,
  job                     text,
  numero_nf               text,
  data_emissao            date,
  data_emissao_raw        text,
  data_ultimo_dia_servico date,
  cnpj                    text,
  razao_social            text,
  arquivo_url             text,
  uf_emissao              text,
  email_remetente         text,
  recebida_em             timestamptz,
  recebida_em_raw         text,
  responsavel_interno     text,
  retorno_resp_interno    text,
  aceito_planilha         text,
  motivo_planilha         text,
  data_acao_planilha      text,
  enviar_email_planilha   text,
  enviado_em_planilha     text,
  taskrow                 text,
  snorder_numero          text,
  orcamento_snorder       text,
  cliente_projeto_snorder text,
  categoria_snorder       text,
  alerta_snorder          text,
  pago_em                 date,
  sync_snorder            text,
  status_proto            text NOT NULL DEFAULT 'pendente' CHECK (status_proto IN ('pendente','aceita','recusada')),
  decisao_nota            text,
  decisao_por_email       text,
  decisao_por_nome        text,
  decisao_em              timestamptz,
  decisao_origem          text NOT NULL DEFAULT 'planilha' CHECK (decisao_origem IN ('planilha','prototipo')),
  importado_em            timestamptz NOT NULL DEFAULT now(),
  atualizado_em           timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_nf_rec_proto_status ON public.nf_recebimento_proto (status_proto, recebida_em DESC NULLS LAST);
CREATE INDEX IF NOT EXISTS idx_nf_rec_proto_venc ON public.nf_recebimento_proto (data_vencimento DESC NULLS LAST);
CREATE INDEX IF NOT EXISTS idx_nf_rec_proto_cnpj ON public.nf_recebimento_proto (cnpj);

ALTER TABLE public.nf_recebimento_proto ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS nf_rec_proto_select ON public.nf_recebimento_proto;
CREATE POLICY nf_rec_proto_select ON public.nf_recebimento_proto
  FOR SELECT TO authenticated
  USING (public.usuario_pode_recebimento_nfs());

CREATE OR REPLACE FUNCTION public.nf_recebimento_proto_decidir(
  p_id uuid,
  p_status text,
  p_nota text DEFAULT NULL
)
 RETURNS public.nf_recebimento_proto
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_email text := lower(COALESCE(auth.jwt()->>'email', ''));
  v_nome  text;
  r       public.nf_recebimento_proto;
BEGIN
  IF NOT public.usuario_pode_recebimento_nfs() THEN
    RAISE EXCEPTION 'not_authorized' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('pendente','aceita','recusada') THEN
    RAISE EXCEPTION 'status_invalido' USING ERRCODE = '22023';
  END IF;
  SELECT nome INTO v_nome FROM public.usuarios_acesso WHERE lower(email) = v_email LIMIT 1;
  UPDATE public.nf_recebimento_proto
     SET status_proto      = p_status,
         decisao_nota      = NULLIF(btrim(COALESCE(p_nota, '')), ''),
         decisao_por_email = CASE WHEN p_status = 'pendente' THEN NULL ELSE v_email END,
         decisao_por_nome  = CASE WHEN p_status = 'pendente' THEN NULL ELSE COALESCE(v_nome, v_email) END,
         decisao_em        = CASE WHEN p_status = 'pendente' THEN NULL ELSE now() END,
         decisao_origem    = CASE WHEN p_status = 'pendente' THEN 'prototipo' ELSE 'prototipo' END,
         atualizado_em     = now()
   WHERE id = p_id
   RETURNING * INTO r;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'registro_nao_encontrado' USING ERRCODE = 'P0002';
  END IF;
  RETURN r;
END;
$function$;

REVOKE ALL ON FUNCTION public.usuario_pode_recebimento_nfs() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.usuario_pode_recebimento_nfs() TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.nf_recebimento_proto_decidir(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.nf_recebimento_proto_decidir(uuid, text, text) TO authenticated, service_role;

-- Libera a aba 'recebimento-nfs' apenas para o Nick (Financeiro). Não altera Faturamento nem outros usuários.
UPDATE public.usuarios_acesso
   SET abas = array_append(abas, 'recebimento-nfs'), updated_at = now()
 WHERE nome = 'Nick' AND 'Financeiro' = ANY(areas) AND NOT ('recebimento-nfs' = ANY(abas));

NOTIFY pgrst, 'reload schema';
