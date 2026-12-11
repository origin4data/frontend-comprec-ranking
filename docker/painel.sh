#!/usr/bin/env bash
# Stack do painel de TV (origin4data/ranking-comprec) na VPS da Comprec: cria ou atualiza pela API do Portainer e
# garante o webhook de SERVICO, que pede a imagem da tag de novo e troca o container. Versionado em docker/painel.sh;
# na VPS fica em /opt/comprec/bin/painel.sh (README, secao Deploy). Rodar como wallacy:
#
#   bash painel.sh implantar < docker/stack.yml   cria ou atualiza a stack e garante o webhook
#   bash painel.sh webhook                        escreve a URL do webhook, so para o "gh secret set" (nunca a tela)
#   bash painel.sh estado                         stack, imagem, tarefas, webhook, basic auth e chave (sem os
#                                                 valores) e o commit que a VPS serve
#
# Variaveis da stack, sem nenhum valor passar pela linha de comando (ps) nem pela tela:
# - RANKING_API_KEY: copiada da RANKING_PUBLIC_KEY da stack do backend (comprec_hub_app), que e quem a confere.
# - BASIC_AUTH_USER e BASIC_AUTH_PASSWORD: de /opt/comprec/secrets/ranking.env (600), as mesmas que a TV guardou.
#   Sem o arquivo, o painel fica aberto para quem tiver a URL.
# A URL do webhook fica em /opt/comprec/secrets/webhook-ranking.url (600): o token e o segredo.
set -euo pipefail
umask 077

API=http://127.0.0.1:9000/api
S=/opt/comprec/secrets
PUBLICO=https://painel.comprec.com.br
JQ_IMAGEM=ghcr.io/jqlang/jq:1.7.1
STACK=comprec_ranking
SERVICO="${STACK}_painel"
DOMINIO=ranking.comprec.com.br
BACKEND=comprec_hub_app
ARQUIVO_WEBHOOK="$S/webhook-ranking.url"
ARQUIVO_AUTH="$S/ranking.env"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

jq_() { docker run --rm -i "$JQ_IMAGEM" "$@"; }

chave_do_backend() {
  docker service inspect "$BACKEND" --format '{{range .Spec.TaskTemplate.ContainerSpec.Env}}{{println .}}{{end}}' \
    | sed -n 's/^RANKING_PUBLIC_KEY=/RANKING_API_KEY=/p'
}

variaveis() {
  {
    if [ -s "$ARQUIVO_AUTH" ]; then
      tr -d '\r' < "$ARQUIVO_AUTH"
    else
      echo "AVISO: $ARQUIVO_AUTH ausente; o painel vai ficar aberto para quem tiver a URL" >&2
    fi
    chave_do_backend
  } | jq_ -R -s '
    [ split("\n")[]
      | select(test("^(BASIC_AUTH_USER|BASIC_AUTH_PASSWORD|RANKING_API_KEY)=."))
      | capture("^(?<name>[A-Z_]+)=(?<value>.*)$") ]
    + [ {name: "RANKING_API_URL", value: "https://api.comprec.com.br/api/public/ranking"},
        {name: "TRAEFIK_NETWORK", value: "network_swarm_public"},
        {name: "CERT_RESOLVER", value: "letsencryptresolver"} ]'
}

login() {
  J=$(printf '{"username":"admin","password":"%s"}' "$(cat "$S/portainer_admin.txt")" \
    | curl -s -X POST "$API/auth" -H 'Content-Type: application/json' --data @- \
    | sed -n 's/.*"jwt":"\([^"]*\)".*/\1/p')
  [ -n "$J" ] || { echo "login no Portainer falhou"; exit 1; }
  curl -s "$API/stacks" -H "Authorization: Bearer $J" > "$TMP/stacks.json"
  EP=$(jq_ -r '.[] | select(.Name == "comprec_hub") | .EndpointId' < "$TMP/stacks.json")
  [ -n "$EP" ] || { echo "stack comprec_hub nao encontrada (para descobrir o endpoint)"; exit 1; }
}

api() { curl -s -H "Authorization: Bearer $J" "$@"; }

id_da_stack() { jq_ -r --arg n "$STACK" '.[] | select(.Name == $n) | .Id' < "$TMP/stacks.json"; }

id_do_servico() {
  api -G "$API/endpoints/$EP/docker/services" --data-urlencode "filters={\"name\":[\"$SERVICO\"]}" \
    | jq_ -r --arg n "$SERVICO" '.[] | select(.Spec.Name == $n) | .ID'
}

