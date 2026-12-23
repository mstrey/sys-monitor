# sys-monitor

Sistema em Bash para monitoramento local de servidores Unix/Linux, com envio de alertas e relatórios periódicos por e-mail (SMTP).

## Detalhes do Projeto

O script `monitoramento.sh` realiza a coleta de diversas métricas essenciais do sistema:
- **Disco Externo (HD/SSD)**: Verifica o uso (alerta \> 90%) e o status de montagem (read-only/desconectado).
- **SD Card (Root)**: Verifica o armazenamento da partição root e falhas de I/O.
- **Memória RAM**: Coleta o consumo e alerta em níveis críticos.
- **Processador (CPU)**: Apura a temperatura térmica e a carga instantânea (Load Average).
- **Uptime**: Registro do tempo de atividade ininterrupto do servidor.
- **Atualização de imagens**: para cada stack em `HOME_GIT_DIR`, consulta o digest da imagem no registry via `curl` e só faz `docker compose pull`/`up -d` quando existe versão nova (para imagens construídas localmente, verifica as imagens base do `FROM` do Dockerfile e faz `docker compose build --pull` quando alguma base muda). O `docker image prune` só roda quando algo foi atualizado. O relatório marca como pendentes os containers com versão nova no registry.
- **Docker Containers**: Analisa a integridade e busca novas atualizações de imagem para os containers ativos (ignorando alguns configuráveis). Apenas as imagens com alguma alteração na última semana (imagem construída nos últimos 7 dias ou atualização aplicada/pendente no host) são incluídas no relatório.

Após avaliar as métricas e consolidar o "Status Global" do sistema, o script gera um pacote JSON e o `enviar_email.py` o transforma em um e-mail HTML, enviado diretamente por SMTP.

## Dependências

Para executar adequadamente em seu ambiente, certifique-se de possuir:
- `bash`
- `curl` e `jq` (para consultar os registries e gerar o JSON)
- `bc` e `awk` (para cálculos numéricos flutuantes)
- `docker` (opcional: se não estiver em execução ele apenas ignora a listagem)
- `python3` (apenas a biblioteca padrão) e uma conta SMTP para enviar o relatório

## Como implantar em um novo ambiente

Siga o passo a passo abaixo para levar o monitoramento ao seu novo servidor:

### 1. Clonar o projeto
```bash
git clone <URL-do-repositorio> sys-monitor
cd sys-monitor
```

### 2. Configuração Variáveis de Ambiente
Copie o arquivo de exemplo e insira suas predefinições:
```bash
cp .env.example .env
nano .env
```
Variáveis principais:
* `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASS`: Conta SMTP (porta 465 usa SSL; as demais, STARTTLS)
* `EMAIL_FROM`, `EMAIL_TO`: Remetente e destinatário do relatório
* `MOUNT_POINT="<caminho-do-disco-montado>"`: O caminho de disco montado que deverá ser analisado pelo script.

### 3. Permissões
Dê a permissão correta e tente iniciar pelo menos uma vez manualmente para validar a saída no terminal.
```bash
chmod +x monitoramento.sh
./monitoramento.sh
```

### 4. Automatizando com Cron
Use o crontab se desejar fazer com que a aplicação rode recorrentemente em seu background, repassando os status nos e-mails.
```bash
crontab -e
```
Exemplo para envio diário:
```cron
0 0 * * * cd /caminho/absoluto/sys-monitor && ./monitoramento.sh >> /var/log/sys-monitor.log 2>&1
```
