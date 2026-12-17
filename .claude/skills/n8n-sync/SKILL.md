---
name: n8n-sync
description: Publica o n8n/code.js no nó "Code in JavaScript" do workflow sys-monitor no n8n (testa antes, sem enviar e-mail) e depois atualiza o backup local n8n/sys-monitor.json com o que ficou no ar.
disable-model-invocation: true
---

# n8n-sync

Leva o `n8n/code.js` (a fonte editada no repo) para o workflow **sys-monitor** do n8n
(id `ExQsUhUynVMNnOy6`, nós Webhook → Code in JavaScript → Send an Email) e sincroniza o
backup `n8n/sys-monitor.json`. Use as ferramentas do MCP `claude_ai_n8n` (carregue com
ToolSearch). Se o id não existir mais, procure com `search_workflows` (query `sys-monitor`).

## 1. Preparar

1. `get_user_preferences` e siga o que vier.
2. Leia o `n8n/code.js` inteiro (é o conteúdo que vai para o nó).
3. `get_workflow_details` (com `includePinData: true`) e pegue o `jsCode` do nó
   "Code in JavaScript" que está no ar.

## 2. Não sobrescrever edições feitas direto no n8n

Compare o código do n8n com `git show HEAD:n8n/code.js` e com o `n8n/code.js` atual:

- igual a um dos dois: siga em frente;
- já igual ao `code.js` atual e com `activeVersion.sameAsDraft: true`: o nó já está em dia,
  pule para o passo 5 (só o backup);
- diferente de ambos: alguém editou o código no n8n. **Pare**, mostre a diferença e pergunte
  se é para sobrescrever ou para trazer a mudança para o `code.js` primeiro.

## 3. Atualizar e testar

1. `update_workflow` com uma operação `updateNodeParameters` no nó "Code in JavaScript",
   `parameters: { jsCode: <conteúdo exato do code.js> }`, com `versionName` curto (até 5
   palavras) e `versionDescription` dizendo o que mudou no código.
2. `test_workflow` com pin data para **Webhook** e **Send an Email** (o nó de e-mail tem
   credencial e fica pinado, então nenhum e-mail sai). O Webhook recebe o payload dentro de
   `body`, no formato gerado por `gerar_payload_json` no `monitoramento.sh`: `status_global`,
   `tempo_execucao`, `sistema`, `sd_card`, `disco`, `memoria`, `cpu` e `containers[]` (com
   `name`, `image`, `image_created_sec`, `update_available`, `updated_now`, `image_changed`).
   Inclua casos que exercitem o que mudou no código.
3. `get_workflow_execution` (`includeData: true`, `nodeNames: ["Code in JavaScript"]`) e
   confira se `html` e `subject` saíram como esperado. Se o teste falhar, pare e reporte; não
   publique.

## 4. Publicar

`publish_workflow` com o mesmo nome/descrição da versão. Confirme que
`publicationStatus.liveVersionId` é o novo `versionId` (se vier `in_progress`, consulte
`get_workflow_details` até concluir).

## 5. Atualizar o backup local

Com o `versionId` publicado e os `settings` retornados por `get_workflow_details`:

```bash
tmp=$(mktemp) && jq --rawfile code n8n/code.js \
   --arg version "<versionId publicado>" \
   --argjson settings '<settings do workflow no ar, em JSON>' '
  (.nodes[] | select(.name == "Code in JavaScript") | .parameters.jsCode) = $code
  | .versionId = $version
  | .settings = $settings
'  n8n/sys-monitor.json > "$tmp" && mv "$tmp" n8n/sys-monitor.json
```

Se outros nós ou conexões mudaram no n8n (comparando `nodes`/`connections` do
`get_workflow_details` com o backup), atualize-os também no backup, preservando `pinData`,
`meta`, `id`, `name`, `active` e `tags` do arquivo. Nunca grave credenciais além de
`id`/`name` (que já estão no backup).

Confirme que o `jsCode` do backup é idêntico ao `code.js`:

```bash
jq -j '.nodes[] | select(.name == "Code in JavaScript") | .parameters.jsCode' n8n/sys-monitor.json | diff - n8n/code.js
```

## 6. Finalizar

Não faça commit (o usuário commita). Reporte: versão publicada, resultado do teste e
arquivos alterados (`git diff --stat n8n/`).
