# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

Bash-based health monitor for a Raspberry Pi home server (SD card root + external HD, Docker stacks). A single script, `monitoramento.sh`, collects metrics into a JSON payload, and `enviar_email.py` (Python stdlib only) renders it as an HTML email and sends it over SMTP. Code, logs, comments and commit messages are in Portuguese (ASCII, no accents in log strings); keep that convention.

## Running

There is no build, lint config, or test suite.

```bash
./monitoramento.sh          # full run (requires .env; see .env.example)
bash -n monitoramento.sh    # syntax check
shellcheck monitoramento.sh # if installed
```

**A full run has real side effects on this host**: for every subdirectory of `HOME_GIT_DIR` whose images changed in the registry it runs `docker compose pull && up -d` (recreating containers, waiting on the `n8n` healthcheck), sends an email, and runs `docker image prune` if anything was pulled. Docker's data root is on the SD card, so pulls and container recreation are what degrade the Pi; avoid adding disk-heavy steps to the daily run. To test a single collector, source the functions without calling `main` (e.g. comment out the final `main` line in a scratch copy) rather than running the whole script. It runs daily from cron (logs like `261217-0800.log` in the repo dir are its output; only the 10 newest are kept and they are gitignored).

## Architecture

`main()` runs in order: `pull_all_images` (for each stack, `docker compose config --images`, then `imagem_precisa_pull` compares the local `RepoDigests` with the registry manifest digest fetched by `digest_remoto` via `curl` HEAD + bearer token (`token_registry` uses the running user's `docker login` credential when there is one, i.e. root's under cron, needed for private images such as `ghcr.io/mstrey/bolao/bolao`; otherwise anonymous); only stacks with a changed, missing or unverifiable image are pulled; `REGISTRY_ALIAS` maps Docker Hub mirrors like `docker.n8n.io` to the Hub to avoid 429s. Services with `build:` are handled by `servicos_build`/`imagens_base`, which read the `FROM` images of their Dockerfile; since BuildKit doesn't keep base images in the host store, `verifica_base` compares the remote base digest with the one recorded in the gitignored `.base-digests` state file (key `dir|service|base`, plus the built image ID; a changed image ID means it was rebuilt and the new digest is accepted, and a first sighting is recorded without rebuilding). An outdated base triggers `docker compose build --pull`) → `atualiza_n8n` (runs `$HOME_GIT_DIR/n8n/atualizar.sh`, as the repo owner when root, because n8n and its task runner must be upgraded together; that is why `n8n` must be in `EXCLUDED_DIRS`) → `coleta_hd` / `coleta_sd` / `coleta_ssd` / `coleta_memoria` / `coleta_cpu` / `coleta_uptime` / `coleta_containers` → `avalia_status_global` → `gerar_payload_json` (writes `/tmp/payload.json` with `jq`) → `enviar_email` (runs `enviar_email.py`) → `exibir_resumo` → `clean_disk` → `limpar_logs_antigos`.

- Collectors communicate through **global shell variables** (`HD_STATUS`, `RAM_PCT`, `CONTAINERS_LIST`, …) declared at the top of the script; `avalia_status_global` derives `GLOBAL_STATUS` (OK/WARNING/CRITICAL) from them. Thresholds are hardcoded in each function (disk >90%, RAM >85/95%, CPU temp >75°C).
- `processa_container` appends to the `containers_json` local declared in `coleta_containers` (bash dynamic scoping). `update_available` is true when the registry (or, for built images, a base image) has a newer digest — reusing the per-run `CACHE_DIGEST` — or when the running container's image ID differs from the host's image for the same tag (pulled but not recreated); "updated now" means the container was created <10 min ago (i.e. by `pull_all_images` in the same run). `coleta_containers` then filters with `jq` to only images built in the last 7 days or with `image_changed`.
- `.env` vars: `SMTP_HOST`, `SMTP_PORT` (465 = SSL, otherwise STARTTLS), `SMTP_USER`, `SMTP_PASS`, `EMAIL_FROM`, `EMAIL_TO` (read by `enviar_email.py` itself; keep the password in single quotes because `monitoramento.sh` also sources the file), `MOUNT_POINT`, `HOME_GIT_DIR`, `EXCLUDED_DIRS` (comma-separated dir names skipped by `pull_all_images`), `SSD_DEVICE` (optional, `/dev/disk/by-id/...` path whose SMART health `coleta_ssd` reads with `smartctl`; needs root, as in cron), and optionally `IGNORED_CONTAINERS` (a `|`-separated regex alternation, not in `.env.example`).

### JSON payload contract ↔ email

The payload keys (`status_global`, `tempo_execucao`, `sistema.uptime`, `sd_card`, `disco`, `ssd` (null when `SSD_DEVICE` is unset), `memoria`, `cpu`, `containers[]` with `name`, `image`, `image_created_sec`, `update_available`, `updated_now`, `image_changed`) are consumed by `enviar_email.py`. Changing a key in `gerar_payload_json` requires updating it too. Preview without sending: `./enviar_email.py payload.json --html`.

**Legacy:** `n8n/` and the `n8n-sync` skill belong to the previous delivery path (webhook → n8n), no longer called by the script and kept only for rollback. `n8n/sys-monitor.json` is a backup of the live workflow `sys-monitor` (id `ExQsUhUynVMNnOy6`: Webhook → Code in JavaScript → Send an Email). `code.js` is the source edited here; after changing it, run `/n8n-sync` (`.claude/skills/n8n-sync/`), which does the following: update the live Code node (it can be done via the n8n MCP: update, test with pinned data, publish) and then sync the backup with `jq --rawfile code n8n/code.js '(.nodes[] | select(.name == "Code in JavaScript") | .parameters.jsCode) = $code'`, also refreshing `versionId`/`settings` from the live workflow.
