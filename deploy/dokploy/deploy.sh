#!/usr/bin/env bash
set -Eeuo pipefail

project_name=Baseera
compose_name=baseera
volume_name=baseera-data
dokploy_url=${DOKPLOY_URL:-https://dokploy.limerence.sh}
ssh_host=${DOKPLOY_SSH_HOST:-root@167.233.88.12}
openrouter_api_key=${OPENROUTER_API_KEY:-}
codex_model=${CODEX_MODEL:-gpt-6.1-sol}
BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET:-}
deploy_domain=${DEPLOY_DOMAIN:-}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
compose_file=$root/deploy/dokploy/compose.yml
temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/baseera-deploy.XXXXXX")
smoke_container=
smoke_runner=
smoke_network=
smoke_volume=
smoke_runner_volume=

cleanup() {
  if [[ -n $smoke_container ]]; then
    ssh "$ssh_host" docker rm -f "$smoke_container" >/dev/null 2>&1 || true
  fi
  if [[ -n $smoke_runner ]]; then
    ssh "$ssh_host" docker rm -f "$smoke_runner" >/dev/null 2>&1 || true
  fi
  if [[ -n $smoke_network ]]; then
    ssh "$ssh_host" docker network rm "$smoke_network" >/dev/null 2>&1 || true
  fi
  if [[ -n $smoke_volume ]]; then
    ssh "$ssh_host" docker volume rm "$smoke_volume" >/dev/null 2>&1 || true
  fi
  if [[ -n $smoke_runner_volume ]]; then
    ssh "$ssh_host" docker volume rm "$smoke_runner_volume" >/dev/null 2>&1 || true
  fi
  rm -rf "$temp_dir"
}
trap cleanup EXIT

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

# Waits until a container on the host logs a line that matches the pattern.
# grep reads a process substitution, so it returns at the line: through a pipe,
# the remote shell would wait for the next write of docker logs, until the
# time limit (probe 2026-11-27: 0.18 s against 15 s). The logs end when the
# container stops, so then grep fails at once.
wait_for_log() {
  local container=$1 pattern=$2 seconds=$3
  ssh "$ssh_host" "bash -c 'grep -m1 -q -E \"$pattern\" < <(timeout $seconds docker logs --follow \"$container\" 2>&1)'"
}

for command in curl git jq node npx ssh tar; do
  command -v "$command" >/dev/null || fail "$command is required"
done

if [[ -f $root/apps/api/.env ]]; then
  if [[ -z ${DOKPLOY_API_KEY:-} ]]; then
    DOKPLOY_API_KEY=$(node --env-file="$root/apps/api/.env" \
      --print 'process.env.DOKPLOY_API_KEY ?? ""')
  fi
  if [[ -z ${BETTER_AUTH_SECRET:-} ]]; then
    BETTER_AUTH_SECRET=$(node --env-file="$root/apps/api/.env" \
      --print 'process.env.BETTER_AUTH_SECRET ?? ""')
  fi
  if [[ -z $openrouter_api_key ]]; then
    openrouter_api_key=$(node --env-file="$root/apps/api/.env" \
      --print 'process.env.OPENROUTER_API_KEY ?? ""')
  fi