implantar() {
  cat > "$TMP/stack.yml"
  grep -q 'origin4data/ranking-comprec' "$TMP/stack.yml" \
    || { echo "o arquivo da stack nao veio pela entrada padrao (use: painel.sh implantar < docker/stack.yml)"; exit 1; }
  login
  variaveis > "$TMP/env.json"
  jq_ -e 'any(.[]; .name == "RANKING_API_KEY")' < "$TMP/env.json" > /dev/null \
    || echo "AVISO: o backend nao tem RANKING_PUBLIC_KEY; o painel vai chamar a API sem chave" >&2
  ID=$(id_da_stack)
  if [ -z "$ID" ]; then
    SWARM=$(api "$API/endpoints/$EP/docker/swarm" | jq_ -r '.ID')
    [ -n "$SWARM" ] && [ "$SWARM" != null ] || { echo "nao achei o id do Swarm no endpoint $EP"; exit 1; }
    jq_ -n --arg nome "$STACK" --arg swarm "$SWARM" --rawfile arquivo /dev/stdin \
      '{Name: $nome, SwarmID: $swarm, StackFileContent: $arquivo}' < "$TMP/stack.yml" > "$TMP/corpo.json"
    cat "$TMP/corpo.json" "$TMP/env.json" | jq_ -s '.[0] + {Env: .[1]}' > "$TMP/payload.json"
    codigo=$(api -o "$TMP/resposta.json" -w '%{http_code}' -X POST \
      "$API/stacks/create/swarm/string?endpointId=$EP" -H 'Content-Type: application/json' --data @"$TMP/payload.json")
    acao="criada"
  else
    jq_ -n --rawfile arquivo /dev/stdin '{StackFileContent: $arquivo, Prune: false, PullImage: true}' \
      < "$TMP/stack.yml" > "$TMP/corpo.json"
    cat "$TMP/corpo.json" "$TMP/env.json" | jq_ -s '.[0] + {Env: .[1]}' > "$TMP/payload.json"
    codigo=$(api -o "$TMP/resposta.json" -w '%{http_code}' -X PUT \
      "$API/stacks/$ID?endpointId=$EP" -H 'Content-Type: application/json' --data @"$TMP/payload.json")
    acao="atualizada"
  fi
  [ "$codigo" = 200 ] || { echo "Portainer recusou (HTTP $codigo): $(head -c 300 "$TMP/resposta.json")"; exit 1; }
  echo "stack $STACK $acao"

  SVC=""
  for _ in $(seq 1 30); do
    SVC=$(id_do_servico)
    [ -n "$SVC" ] && break
    sleep 2
  done
  [ -n "$SVC" ] || { echo "servico $SERVICO nao apareceu no Swarm"; exit 1; }

  TOKEN=$(api -G "$API/webhooks" --data-urlencode "filters={\"ResourceID\":\"$SVC\",\"EndpointID\":$EP}" \
    | jq_ -r '.[0].Token // empty')
  if [ -z "$TOKEN" ]; then
    TOKEN=$(api -X POST "$API/webhooks" -H 'Content-Type: application/json' \
      --data "{\"ResourceID\":\"$SVC\",\"EndpointID\":$EP,\"WebhookType\":1,\"RegistryID\":0}" \
      | jq_ -r '.Token // empty')
    [ -n "$TOKEN" ] || { echo "nao consegui criar o webhook do servico $SERVICO"; exit 1; }
    echo "webhook de servico criado"
  else
    echo "webhook de servico ja existia"
  fi
  printf '%s/api/webhooks/%s' "$PUBLICO" "$TOKEN" > "$ARQUIVO_WEBHOOK"
  echo "URL do webhook gravada em $ARQUIVO_WEBHOOK (para o secret: README, secao Deploy)"
  aguardar
}

aguardar() {
  local estado_update replicas
  for _ in $(seq 1 30); do
    estado_update=$(docker service inspect "$SERVICO" --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}')
    replicas=$(docker service ls --filter "name=$SERVICO" --format '{{.Replicas}}')
    case "$estado_update" in
      updating|rollback_started) ;;
      *) [ "$replicas" = "1/1" ] && break ;;
    esac
    sleep 5
  done
  echo "servico $SERVICO: replicas ${replicas:-?}, update ${estado_update:-sem update (criado agora)}"
  docker service ps "$SERVICO" --format '  {{.Name}} {{.CurrentState}} {{.Error}}' | head -3
  case "$estado_update" in
    rollback_*|paused) echo "ATENCAO: o update nao foi aplicado; ver docker service ps $SERVICO --no-trunc"; exit 1 ;;
  esac
}

webhook() {
  [ -s "$ARQUIVO_WEBHOOK" ] || { echo "sem webhook: rode painel.sh implantar antes" >&2; exit 1; }
  cat "$ARQUIVO_WEBHOOK"
}

estado() {
  echo "== $STACK ($DOMINIO)"
  if docker service inspect "$SERVICO" >/dev/null 2>&1; then
    docker service inspect "$SERVICO" --format '   imagem: {{.Spec.TaskTemplate.ContainerSpec.Image}}'
    docker service ps "$SERVICO" --format '   {{.Name}} {{.CurrentState}} {{.Error}}' | head -3
  else
    echo "   servico ainda nao existe"
  fi
  [ -s "$ARQUIVO_WEBHOOK" ] && echo "   webhook: gravado" || echo "   webhook: ausente"
  if [ -s "$ARQUIVO_AUTH" ]; then
    echo "   basic auth da TV: $(grep -c -E '^(BASIC_AUTH_USER|BASIC_AUTH_PASSWORD)=.' "$ARQUIVO_AUTH") de 2 variaveis"
  else
    echo "   basic auth da TV: ausente (painel aberto)"
  fi
  [ -n "$(chave_do_backend | cut -d= -f2-)" ] && echo "   chave da API no backend: presente" \
    || echo "   chave da API no backend: ausente"
  commit=$(curl -sk -m 10 --resolve "$DOMINIO:443:127.0.0.1" "https://$DOMINIO/api/versao" 2>/dev/null \
    | sed -n 's/.*"commit":"\([^"]*\)".*/\1/p')
  echo "   commit servido pela VPS: ${commit:-nenhum}"
  echo "   DNS de $DOMINIO: $(getent hosts "$DOMINIO" | awk '{print $1}' | head -1)"
}

case "${1:-}" in
  implantar) implantar ;;
  webhook) webhook ;;
  estado) estado ;;
  *) sed -n '2,15p' "$0"; exit 1 ;;
esac
