// Formalização · transporte SMTP (nodemailer). Fica separado do index.ts para os testes apontarem para um SMTP falso local.
//
// Por que não o denomailer (que o sc-mail usa): na v1.6.0 o assunto com acento vai por quotedPrintableEncode(), que é função
// de CORPO e quebra a linha a cada 74 caracteres com "=\r\n" (e no meio de um byte "=c3=a7"). Num cabeçalho isso gera uma linha
// de continuação SEM espaço no começo: o cliente de e-mail entende que os cabeçalhos acabaram ali e joga From/To/Date, o MIME
// inteiro e o PDF em base64 no corpo da mensagem (bug do SD-32, e-mail de 02/12 12:23). Assunto curto (como os do sc-mail) escapa.
// O nome do anexo também saía cru, com acento e espaço sem aspas. Nodemailer faz o MIME certo (RFC 2047/2231, dobra de cabeçalho).
import nodemailer from "npm:nodemailer@6.9.16";
import type { Mensagem } from "./handler.ts";

export interface SmtpConfig {
  host: string; port: number; user: string; pass: string;
  secure?: boolean;     // padrão: true na porta 465
  ignoreTLS?: boolean;  // só para testes com SMTP falso local
}

export function criarEnviador(cfg: SmtpConfig) {
  return async (m: Mensagem): Promise<void> => {
    const transporte = nodemailer.createTransport({
      host: cfg.host, port: cfg.port, secure: cfg.secure ?? cfg.port === 465, ignoreTLS: cfg.ignoreTLS ?? false,
      auth: cfg.user ? { user: cfg.user, pass: cfg.pass } : undefined,
      connectionTimeout: 15_000, greetingTimeout: 15_000, socketTimeout: 60_000,
    });
    try {
      const info = await transporte.sendMail({
        from: { name: "Snack Orcamentos", address: cfg.user },
        to: m.para,
        replyTo: m.replyTo,
        subject: m.assunto,
        text: m.texto,
        html: m.html,
        attachments: [{ filename: m.anexo.nome, content: m.anexo.base64, encoding: "base64", contentType: "application/pdf" }],
      });
      const aceitos = (info.accepted ?? []).length;
      if (!aceitos) throw new Error("o servidor de e-mail não aceitou nenhum destinatário");
    } finally {
      try { transporte.close(); } catch (_) { /* ignore */ }
    }
  };
}
