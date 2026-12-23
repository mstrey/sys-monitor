#!/bin/bash                                                 

TEMPO_EXECUCAO=0
export LC_ALL=C                                             
# Define um PATH completo para garantir que comandos como df, awk e curl funcionem no cron
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Descobre o diretório real onde este script está salvo e entra nele
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

LOG_FILE="$SCRIPT_DIR/$(date '+%y%m%d-%H%M').log"

log_info() {
    echo "[INFO] $(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"
}

log_success() {
    echo "[✓] $(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"
}

log_error() {
    echo "[✗] $(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"
}

log_section() {
    {
        echo ""
        echo "=========================================="
        echo "$1"
        echo "=========================================="
    } | tee -a "$LOG_FILE"
}

limpar_logs_antigos() {
    log_info "Verificando logs antigos para remocao..."
    
    local total_logs=$(ls -1 "$SCRIPT_DIR"/*.log 2>/dev/null | wc -l)
    
    if [ "$total_logs" -gt 10 ]; then
        ls -1t "$SCRIPT_DIR"/*.log 2>/dev/null | tail -n +11 | xargs rm -f
        log_success "Logs antigos removidos. Mantidos apenas os 10 mais recentes."
    else
        log_info "A quantidade de logs ($total_logs) esta dentro do limite."
    fi
}

if [ ! -f .env ]; then
    log_error "Arquivo .env nao encontrado no diretorio $SCRIPT_DIR"
    exit 1
fi

source .env

MOUNT_POINT="${MOUNT_POINT}"
                                                           
HD_STATUS=""                                              
HD_MSG=""                                                 
HD_USAGE=0                                                
SD_STATUS=""                                              
SD_MSG=""                                                 
SD_USAGE=0                                                
SSD_DEVICE="${SSD_DEVICE:-}"
SSD_STATUS=""
SSD_MSG=""
SSD_TEMP=0
SSD_HORAS=0
SSD_REALOCADOS=0
SSD_FALHAS=0
RAM_TOTAL=0                                                 
RAM_USADA=0                                                 
RAM_PCT=0                                                   
CPU_LOAD=""                                                 
CPU_TEMP=""                                                 
UPTIME_FMT=""                                               
CONTAINERS_LIST="[]"
GLOBAL_STATUS="OK"     

coleta_hd() {
    log_info "Iniciando coleta de dados do disco..."
    if grep -qs "$MOUNT_POINT" /proc/mounts; then
        log_info "Ponto de montagem $MOUNT_POINT confirmado em /proc/mounts"
        local MOUNT_OPTS=$(awk -v m="$MOUNT_POINT" '$2==m {print $4}' /proc/mounts)
        HD_USAGE=$(df -h "$MOUNT_POINT" | awk 'NR==2 {print $5}' | sed 's/%//')
        HD_USAGE_ABS=$(df -h "$MOUNT_POINT" | awk 'NR==2 {print $3}')
        
        log_info "Uso do disco: ${HD_USAGE}%"
        
        if [[ "$MOUNT_OPTS" == *"ro"* ]]; then
            HD_STATUS="CRITICAL"
            HD_MSG="Falha de I/O. Modo Somente Leitura ativado."
            log_error "$HD_MSG"
            return
        fi
        
        if [ "$HD_USAGE" -gt 90 ]; then
            HD_STATUS="WARNING"
            HD_MSG="Espaco critico atingido."
            log_error "$HD_MSG"
            return
        fi
        
        HD_STATUS="OK"
        HD_MSG="Operacao normal."
        log_success "Disco operando normalmente"
        return
    fi
    HD_STATUS="CRITICAL"
    HD_MSG="Desconexao: O disco nao esta montado em $MOUNT_POINT."
    HD_USAGE=0
    HD_USAGE_ABS="0"
    log_error "$HD_MSG"
}

coleta_sd() {
    log_info "Iniciando coleta de dados do SD Card (Root)..."
    local sd_mount="/"
    
    local IS_RO=$(awk -v m="$sd_mount" '$2==m {print $4}' /proc/mounts | grep -P "(^|,)ro(,|$)")
    SD_USAGE=$(df -h "$sd_mount" | awk 'NR==2 {print $5}' | sed 's/%//')
    SD_USAGE_ABS=$(df -h "$sd_mount" | awk 'NR==2 {print $3}')
    
    log_info "Uso do SD Card: ${SD_USAGE}%"
    
    if [ -n "$IS_RO" ]; then
        SD_STATUS="CRITICAL"
        SD_MSG="Falha de I/O. Modo Somente Leitura ativado no SD."
        log_error "$SD_MSG"
        return
    fi
    
    if [ "$SD_USAGE" -gt 90 ]; then
        SD_STATUS="WARNING"
        SD_MSG="Espaco critico atingido no SD Card."
        log_error "$SD_MSG"
        return
    fi
    
    SD_STATUS="OK"
    SD_MSG="Operacao normal."
    log_success "SD Card operando normalmente"
}

# Le a saude SMART do SSD definido em SSD_DEVICE (.env). Sem SSD_DEVICE, nao faz nada.
coleta_ssd() {
    if [ -z "$SSD_DEVICE" ]; then
        log_info "SSD_DEVICE nao definido, coleta do SSD dispensada"
        return
    fi
    log_info "Iniciando coleta da saude do SSD..."

    # -d sat: o adaptador USB RTL9210B e confundido com NVMe na deteccao automatica
    local smart
    smart=$(timeout 30 smartctl -d sat -j -H -A -l selftest "$SSD_DEVICE" 2>/dev/null)
    if ! jq -e '.smart_status | has("passed")' <<< "$smart" >/dev/null 2>&1; then
        SSD_STATUS="WARNING"
        SSD_MSG="Nao foi possivel ler o SMART do SSD."
        log_error "$SSD_MSG"
        return
    fi

    # realocados = attr 5; falhas = gravacao (181) + apagamento (182) + erros nao corrigidos (187)
    local passou teste_falhou
    read -r passou SSD_TEMP SSD_HORAS SSD_REALOCADOS SSD_FALHAS teste_falhou < <(jq -r '
        def bruto($id): ([.ata_smart_attributes.table[]? | select(.id == $id) | .raw.value] | first) // 0;
        [ .smart_status.passed,
          (.temperature.current // 0),
          (.power_on_time.hours // 0),
          bruto(5),
          (bruto(181) + bruto(182) + bruto(187)),
          (.ata_smart_self_test_log.standard.table[0].status.passed == false)
        ] | map(tostring) | join(" ")' <<< "$smart")

    if [ "$passou" != "true" ]; then
        SSD_STATUS="CRITICAL"
        SSD_MSG="SMART reprovado: o SSD pode falhar em breve. Faca backup."
        log_error "$SSD_MSG"
        return
    fi

    local alertas=()
    [ "$teste_falhou" == "true" ] && alertas+=("ultimo autoteste falhou")
    [ "$SSD_REALOCADOS" -gt 0 ] && alertas+=("$SSD_REALOCADOS setores realocados")
    [ "$SSD_FALHAS" -gt 0 ] && alertas+=("$SSD_FALHAS erros de gravacao ou leitura")
    [ "$SSD_TEMP" -ge 70 ] && alertas+=("temperatura alta")
    if [ ${#alertas[@]} -gt 0 ]; then
        SSD_STATUS="WARNING"
        SSD_MSG=$(printf '%s; ' "${alertas[@]}")
        SSD_MSG="Atencao: ${SSD_MSG%; }."
        log_error "$SSD_MSG"
        return
    fi

    SSD_STATUS="OK"
    SSD_MSG="SMART aprovado, sem erros."
    log_success "SSD saudavel (${SSD_TEMP}C, ${SSD_HORAS}h de uso)"
}

coleta_memoria() {
    log_info "Iniciando coleta de dados de memoria..."
    RAM_TOTAL=$(free -m | awk '/Mem:/ {printf "%.2f", $2/1024}')
    RAM_USADA=$(free -m | awk '/Mem:/ {printf "%.2f", $3/1024}')
    RAM_PCT=$(awk "BEGIN {printf \"%.0f\", ($RAM_USADA/$RAM_TOTAL)*100}")
    log_info "Memoria total: ${RAM_TOTAL}GB"
    log_info "Memoria usada: ${RAM_USADA}GB (${RAM_PCT}%)"
    if [ "$RAM_PCT" -gt 90 ]; then
        log_error "Uso de memoria elevado: ${RAM_PCT}%"
        return
    fi
    if [ "$RAM_PCT" -gt 75 ]; then
        log_info "Uso de memoria moderado: ${RAM_PCT}%"
        return
    fi
    log_success "Uso de memoria saudavel: ${RAM_PCT}%"
    return
}                                                           

coleta_cpu() {                                                 
    log_info "Iniciando coleta de dados de CPU..."

    CPU_LOAD=$(cat /proc/loadavg | awk '{print $1}')
    log_info "Load average (1min): $CPU_LOAD"

    CPU_TEMP_RAW=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
    CPU_TEMP=$(awk "BEGIN {printf \"%.1f\", $CPU_TEMP_RAW/1000}")
    log_info "Temperatura da CPU: ${CPU_TEMP}°C"

    if (( $(echo "$CPU_TEMP > 75.0" | bc -l) )); then
        log_error "Temperatura elevada: ${CPU_TEMP}°C"
        return
    fi
    if (( $(echo "$CPU_TEMP > 60.0" | bc -l) )); then
        log_info "Temperatura moderada: ${CPU_TEMP}°C"
        return
    fi
    log_success "Temperatura adequada: ${CPU_TEMP}°C"
    return
}

coleta_uptime() {
    log_info "Iniciando coleta de uptime do sistema..."

    UPTIME_FMT=$(awk '{d=int($1/86400); h=int(($1%86400)/3600); m=int(($1%3600)/60); printf "%dd %dh %dm", d, h, m}' /proc/uptime)
    log_info "Uptime do sistema: $UPTIME_FMT"
    log_success "Coleta de uptime finalizada"
}

processa_container() {
    local container_name="$1"
    [ -z "$container_name" ] && return
    
    if echo "$container_name" | grep -E "^($IGNORED_CONTAINERS)$" > /dev/null; then
        skipped_count=$((skipped_count + 1))
        log_info "Ignorando container (na lista de exclusao): $container_name"
        return
    fi

    container_count=$((container_count + 1))
    log_info "Analisando container: $container_name"

    local current_image=$(docker inspect "$container_name" --format='{{.Config.Image}}' 2>/dev/null)
    if [ -z "$current_image" ]; then
        log_error "  Falha ao obter imagem do container $container_name"
        return
    fi
    log_info "  Imagem atual: $current_image"

    local versao_limpa=""
    
    if [[ "$current_image" == *":"* ]]; then
        versao_limpa="${current_image##*:}"
    fi
    
    if [ -z "$versao_limpa" ] || [ "$versao_limpa" == "latest" ]; then
        versao_limpa=$(docker inspect "$container_name" --format='{{ index .Config.Labels "org.opencontainers.image.version" }}' 2>/dev/null)
        
        if [ -z "$versao_limpa" ]; then
            versao_limpa=$(docker inspect "$container_name" --format='{{ range .Config.Env }}{{println .}}{{end}}' 2>/dev/null | grep -iE '(_VERSION=|^VERSION=)' | head -n 1 | cut -d'=' -f2)
        fi
        
        if [ -z "$versao_limpa" ]; then
            versao_limpa="latest"
        fi
    fi
    
    log_info "  Versão identificada: $versao_limpa"
    
    local update_available="false"
    local updated_now="false"
    local image_changed="false"
    
    local image_name=$(echo "$current_image" | cut -d':' -f1)
    log_info "  Verificando atualizacoes para $image_name..."

    local container_image_id=$(docker inspect "$container_name" --format='{{.Image}}' 2>/dev/null)
    local host_image_id=$(docker inspect "$current_image" --format='{{.Id}}' 2>/dev/null)

    local created_at=$(docker inspect "$container_name" --format='{{.Created}}' 2>/dev/null)
    local created_sec=$(date +%s -d "$created_at" 2>/dev/null || echo 0)
    local now_sec=$(date +%s)
    local age_sec=$((now_sec - created_sec))

    local image_created_at=$(docker inspect "$current_image" --format='{{.Created}}' 2>/dev/null)
    local image_created_sec=$(date +%s -d "$image_created_at" 2>/dev/null || echo 0)

    log_info "Container Image: ${container_image_id:0:18}... - Host Image: ${host_image_id:0:18}..."

    # Nova versao no registry (ou na base, para imagens construidas no host)
    local registry_pendente="false"
    verifica_imagem "$current_image"
    case "$STATUS_IMAGEM" in
        nova)
            registry_pendente="true"
            ;;
        erro)
            log_error "  Falha ao consultar o registry de $current_image"
            ;;
        local)
            local dir_compose servico_compose
            dir_compose=$(docker inspect "$container_name" --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' 2>/dev/null)
            servico_compose=$(docker inspect "$container_name" --format '{{ index .Config.Labels "com.docker.compose.service" }}' 2>/dev/null)
            if [ -n "$dir_compose" ] && [ -n "$servico_compose" ]; then
                local linha_build
                linha_build=$(servicos_build "$dir_compose" | awk -F'\t' -v s="$servico_compose" '$1 == s')
                if [ -n "$linha_build" ] && servico_build_desatualizado "$dir_compose" "$servico_compose" \
                        "$(cut -f2 <<< "$linha_build")" "$(cut -f3 <<< "$linha_build")"; then
                    registry_pendente="true"
                fi
            fi
            ;;
    esac

    if [ "$registry_pendente" == "true" ]; then
        update_available="true"
        image_changed="true"
        log_info "  ! Nova versao disponivel no registry para $container_name"
    elif [ -n "$host_image_id" ] && [ "$container_image_id" != "$host_image_id" ]; then
        update_available="true"
        image_changed="true"
        log_info "  ! Nova versao baixada para $container_name (Requer recriacao do container)"
    elif [ $age_sec -lt 600 ]; then
        updated_now="true"
        image_changed="true"
        log_success "  ✓ NOVA VERSÃO APLICADA! Container recém-atualizado: $container_name"
    else
        log_success "  Container em conformidade: $container_name"
    fi

    containers_json="${containers_json}{\"name\":\"$container_name\",\"image\":\"$versao_limpa\",\"image_created_sec\":$image_created_sec,\"update_available\":$update_available,\"updated_now\":$updated_now,\"image_changed\":$image_changed},"
}

coleta_containers() {                                           
    log_info "Iniciando coleta de containers Docker..."

    CONTAINERS_LIST="[]"
    
    if ! command -v docker &> /dev/null; then
        log_error "Docker nao esta instalado no sistema"
        log_success "Coleta de containers finalizada (Docker nao disponivel)"
        return
    fi

    if ! docker ps &> /dev/null; then
        log_error "Docker nao esta em execucao ou sem permissao"
        log_success "Coleta de containers finalizada (Docker indisponivel)"
        return
    fi

    local containers_json=""
    local container_count=0
    local skipped_count=0

    while IFS= read -r container_name; do
        processa_container "$container_name"
    done <<< "$(docker ps --format '{{.Names}}'; [ "$AUTOHEAL_PAUSADO" = true ] && echo "$AUTOHEAL_CONTAINER")"

    if [ -n "$containers_json" ]; then
        CONTAINERS_LIST="[${containers_json%,}]"
    fi

    # Mantem apenas imagens com alteracao na ultima semana:
    # imagem construida nos ultimos 7 dias ou imagem nova disponivel/atualizada no host
    local semana_sec=$((7 * 24 * 60 * 60))
    local limite_sec=$(( $(date +%s) - semana_sec ))

    local containers_filtrados
    containers_filtrados=$(echo "$CONTAINERS_LIST" | jq -c \
        --argjson limite "$limite_sec" \
        '[.[] | select((.image_created_sec // 0) >= $limite or (.image_changed // false))]' 2>/dev/null)

    if [ -n "$containers_filtrados" ]; then
        CONTAINERS_LIST="$containers_filtrados"
    else
        log_error "Falha ao filtrar containers por data de alteracao das imagens"
        CONTAINERS_LIST="[]"
    fi

    local alterados_count=$(echo "$CONTAINERS_LIST" | jq '. | length' 2>/dev/null || echo 0)
    log_info "Total de containers analisados: $container_count"
    log_info "Imagens com alteracao na ultima semana: $alterados_count (de $container_count)"
    log_success "Coleta de containers finalizada"
}

avalia_status_global() {
    log_info "Avaliando status global do sistema..."

    GLOBAL_STATUS="OK"
    local TEMP_ALTA=$(awk "BEGIN {if ($CPU_TEMP > 75.0) print 1; else print 0}")

    if [ "$HD_STATUS" == "CRITICAL" ] || [ "$SD_STATUS" == "CRITICAL" ] || [ "$SSD_STATUS" == "CRITICAL" ] || [ "$RAM_PCT" -gt 95 ]; then
        GLOBAL_STATUS="CRITICAL"
        log_error "Status global: CRITICAL (SD, SSD, HD ou memoria em estado critico)"
    elif [ "$HD_STATUS" == "WARNING" ] || [ "$SD_STATUS" == "WARNING" ] || [ "$SSD_STATUS" == "WARNING" ] || [ "$RAM_PCT" -gt 85 ] || [ "$TEMP_ALTA" -eq 1 ]; then
        GLOBAL_STATUS="WARNING"
        log_error "Status global: WARNING (Alerta em SD, SSD, HD, memoria ou temperatura)"
    else
        GLOBAL_STATUS="OK"
        log_success "Status global: OK (Sistema saudavel)"
    fi

    log_success "Avaliacao de status finalizada"
}

gerar_payload_json() {
    log_info "Gerando payload JSON..."

    jq -n \
      --arg status "$GLOBAL_STATUS" \
      --arg total_time "$TEMPO_EXECUCAO" \
      --arg hd_status "$HD_STATUS" \
      --arg hd_msg "$HD_MSG" \
      --arg hd_uso "$HD_USAGE" \
      --arg hd_uso_abs "$HD_USAGE_ABS" \
      --arg sd_status "$SD_STATUS" \
      --arg sd_msg "$SD_MSG" \
      --arg sd_uso "$SD_USAGE" \
      --arg sd_uso_abs "$SD_USAGE_ABS" \
      --arg ssd_status "$SSD_STATUS" \
      --arg ssd_msg "$SSD_MSG" \
      --arg ssd_temp "$SSD_TEMP" \
      --arg ssd_horas "$SSD_HORAS" \
      --arg ssd_realocados "$SSD_REALOCADOS" \
      --arg ssd_falhas "$SSD_FALHAS" \
      --arg r_pct "$RAM_PCT" \
      --arg r_uso "$RAM_USADA" \
      --arg c_load "$CPU_LOAD" \
      --arg c_temp "$CPU_TEMP" \
      --arg sys_up "$UPTIME_FMT" \
      --argjson containers "$CONTAINERS_LIST" \
      '{
         status_global: $status,
         tempo_execucao: $total_time,
         sistema: { uptime: $sys_up },
         sd_card: { status: $sd_status, mensagem: $sd_msg, uso_pct: $sd_uso, uso_abs: $sd_uso_abs },
         disco: { status: $hd_status, mensagem: $hd_msg, uso_pct: $hd_uso, uso_abs: $hd_uso_abs },
         ssd: (if $ssd_status == "" then null else { status: $ssd_status, mensagem: $ssd_msg, temperatura_c: $ssd_temp, horas_uso: $ssd_horas, setores_realocados: $ssd_realocados, erros: $ssd_falhas } end),
         memoria: { uso_pct: $r_pct, uso_abs: $r_uso },
         cpu: { load_1m: $c_load, temperatura_c: $c_temp },
         containers: $containers
       }' > /tmp/payload.json

    if [ $? -eq 0 ]; then
        log_success "JSON gerado com sucesso em /tmp/payload.json"
    else
        log_error "Falha na geracao do JSON"
    fi
}

enviar_email() {
    log_info "Enviando relatorio por e-mail..."

    local saida
    if saida=$("$SCRIPT_DIR/enviar_email.py" /tmp/payload.json 2>&1); then
        log_success "$saida"
        return 0
    fi
    log_error "$saida"
    return 1
}

exibir_resumo() {
    log_section "RESUMO DA EXECUCAO"
    echo "Status Global: $GLOBAL_STATUS"
    echo "SD: $SD_STATUS (${SD_USAGE}%) - $SD_MSG"
    [ -n "$SSD_STATUS" ] && echo "SSD: $SSD_STATUS - $SSD_MSG"
    echo "HD: $HD_STATUS (${HD_USAGE}%) - $HD_MSG"
    echo "Memoria: ${RAM_PCT}% (${RAM_USADA}MB/${RAM_TOTAL}MB)"
    echo "CPU: Load ${CPU_LOAD}, Temperatura ${CPU_TEMP}°C"
    echo "Uptime: $UPTIME_FMT"

    local container_count=$(echo "$CONTAINERS_LIST" | jq '. | length' 2>/dev/null || echo "0")
    echo "Imagens com alteracao na ultima semana: $container_count"

    echo ""
    echo "Timestamp final: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "=========================================="
}

clean_disk() {
    rm -f /tmp/payload.json

    # O prune varre todo o /var/lib/docker no SD; so vale a pena quando algum pull
    # deixou imagens orfas (as substituidas pela nova versao).
    if [ "$IMAGENS_ATUALIZADAS" -eq 0 ]; then
        log_info "Nenhuma imagem atualizada, limpeza do docker dispensada"
        return
    fi

    log_info "Limpando docker..."
    docker image prune -f >/dev/null 2>&1
    log_success "Docker limpo!"
}

# Registries que sao espelhos do Docker Hub (mesmo digest). Consultar o Hub direto
# evita o rate limit (HTTP 429) desses proxies.
declare -A REGISTRY_ALIAS=( ["docker.io"]="registry-1.docker.io" ["docker.n8n.io"]="registry-1.docker.io" )

MANIFEST_ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.oci.image.manifest.v1+json'

# Pede um token de leitura ao servico de autenticacao do registry. Usa a credencial
# do "docker login" do usuario atual (root no cron), necessaria para imagens privadas;
# sem ela, ou se for recusada, tenta como anonimo.
token_registry() {
    local registry="$1" realm="$2" service="$3" repo="$4"
    local args=(-sS --max-time 20 -G "$realm" --data-urlencode "service=$service"
        --data-urlencode "scope=repository:$repo:pull")
    local cred token=""

    cred=$(jq -r --arg r "$registry" '.auths[$r].auth // empty' \
        "${DOCKER_CONFIG:-$HOME/.docker}/config.json" 2>/dev/null)
    if [ -n "$cred" ] && [[ "$realm" == https://* ]]; then
        # Cabecalho via stdin para a credencial nao aparecer na lista de processos
        token=$(curl "${args[@]}" -H @- <<< "Authorization: Basic $cred" 2>/dev/null \
            | jq -r '.token // .access_token // empty' 2>/dev/null)
    fi
    if [ -z "$token" ]; then
        token=$(curl "${args[@]}" 2>/dev/null | jq -r '.token // .access_token // empty' 2>/dev/null)
    fi
    [ -n "$token" ] && echo "$token"
}

# Imprime o digest do manifest remoto de uma imagem (ex.: traefik:v3, ghcr.io/org/app:tag).
# Usa HEAD, que nao conta no rate limit do Docker Hub. Retorna 1 se nao conseguir consultar.
digest_remoto() {
    local ref="${1%%@*}"
    local registry repo tag="latest"
    local first="${ref%%/*}"

    if [[ "$ref" == */* && ( "$first" == *.* || "$first" == *:* || "$first" == "localhost" ) ]]; then
        registry="$first"
        repo="${ref#*/}"
    else
        registry="registry-1.docker.io"
        repo="$ref"
        [[ "$repo" != */* ]] && repo="library/$repo"
    fi
    registry="${REGISTRY_ALIAS[$registry]:-$registry}"

    if [[ "${repo##*/}" == *:* ]]; then
        tag="${repo##*:}"
        repo="${repo%:*}"
    fi

    local url="https://$registry/v2/$repo/manifests/$tag"
    local headers
    headers=$(curl -sSI --max-time 20 -H "Accept: $MANIFEST_ACCEPT" "$url" 2>/dev/null) || return 1

    if grep -qiE '^HTTP/[0-9.]+ 401' <<< "$headers"; then
        local auth realm service token
        auth=$(grep -i '^www-authenticate:' <<< "$headers" | tr -d '\r')
        realm=$(grep -oE 'realm="[^"]+"' <<< "$auth" | cut -d'"' -f2)
        service=$(grep -oE 'service="[^"]+"' <<< "$auth" | cut -d'"' -f2)
        [ -z "$realm" ] && return 1
        token=$(token_registry "$registry" "$realm" "$service" "$repo") || return 1
        headers=$(curl -sSI --max-time 20 -H "Accept: $MANIFEST_ACCEPT" -H "Authorization: Bearer $token" "$url" 2>/dev/null) || return 1
    fi

    grep -qiE '^HTTP/[0-9.]+ 200' <<< "$headers" || return 1
    grep -i '^docker-content-digest:' <<< "$headers" | awk '{print $2}' | tr -d '\r'
}

