#!/usr/bin/env python3
"""Monta o relatorio HTML a partir do payload do monitoramento.sh e envia por SMTP.

Uso:
  ./enviar_email.py [payload.json]          envia o e-mail (padrao: /tmp/payload.json)
  ./enviar_email.py [payload.json] --html   so imprime o HTML, sem enviar

Le as variaveis SMTP_* e EMAIL_* do .env no diretorio do script.
"""
import argparse
import json
import shlex
import smtplib
import ssl
import sys
from datetime import datetime
from email.message import EmailMessage
from email.utils import formatdate, make_msgid
from pathlib import Path

VERDE, AMARELO, VERMELHO = "#27ae60", "#ff9800", "#e74c3c"
OBRIGATORIAS = ("SMTP_HOST", "SMTP_PORT", "SMTP_USER", "SMTP_PASS", "EMAIL_FROM", "EMAIL_TO")

H3 = ("color: #2980b9; margin-bottom: 12px; font-size: 16px; "
      "border-bottom: 1px solid #eeeeee; padding-bottom: 6px;")
LINHA = ("display: flex; justify-content: space-between; padding: 8px 0; "
         "border-bottom: 1px solid #f0f0f0; font-size: 14px;")
TH = "padding: 10px; text-align: left; border-bottom: 2px solid #dee2e6;"
TD = "padding: 10px 0; border-bottom: 1px solid #f0f0f0;"


def esc(valor):
    if not valor:
        return ""
    return (str(valor).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
            .replace('"', "&quot;").replace("'", "&#39;"))


def numero(valor):
    try:
        return float(valor)
    except (TypeError, ValueError):
        return 0.0


def cor_status(status):
    return {"WARNING": AMARELO, "CRITICAL": VERMELHO}.get(status, VERDE)


def cor_limite(valor, alerta, critico):
    valor = numero(valor)
    return VERMELHO if valor >= critico else AMARELO if valor >= alerta else VERDE


def estilo_card(cor):
    return (f"background-color: #f8f9fa; padding: 15px; border-radius: 6px; "
            f"border-left: 4px solid {cor}; margin-bottom: 24px;")


def card(rotulo, cor, icone, rotulo_icone, titulo, linhas):
    """linhas: pares (nome, valor ja escapado)."""
    corpo = "".join(
        f'<div style="{LINHA}"><strong>{nome}:</strong> <span>{valor}</span></div>\n'
        for nome, valor in linhas)
    return (f'<div aria-label="{rotulo}" style="{estilo_card(cor)}">\n'
            f'<h3 style="{H3}"><span role="img" aria-label="{rotulo_icone}">{icone}</span> {titulo}</h3>\n'
            f"{corpo}</div>\n")


def linha_container(c):
    cor, icone, rotulo = "#4caf50", "✓", "Status OK"
    if c.get("update_available"):
        cor, icone, rotulo = "#ff9800", "⬆", "Atualização pendente"
    elif c.get("updated_now"):
        cor, icone, rotulo = "#2196f3", "🔄", "Atualizado agora"

    nome = esc(c.get("name"))
    try:
        data = datetime.fromtimestamp(c["image_created_sec"]).strftime("%d/%m/%Y, %H:%M:%S")
    except (KeyError, TypeError, ValueError, OverflowError, OSError):
        data = "N/A"
    return (
        "<tr>\n"
        f'<td style="{TD}"><span aria-label="{rotulo} para o container {nome}" title="{rotulo}" '
        f'style="white-space: nowrap; background-color: {cor}; color: white; padding: 3px 10px; '
        f'border-radius: 12px; font-size: 12px; font-weight: bold; display: inline-block;">'
        f"{icone} {nome}</span></td>\n"
        f'<td style="{TD} font-size: 12px; color: #555555; word-break: break-all;">'
        f'{esc(c.get("image") or "N/A")}</td>\n'
        f'<td style="{TD} font-size: 12px;">{data}</td>\n'
        "</tr>\n")


def tabela_containers(containers):
    if not containers:
        return ('<p style="text-align: center; color: #999; font-style: italic; margin-top: 16px;">'
                "Nenhum container Docker em execução</p>\n")
    ordenados = sorted(containers, key=lambda c: c.get("image_created_sec") or 0, reverse=True)
    cabecalho = "".join(f'<th scope="col" style="{TH}">{t}</th>\n'
                        for t in ("Container", "Versão", "Atualização"))
    return ('<table aria-label="Lista de containers em execução" '
            'style="width: 100%; border-collapse: collapse; font-size: 14px;">\n'
            f'<thead>\n<tr style="background-color: #f8f9fa;">\n{cabecalho}</tr>\n</thead>\n'
            f'<tbody>\n{"".join(map(linha_container, ordenados))}</tbody>\n</table>\n')


def card_disco(d, rotulo, icone, rotulo_icone, titulo):
    return card(rotulo, cor_status(d.get("status")), icone, rotulo_icone, titulo, [
        ("Status", esc(d.get("status"))),
        ("Detalhe", esc(d.get("mensagem"))),
        ("Uso do HD", f'{esc(d.get("uso_pct"))}% ({esc(d.get("uso_abs"))})'),
    ])


def card_ssd(ssd):
    if not ssd:
        return ""
    return card("Saúde do SSD", cor_status(ssd.get("status")), "🩺", "Saúde", "SAÚDE DO SSD", [
        ("Status", esc(ssd.get("status"))),
        ("Detalhe", esc(ssd.get("mensagem"))),
        ("Temperatura", f'{esc(ssd.get("temperatura_c"))} °C'),
        ("Horas de uso", esc(ssd.get("horas_uso"))),
        ("Setores realocados", esc(ssd.get("setores_realocados"))),
        ("Erros", esc(ssd.get("erros"))),
    ])