fi
[[ -n ${DOKPLOY_API_KEY:-} ]] || fail "DOKPLOY_API_KEY is required"
[[ ${#BETTER_AUTH_SECRET} -ge 32 ]] \
  || fail "BETTER_AUTH_SECRET must contain at least 32 characters"
[[ -n $openrouter_api_key ]] || fail "OPENROUTER_API_KEY is required for voice transcription"
ssh "$ssh_host" docker volume inspect baseera-codex >/dev/null \
  || fail "Initialize the baseera-codex volume and sign in with ChatGPT first (see README.md)"

dokploy_url=${dokploy_url%/}
dokploy_url=${dokploy_url%/api}

run_logged() {
  local label=$1
  shift
  local log
  log=$temp_dir/$(printf '%s' "$label" | tr ' /' '__').log
  printf '→ %s\n' "$label"
  if ! "$@" >"$log" 2>&1; then
    tail -n 100 "$log" >&2
    fail "$label failed"
  fi
  printf '✓ %s\n' "$label"
}

dokploy_post() {
  local procedure=$1
  local payload=$2
  local response
  if ! response=$(curl --silent --show-error --fail-with-body \
    --request POST "$dokploy_url/api/$procedure" \
    --header "x-api-key: $DOKPLOY_API_KEY" \
    --header 'content-type: application/json' \
    --data "$payload"); then
    printf '%s\n' "$response" | jq -r '.error.json.message // .message // .' >&2 2>/dev/null || true
    return 1
  fi
  printf '%s\n' "$response"
}

dokploy_query() {
  local procedure=$1
  local payload=${2:-}
  local url=$dokploy_url/api/$procedure
  local response
  if [[ -n $payload ]]; then
    local query
    query=$(printf '%s\n' "$payload" | jq -r \
      'to_entries | map("\(.key)=\(.value | tostring | @uri)") | join("&")')
    url="$url?$query"
  fi
  if ! response=$(curl --silent --show-error --fail-with-body \
    "$url" --header "x-api-key: $DOKPLOY_API_KEY"); then
    printf '%s\n' "$response" | jq -r '.error.json.message // .message // .' >&2 2>/dev/null || true
    return 1
  fi
  printf '%s\n' "$response"
}

cd "$root"

if [[ -n ${BASEERA_IMAGE:-} ]]; then
  [[ $BASEERA_IMAGE =~ ^baseera:[[:alnum:]_.-]+$ ]] \
    || fail "BASEERA_IMAGE must be a baseera image tag"
  image=$BASEERA_IMAGE
  deployment_id=${image#baseera:}
  ssh "$ssh_host" docker image inspect "$image" >/dev/null \
    || fail "$image does not exist on $ssh_host"
  sandbox_image=$image-sandbox
  ssh "$ssh_host" docker image inspect "$sandbox_image" >/dev/null \
    || fail "$sandbox_image does not exist on $ssh_host"
  printf '✓ using remote image %s\n' "$image"
else
  run_logged "api typecheck" npx nx run api:typecheck
  run_logged "web typecheck" npx nx run web:typecheck
  run_logged "api tests" npx nx run api:test
  run_logged "web tests" npx nx run web:test

  deployment_id=$(printf '%s-%s' \
    "$(git rev-parse --short=12 HEAD)" "$(date -u +%Y%m%d%H%M%S)")
  image=baseera:$deployment_id
  sandbox_image=$image-sandbox

  printf '→ build app container on Dokploy host\n'
  build_log=$temp_dir/remote_app_build.log
  if ! tar \
    --exclude .git \
    --exclude .nx \
    --exclude .data \
    --exclude .evlog \
    --exclude .sdk-it \
    --exclude '.env*' \
    --exclude dist \
    --exclude node_modules \
    -cf - . \
    | ssh "$ssh_host" "docker build --file deploy/dokploy/Dockerfile --target app --tag '$image' -" \
      >"$build_log" 2>&1; then
    tail -n 100 "$build_log" >&2
    fail "remote app build failed"
  fi
  printf '✓ build app container on Dokploy host\n'

  printf '→ build sandbox runner on Dokploy host\n'
  build_log=$temp_dir/remote_sandbox_build.log
  if ! tar \
    --exclude .git \
    --exclude .nx \
    --exclude .data \
    --exclude .evlog \
    --exclude .sdk-it \
    --exclude '.env*' \
    --exclude dist \
    --exclude node_modules \
    -cf - . \
    | ssh "$ssh_host" "docker build --file deploy/dokploy/Dockerfile --target sandbox-runner --tag '$sandbox_image' -" \
      >"$build_log" 2>&1; then
    tail -n 100 "$build_log" >&2
    fail "remote sandbox runner build failed"
  fi
  printf '✓ build sandbox runner on Dokploy host\n'
fi

smoke_container=baseera-smoke-$deployment_id
smoke_runner=$smoke_container-runner
smoke_network=$smoke_container
smoke_volume=baseera-smoke-$deployment_id
smoke_runner_volume=$smoke_volume-runner
ssh "$ssh_host" "docker volume create '$smoke_volume'" >/dev/null
ssh "$ssh_host" "docker volume create '$smoke_runner_volume'" >/dev/null
ssh "$ssh_host" "docker network create '$smoke_network'" >/dev/null
ssh "$ssh_host" "docker run --detach --rm --privileged --name '$smoke_runner' --network '$smoke_network' --network-alias sandbox-runner --env DOCKER_TLS_CERTDIR= --volume '$smoke_volume:/data' --volume '$smoke_runner_volume:/var/lib/docker' '$sandbox_image' --tls=false" >/dev/null
# dockerd logs this line after "Daemon has completed initialization", when its
# TCP API, which the app uses, listens.
wait_for_log "$smoke_runner" 'API listen on .*:2375' 30 \
  || fail "sandbox runner smoke test failed"
printf 'BETTER_AUTH_SECRET=%s\nOPENROUTER_API_KEY=%s\nCODEX_MODEL=%s\n' \
  "$BETTER_AUTH_SECRET" "$openrouter_api_key" "$codex_model" \
  | ssh "$ssh_host" "docker run --detach --name '$smoke_container' --network '$smoke_network' --env-file /dev/stdin --env DOCKER_HOST=tcp://sandbox-runner:2375 --env WEB_ORIGIN=http://127.0.0.1 --volume '$smoke_volume:/data' --volume baseera-codex:/root/.codex '$image'" >/dev/null
# The app logs this line when its server listens (apps/api/src/index.ts).
if ! wait_for_log "$smoke_container" 'API listening on ' 30; then
  ssh "$ssh_host" docker logs --tail 100 "$smoke_container" >&2
  fail "remote app exited, or did not listen within 30 s, during smoke test"
fi
ssh "$ssh_host" "docker exec '$smoke_container' node --input-type=module --eval 'const [health, html] = await Promise.all([fetch(\"http://127.0.0.1:3001/api/health\"), fetch(\"http://127.0.0.1:3001/\")]); if (!health.ok || !(await html.text()).includes(\"<div id=\\\"root\\\"></div>\")) process.exit(1)'" >/dev/null \
  || fail "remote app smoke test failed"
ssh "$ssh_host" "docker exec '$smoke_container' node --input-type=module --eval 'const { GroupSandboxes } = await import(\"./apps/api/dist/sandbox.js\"); await using sandboxes = new GroupSandboxes({ dataDirectory: \"/data/smoke\", mountsFor: () => [] }); const conversation = { chatId: \"smoke\", userId: \"deploy\" }; const active = await sandboxes.sandboxFor(conversation)(conversation); const result = await active.sandbox.executeCommand(\"printf ok > /workspace/output/probe.txt\"); const artifact = await sandboxes.openArtifact(conversation, \"probe.txt\"); await sandboxes.remove(conversation); if (result.exitCode !== 0 || artifact?.body.toString() !== \"ok\") process.exit(1)'" >/dev/null \
  || fail "remote sandbox smoke test failed"
ssh "$ssh_host" "docker exec -i '$smoke_container' node --input-type=module" <<'JS'
import { generateText } from 'ai';
import { createParticipantDefaults } from './apps/api/dist/participant-defaults.js';
const { model } = createParticipantDefaults({ modelId: process.env.CODEX_MODEL });
const result = await generateText({
  model,
  prompt: 'Reply with exactly BASEERA_OK.',
  abortSignal: AbortSignal.timeout(120_000),
});
if (result.text.trim() !== 'BASEERA_OK') throw new Error('Codex model smoke test failed');
console.log('✓ server Codex subscription model smoke test');
JS
ssh "$ssh_host" docker rm -f "$smoke_container" >/dev/null
smoke_container=
ssh "$ssh_host" docker rm -f "$smoke_runner" >/dev/null
smoke_runner=
ssh "$ssh_host" docker network rm "$smoke_network" >/dev/null
smoke_network=
ssh "$ssh_host" docker volume rm "$smoke_volume" >/dev/null
smoke_volume=
ssh "$ssh_host" docker volume rm "$smoke_runner_volume" >/dev/null
smoke_runner_volume=
printf '✓ remote app and sandbox smoke test\n'

ssh "$ssh_host" "docker volume create '$volume_name'" >/dev/null

projects=$(dokploy_query project.all)
project_count=$(printf '%s\n' "$projects" | jq --arg name "$project_name" '[.[] | select(.name == $name)] | length')
[[ $project_count -le 1 ]] || fail "multiple Dokploy projects are named $project_name"

if [[ $project_count -eq 0 ]]; then
  created=$(dokploy_post project.create "$(jq -cn \
    --arg name "$project_name" \
    '{name:$name,description:"One-off Baseera deployment"}')")
  project=$(printf '%s\n' "$created" | jq '.project')
  environment=$(printf '%s\n' "$created" | jq '.environment')
  printf '✓ created Dokploy project %s\n' "$project_name"
else
  project=$(printf '%s\n' "$projects" | jq --arg name "$project_name" '.[] | select(.name == $name)')
  environment=$(printf '%s\n' "$project" | jq '[.environments[] | select(.isDefault == true)] | first // empty')
  [[ -n $environment ]] || fail "$project_name has no default environment"
  printf '✓ using existing Dokploy project %s\n' "$project_name"
fi

environment_id=$(printf '%s\n' "$environment" | jq -er '.environmentId')
compose=$(printf '%s\n' "$environment" | jq --arg name "$compose_name" '.compose[]? | select(.name == $name)')
compose_count=$(printf '%s\n' "$environment" | jq --arg name "$compose_name" '[.compose[]? | select(.name == $name)] | length')
[[ $compose_count -le 1 ]] || fail "multiple compose services are named $compose_name"
raw_compose=$(<"$compose_file")

if [[ $compose_count -eq 0 ]]; then
  compose=$(dokploy_post compose.create "$(jq -cn \
    --arg name "$compose_name" \
    --arg environmentId "$environment_id" \
    --arg composeFile "$raw_compose" \
    '{name:$name,description:"Baseera app",environmentId:$environmentId,composeType:"docker-compose",composeFile:$composeFile}')")
  printf '✓ created Dokploy compose service %s\n' "$compose_name"
fi

compose_id=$(printf '%s\n' "$compose" | jq -er '.composeId')
dokploy_post compose.update "$(jq -cn \
  --arg composeId "$compose_id" \
  --arg composeFile "$raw_compose" \
  '{composeId:$composeId,composeFile:$composeFile,sourceType:"raw"}')" >/dev/null

domains=$(dokploy_query domain.byComposeId "$(jq -cn --arg composeId "$compose_id" '{composeId:$composeId}')")
if [[ -z $deploy_domain ]]; then
  deploy_domain=$(printf '%s\n' "$domains" \
    | jq -r '[.[] | select(.serviceName == "app" and .path == "/")] | first | .host // empty')
  if [[ -z $deploy_domain ]]; then
    deploy_domain=$(dokploy_post domain.generateDomain '{"appName":"baseera"}' | jq -er '.')
  fi
fi
web_origin=https://$deploy_domain
compose_env=$(printf 'DEPLOY_IMAGE=%s\nSANDBOX_IMAGE=%s\nWEB_ORIGIN=%s\nOPENROUTER_API_KEY=%s\nCODEX_MODEL=%s\nBETTER_AUTH_SECRET=%s\n' \
  "$image" "$sandbox_image" "$web_origin" "$openrouter_api_key" "$codex_model" "$BETTER_AUTH_SECRET")
dokploy_post compose.saveEnvironment "$(jq -cn \
  --arg composeId "$compose_id" \
  --arg env "$compose_env" \
  '{composeId:$composeId,env:$env}')" >/dev/null

domain=$(printf '%s\n' "$domains" | jq --arg host "$deploy_domain" '[.[] | select(.host == $host and .path == "/")] | first // empty')
domain_payload=$(jq -cn \
  --arg host "$deploy_domain" \
  --arg composeId "$compose_id" \
  '{host:$host,path:"/",port:3001,https:true,certificateType:"letsencrypt",composeId:$composeId,serviceName:"app",domainType:"compose"}')
if [[ -z $domain ]]; then
  dokploy_post domain.create "$domain_payload" >/dev/null
else
  domain_id=$(printf '%s\n' "$domain" | jq -er '.domainId')
  dokploy_post domain.update "$(printf '%s\n' "$domain_payload" | jq --arg domainId "$domain_id" '. + {domainId:$domainId} | del(.composeId)')" >/dev/null
fi

title="Baseera $deployment_id"
dokploy_post compose.deploy "$(jq -cn \
  --arg composeId "$compose_id" \
  --arg title "$title" \
  '{composeId:$composeId,title:$title,description:"One-off verified deployment"}')" >/dev/null
printf '→ deployment queued\n'

status=
for _ in {1..90}; do
  deployments=$(dokploy_query deployment.allByCompose "$(jq -cn --arg composeId "$compose_id" '{composeId:$composeId}')")
  status=$(printf '%s\n' "$deployments" | jq -r --arg title "$title" '[.[] | select(.title == $title)] | first | .status // empty')
  case $status in
    done) break ;;
    error | cancelled)
      error_message=$(printf '%s\n' "$deployments" | jq -r --arg title "$title" '[.[] | select(.title == $title)] | first | .errorMessage // "deployment failed"')
      fail "$error_message"
      ;;
  esac
  sleep 5
done
[[ $status == "done" ]] || fail "Dokploy deployment did not finish within 7.5 minutes"

for _ in {1..60}; do
  health=$(curl --silent --show-error --fail "$web_origin/api/health" 2>/dev/null || true)
  if [[ $(printf '%s\n' "$health" | jq -r '.status // empty' 2>/dev/null) == ok ]]; then
    printf '✓ deployed and healthy: %s\n' "$web_origin"
    exit 0
  fi
  sleep 5
done

fail "deployment finished but $web_origin/api/health never became healthy"