# Cache dos digests remotos da execucao (imagem -> digest ou ERRO), para que a
# atualizacao e o relatorio nao consultem o mesmo registry duas vezes.
declare -A CACHE_DIGEST
DIGEST_REMOTO=""

consulta_digest() {
    local image="$1"
    if [ -z "${CACHE_DIGEST[$image]+x}" ]; then
        local digest
        if digest=$(digest_remoto "$image") && [ -n "$digest" ]; then
            CACHE_DIGEST[$image]="$digest"
        else
            CACHE_DIGEST[$image]="ERRO"
        fi
    fi
    DIGEST_REMOTO="${CACHE_DIGEST[$image]}"
}

# Define STATUS_IMAGEM para uma imagem de registry:
#   atualizada | nova | ausente | local (construida no host, sem registry) | erro
STATUS_IMAGEM=""
verifica_imagem() {
    local image="$1"

    if ! docker image inspect "$image" &> /dev/null; then
        STATUS_IMAGEM="ausente"
        return
    fi

    local local_digests
    local_digests=$(docker image inspect "$image" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null | sed 's/.*@//')
    if [ -z "$local_digests" ]; then
        STATUS_IMAGEM="local"
        return
    fi

    consulta_digest "$image"
    if [ "$DIGEST_REMOTO" == "ERRO" ]; then
        STATUS_IMAGEM="erro"
    elif grep -qxF "$DIGEST_REMOTO" <<< "$local_digests"; then
        STATUS_IMAGEM="atualizada"
    else
        STATUS_IMAGEM="nova"
    fi
}