def tempo_formatado(segundos):
    minutos, resto = divmod(int(numero(segundos)), 60)
    return f"{minutos}m {resto}s" if minutos else f"{resto}s"


def montar_assunto(dados):
    status = dados.get("status_global")
    icone = {"OK": "🟢", "WARNING": "🟡"}.get(status, "🔴")
    return f"{icone} Relatório do Servidor: {status}"


def montar_html(dados):
    mem = dados.get("memoria") or {}
    cpu = dados.get("cpu") or {}
    sistema = dados.get("sistema") or {}
    cards = "".join([
        card_disco(dados.get("sd_card") or {}, "Informações do SDCARD", "💾", "Cartão SD", "SDCARD"),
        card_ssd(dados.get("ssd")),
        card_disco(dados.get("disco") or {}, "Informações do HD Externo", "💽", "Disco Rígido", "HD EXTERNO"),
        card("Informações de Memória RAM", cor_limite(mem.get("uso_pct"), 85, 95),
             "🧠", "Cérebro", "MEMÓRIA", [
                 ("Uso de RAM", f'{esc(mem.get("uso_pct"))}%'),
                 ("Consumo Absoluto", f'{esc(mem.get("uso_abs"))} GB')]),
        card("Informações da CPU", cor_limite(cpu.get("temperatura_c"), 70, 80),
             "⚙️", "Engrenagem", "CPU", [
                 ("Temperatura", f'{esc(cpu.get("temperatura_c"))} °C'),
                 ("Carga (1m)", esc(cpu.get("load_1m")))]),
    ])
    return f"""<div style="font-family: Arial, sans-serif; max-width: 800px; margin: 0 auto; border: 1px solid #e0e0e0; border-radius: 8px; overflow: hidden; color: #333333;">
<div style="background-color: #2c3e50; color: #ffffff; padding: 20px; text-align: center;">
<h2 style="margin: 0; font-size: 20px;">Relatório de Saúde da Infraestrutura</h2>
</div>
<div style="padding: 24px;">
<h3 style="{H3}"><span role="img" aria-label="Baleia Docker">🐳</span> CONTAINERS EM EXECUÇÃO</h3>
{tabela_containers(dados.get("containers"))}
<div style="{estilo_card(cor_status(dados.get("status_global")))}">
<p style="margin: 0 0 8px 0;"><strong>Status Geral:</strong> {esc(dados.get("status_global"))}</p>
<p style="margin:0 0 8px 0"><strong>Uptime:</strong> {esc(sistema.get("uptime"))}</p>
<p style="margin: 0;"><strong>Tempo de Execução:</strong> {tempo_formatado(dados.get("tempo_execucao"))}</p>
</div>
{cards}</div>
<div style="background-color: #f4f4f4; padding: 12px; text-align: center; font-size: 11px; color: #888888;">
Relatório gerado automaticamente pelo sistema de monitoramento.
</div>
</div>
"""


def ler_env(caminho):
    """Le o .env com as mesmas regras de aspas do shell (sem expandir variaveis)."""
    config = {}
    for linha in caminho.read_text(encoding="utf-8").splitlines():
        chave, igual, valor = linha.strip().partition("=")
        if igual and chave in OBRIGATORIAS:
            config[chave] = "".join(shlex.split(valor, comments=True))
    faltando = [c for c in OBRIGATORIAS if not config.get(c)]
    if faltando:
        raise ValueError(f"preencha no .env: {', '.join(faltando)}")
    return config


def enviar(dados, cfg):
    msg = EmailMessage()
    msg["Subject"] = montar_assunto(dados)
    msg["From"] = cfg["EMAIL_FROM"]
    msg["To"] = cfg["EMAIL_TO"]
    msg["Date"] = formatdate(localtime=True)
    msg["Message-ID"] = make_msgid(domain=cfg["EMAIL_FROM"].rstrip(">").rpartition("@")[2])
    msg.set_content(f"Status geral: {dados.get('status_global')}\nVeja o relatório completo na versão HTML.\n")
    msg.add_alternative(montar_html(dados), subtype="html")

    porta = int(cfg["SMTP_PORT"])
    contexto = ssl.create_default_context()
    if porta == 465:
        servidor = smtplib.SMTP_SSL(cfg["SMTP_HOST"], porta, timeout=30, context=contexto)
    else:
        servidor = smtplib.SMTP(cfg["SMTP_HOST"], porta, timeout=30)
    with servidor:
        if porta != 465:
            servidor.starttls(context=contexto)  # nunca envia a senha sem TLS
        servidor.login(cfg["SMTP_USER"], cfg["SMTP_PASS"])
        recusados = servidor.send_message(msg)
    if recusados:
        raise smtplib.SMTPRecipientsRefused(recusados)


def main():
    parser = argparse.ArgumentParser(description="Envia o relatorio do sys-monitor por e-mail.")
    parser.add_argument("payload", nargs="?", default="/tmp/payload.json")
    parser.add_argument("--html", action="store_true", help="so imprime o HTML, sem enviar")
    args = parser.parse_args()
    try:
        dados = json.loads(Path(args.payload).read_text(encoding="utf-8"))
        if args.html:
            sys.stdout.buffer.write(montar_html(dados).encode("utf-8"))
            return 0
        enviar(dados, ler_env(Path(__file__).resolve().parent / ".env"))
    except (OSError, ValueError, smtplib.SMTPException) as erro:
        print(f"Falha ao enviar o e-mail: {type(erro).__name__}: {erro}", file=sys.stderr)
        return 1
    print("E-mail enviado com sucesso")
    return 0


if __name__ == "__main__":
    sys.exit(main())