# Lista os servicos com build de um diretorio compose, um por linha:
# servico <TAB> imagem gerada <TAB> caminho do Dockerfile
servicos_build() {
    (cd "$1" && docker compose config --format json 2>/dev/null) | jq -r '
        .name as $projeto
        | .services | to_entries[] | select(.value.build)
        | (.value.build.dockerfile // "Dockerfile") as $df
        | [ .key,
            (.value.image // ($projeto + "-" + .key)),
            (if ($df | startswith("/")) then $df else (.value.build.context + "/" + $df) end)
          ] | @tsv' 2>/dev/null
}

# Imagens base (FROM) de um Dockerfile, ignorando estagios internos (AS),
# scratch e referencias com variaveis.
imagens_base() {
    [ -f "$1" ] || return
    awk '
        toupper($1) == "FROM" {
            i = 2
            while ($i ~ /^--/) i++
            img = $i
            if (img != "scratch" && img !~ /\$/ && !(tolower(img) in estagios)) print img
            if (toupper($(i + 1)) == "AS") estagios[tolower($(i + 2))] = 1
        }' "$1" | sort -u
}

# O BuildKit nao deixa a imagem base no host, entao nao ha digest local para comparar.
# Guardamos o digest da base visto quando a imagem construida foi gerada:
#   diretorio|servico|base <TAB> digest da base <TAB> id da imagem construida
# Se a imagem construida mudar (rebuild, pelo script ou manual), o digest atual e aceito.
BASE_STATE_FILE="$SCRIPT_DIR/.base-digests"

# Define STATUS_IMAGEM (atualizada | nova | erro) para a base de uma imagem construida.
verifica_base() {
    local chave="${1%/}|$2|$3" base="$3" image_id="$4"

    consulta_digest "$base"
    if [ "$DIGEST_REMOTO" == "ERRO" ]; then
        STATUS_IMAGEM="erro"
        return
    fi

    local registro digest_salvo id_salvo
    registro=$(awk -F'\t' -v k="$chave" '$1 == k {print $2 "\t" $3}' "$BASE_STATE_FILE" 2>/dev/null)
    digest_salvo="${registro%%$'\t'*}"
    id_salvo="${registro#*$'\t'}"

    if [ -n "$registro" ] && [ "$digest_salvo" != "$DIGEST_REMOTO" ] && [ "$id_salvo" == "$image_id" ]; then
        STATUS_IMAGEM="nova"
        return
    fi

    if [ "$registro" != "$DIGEST_REMOTO"$'\t'"$image_id" ]; then
        { grep -vF "$chave"$'\t' "$BASE_STATE_FILE" 2>/dev/null
          printf '%s\t%s\t%s\n' "$chave" "$DIGEST_REMOTO" "$image_id"
        } > "$BASE_STATE_FILE.tmp" && mv "$BASE_STATE_FILE.tmp" "$BASE_STATE_FILE"
    fi
    STATUS_IMAGEM="atualizada"
}

# Verifica as bases de um servico construido. Retorna 0 se alguma base tem nova versao.
servico_build_desatualizado() {
    local dir="$1" servico="$2" imagem="$3" dockerfile="$4"
    local image_id base desatualizado=1
    image_id=$(docker image inspect "$imagem" --format '{{.Id}}' 2>/dev/null)

    while IFS= read -r base; do
        [ -z "$base" ] && continue
        verifica_base "$dir" "$servico" "$base" "$image_id"
        case "$STATUS_IMAGEM" in
            nova) log_info "    $imagem: nova versao da base $base"; desatualizado=0 ;;
            erro) log_error "    $imagem: falha ao consultar a base $base" ;;
            *)    log_info "    $imagem: base $base atualizada" ;;
        esac
    done <<< "$(imagens_base "$dockerfile")"

    return $desatualizado
}

IMAGENS_ATUALIZADAS=0
AUTOHEAL_CONTAINER="autoheal"
AUTOHEAL_PAUSADO=false

# Verifica as imagens de uma stack e recria os containers se houver versao nova.
# Uso: atualiza_stack <diretorio> <nome no log> [arquivo compose fora do padrao]
atualiza_stack() {
    local dir="$1" dir_name="$2"
    if [ -n "${3:-}" ]; then
        local -x COMPOSE_FILE="$3"
        # O "name:" do arquivo prevalece sobre o COMPOSE_PROJECT_NAME do .env da stack
        local projeto
        projeto=$(sed -n 's/^name:[[:space:]]*//p' "$dir/$3" | tr -d "\"'\r" | awk '{print $1; exit}')
        [ -n "$projeto" ] && local -x COMPOSE_PROJECT_NAME="$projeto"
    fi

    log_info "Verificando imagens em: $dir_name"
    local stack_images
    stack_images=$(cd "$dir" && docker compose config --images 2>/dev/null)
    if [ -z "$stack_images" ]; then
        log_info "  Nenhuma imagem encontrada (sem compose valido)"
        return
    fi

    local builds
    builds=$(servicos_build "$dir")
    local imagens_build
    imagens_build=$(cut -f2 <<< "$builds")

    local precisa_pull=false
    local precisa_build=false
    local image
    while IFS= read -r image; do
        [ -z "$image" ] && continue
        grep -qxF "$image" <<< "$imagens_build" && continue

        verifica_imagem "$image"
        case "$STATUS_IMAGEM" in
            atualizada) log_info "    $image: atualizada" ;;
            local)      log_info "    $image: imagem local, sem registry para consultar" ;;
            ausente)    log_info "    $image: ausente localmente"; precisa_pull=true ;;
            nova)       log_info "    $image: nova versao disponivel (${DIGEST_REMOTO:0:19}...)"; precisa_pull=true ;;
            erro)       log_error "    $image: falha ao consultar o registry, fazendo pull por precaucao"; precisa_pull=true ;;
        esac
    done <<< "$stack_images"

    local servico imagem dockerfile
    while IFS=$'\t' read -r servico imagem dockerfile; do
        [ -z "$servico" ] && continue
        if servico_build_desatualizado "$dir" "$servico" "$imagem" "$dockerfile"; then
            precisa_build=true
        fi
    done <<< "$builds"

    if [ "$precisa_pull" = false ] && [ "$precisa_build" = false ]; then
        log_success "  Sem atualizacoes em: $dir_name"
        return
    fi

    local cmd_pull="true" cmd_build="true"
    [ "$precisa_pull" = true ] && cmd_pull="docker compose pull -q --ignore-buildable"
    # --pull faz o BuildKit buscar a versao nova da base; so roda quando a base mudou
    [ "$precisa_build" = true ] && cmd_build="docker compose build --pull -q"

    log_info "Atualizando containers em: $dir_name (pull: $precisa_pull, build: $precisa_build)"
    IMAGENS_ATUALIZADAS=$((IMAGENS_ATUALIZADAS + 1))
    if (cd "$dir" && $cmd_pull && $cmd_build && docker compose up -d); then
        # O up da stack do autoheal o religa; para de novo ate o fim da execucao
        pausa_autoheal
        if [[ "$dir_name" == "n8n" ]]; then
            log_info "Aguardando n8n ficar saudável..."
            local attempts=0
            while [ "$(docker inspect --format='{{.State.Health.Status}}' n8n 2>/dev/null)" != "healthy" ]; do
                sleep 5
                attempts=$((attempts + 1))
                if [ $attempts -gt 30 ]; then
                    log_error "Timeout aguardando healthcheck do n8n."
                    break
                fi
            done
            log_success "n8n está online!"
        fi
        return
    fi
    log_error "Falha ao atualizar o diretorio $dir_name"
}

# O autoheal reinicia containers cujo healthcheck estoura o timeout durante o pico de
# I/O das atualizacoes, o que piora a carga e pode entrar em loop. Usa stop em vez
# de pause porque o "docker compose up -d" da stack dele falharia com o container pausado.
pausa_autoheal() {
    [ "$(docker inspect --format='{{.State.Running}}' "$AUTOHEAL_CONTAINER" 2>/dev/null)" = "true" ] || return 0

    # Marca antes do stop para que uma interrupcao no meio dele tambem religue o container
    AUTOHEAL_PAUSADO=true
    if docker stop "$AUTOHEAL_CONTAINER" >/dev/null 2>&1; then
        log_info "Autoheal pausado durante a execucao"
    else
        log_error "Falha ao pausar o autoheal"
    fi
}

# Chamada pelo trap de EXIT: so religa se foi este script que parou
retoma_autoheal() {
    [ "$AUTOHEAL_PAUSADO" = true ] || return 0

    local tentativa
    for tentativa in 1 2 3; do
        if docker start "$AUTOHEAL_CONTAINER" >/dev/null 2>&1; then
            AUTOHEAL_PAUSADO=false
            log_success "Autoheal retomado"
            return 0
        fi
        sleep 5
    done
    log_error "Falha ao retomar o autoheal; execute: docker start $AUTOHEAL_CONTAINER"
}

pull_all_images() {
    log_info "Verificando novas imagens nos registries..."

    if [ -z "$HOME_GIT_DIR" ]; then
        log_error "Variavel HOME_GIT_DIR nao esta definida."
        return
    fi

    if [ ! -d "$HOME_GIT_DIR" ]; then
        log_error "Diretorio nao encontrado: $HOME_GIT_DIR"
        return
    fi

    IFS=',' read -r -a excluded_array <<< "${EXCLUDED_DIRS:-}"

    for dir in "$HOME_GIT_DIR"/*/; do
        [ -d "$dir" ] || continue
        
        dir_name=$(basename "$dir")
        
        skip=false
        for exc in "${excluded_array[@]}"; do
            exc="${exc#"${exc%%[![:space:]]*}"}"
            exc="${exc%"${exc##*[![:space:]]}"}"
            
            if [ "$dir_name" = "$exc" ]; then
                skip=true
                break
            fi
        done

        if [ "$skip" = true ]; then
            log_info "Ignorando diretorio: $dir_name (lista de exclusoes)"
            continue
        fi

        atualiza_stack "$dir" "$dir_name"
    done

    # Arquivos compose adicionais, verificados mesmo em diretorios excluidos
    local extras extra
    IFS=',' read -r -a extras <<< "${EXTRA_COMPOSE_FILES:-}"
    for extra in "${extras[@]}"; do
        extra=$(xargs <<< "$extra")
        [ -z "$extra" ] && continue
        if [ ! -f "$HOME_GIT_DIR/$extra" ]; then
            log_error "Arquivo compose adicional nao encontrado: $extra"
            continue
        fi
        atualiza_stack "$(dirname "$HOME_GIT_DIR/$extra")" "$extra" "$(basename "$extra")"
    done
    log_success "Processo de pull de imagens concluido."
}

# O n8n fica fora do pull_all_images (EXCLUDED_DIRS): ele e o task runner precisam
# estar sempre na mesma versao, o que e garantido pelo atualizar.sh do proprio repo.
atualiza_n8n() {
    local dir="$HOME_GIT_DIR/n8n"
    local script="$dir/atualizar.sh"

    if [ ! -x "$script" ]; then
        log_info "Atualizacao do n8n dispensada ($script nao encontrado)"
        return
    fi

    log_info "Verificando atualizacao do n8n..."

    # No cron roda como root: executa como o dono do repo para nao trocar o dono
    # do .env e dos backups
    local cmd=("$script")
    local dono
    dono=$(stat -c %U "$dir")
    if [ "$(id -u)" -eq 0 ] && [ "$dono" != "root" ]; then
        cmd=(runuser -u "$dono" -- env HOME="$(getent passwd "$dono" | cut -d: -f6)" "$script")
    fi

    "${cmd[@]}" 2>&1 | while IFS= read -r linha; do log_info "  $linha"; done
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then
        log_success "Verificacao do n8n concluida"
    else
        log_error "Falha ao atualizar o n8n"
    fi
}

main() {
    local start_time=$SECONDS
    log_section "INICIANDO MONITORAMENTO DO SISTEMA"
    log_info "Data/Hora: $(date '+%Y-%m-%d %H:%M:%S')"
    log_info "Hostname: $(hostname)"

    trap retoma_autoheal EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    pausa_autoheal

    pull_all_images
    atualiza_n8n
    coleta_hd
    coleta_sd
    coleta_ssd
    coleta_memoria
    coleta_cpu
    coleta_uptime
    coleta_containers
    avalia_status_global

    TEMPO_EXECUCAO=$(( SECONDS - start_time ))

    gerar_payload_json
    enviar_email
    exibir_resumo

    log_section "MONITORAMENTO CONCLUIDO"

    clean_disk
    limpar_logs_antigos
}

main
