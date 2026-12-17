#!/usr/bin/env bash
# Sets up the Edgegap side of a game that uses this SDK, through the Edgegap API (no dashboard needed):
#   registry -> short-lived credentials -> docker push -> app + version -> matchmaker and/or server browser
#   (create from a committed config, start, print URL + token).
#
#   export EDGEGAP_API_TOKEN="token <your API token>"     # dashboard: User Settings > Tokens
#   ./scripts/edgegap-setup.sh --app my-game --image my-game-server:local
#   ./scripts/edgegap-setup.sh --app my-game --tag 20261217-1200 --only matchmaker   # version pushed by Tools > Edgegap
#
# Options:
#   --app <name>             Edgegap application, default: my-game
#   --image <local image>    push it and create the app version (omit to skip the push)
#   --tag <tag>              image tag and version name, default: UTC YYYYMMDD-HHMM
#   --name <name>            matchmaker instance name, default: the app name (reused when it exists)
#   --port <port>            game port (UDP), default: 7777
#   --cpu <units> --memory <MB>   default: 1024 / 2048
#   --mm-config <file>       default: HostProject/matchmaker-config.json
#   --server-browser         also create a server browser (<name>-sb) from --sb-config
#   --sb-config <file>       default: HostProject/server-browser-config.json
#   --only registry|matchmaker|server-browser
#   --delete                 stop and delete the matchmaker (and the server browser with --server-browser)
# Needs curl and jq. URLs and tokens are printed only, never written to files.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP="${EDGEGAP_APP:-my-game}"; IMAGE=""; TAG="${EDGEGAP_TAG:-$(date -u +%Y%m%d-%H%M)}"; NAME=""
PORT=7777; CPU=1024; MEMORY=2048; ONLY=all; DELETE=0; SB=0
MM_CONFIG="$REPO/HostProject/matchmaker-config.json"; SB_CONFIG="$REPO/HostProject/server-browser-config.json"
MM_VERSION=3.3.3; SB_VERSION=1.3.1
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="$2"; shift 2;; --image) IMAGE="$2"; shift 2;; --tag) TAG="$2"; shift 2;; --name) NAME="$2"; shift 2;;
    --port) PORT="$2"; shift 2;; --cpu) CPU="$2"; shift 2;; --memory) MEMORY="$2"; shift 2;;
    --mm-config) MM_CONFIG="$2"; shift 2;; --sb-config) SB_CONFIG="$2"; shift 2;;
    --server-browser) SB=1; shift;; --only) ONLY="$2"; shift 2;; --delete) DELETE=1; shift;;
    -h|--help) sed -n '2,24p' "$0"; exit 0;;
    *) echo "Unknown option $1" >&2; exit 1;;
  esac
done
NAME="${NAME:-$APP}"
if [ "$ONLY" = server-browser ]; then SB=1; fi
: "${EDGEGAP_API_TOKEN:?Set EDGEGAP_API_TOKEN (dashboard: User Settings > Tokens).}"
AUTH="$EDGEGAP_API_TOKEN"; case "$AUTH" in token\ *|Bearer\ *) ;; *) AUTH="token $AUTH";; esac
API="${EDGEGAP_API_URL:-https://api.edgegap.com}"
command -v jq >/dev/null || { echo "jq is required (https://jqlang.github.io/jq/)" >&2; exit 1; }

# call METHOD PATH [JSON]: sets CODE and BODY; fails on >= 400 unless the status is in $OK
call() {
  local method="$1" path="$2" body="${3:-}" out
  if [ -n "$body" ]; then
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -H 'content-type: application/json' -d "$body" -w '\n%{http_code}')"
  else
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -w '\n%{http_code}')"
  fi
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  if [ "$CODE" -ge 400 ] && [[ " ${OK:-} " != *" $CODE "* ]]; then echo "$method $path -> $CODE ${BODY:0:400}" >&2; exit 1; fi
}

registry() {
  call POST /v3/container-registry
  local host project; host="$(jq -r '.registry_host // "registry.edgegap.com"' <<<"$BODY")"; project="$(jq -r .project <<<"$BODY")"
  echo "Registry: $host/$project"
  OK=409 call POST /v1/app "$(jq -n --arg n "$APP" '{name:$n,is_active:true,image:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="}')"
  echo "App: $APP"
  if [ -z "$IMAGE" ]; then echo "No --image: registry and app are ready (push from Tools > Edgegap > Build and Push, or run again with --image)."; return; fi
  call POST /v3/container-registry/short-lived-credentials '{"label":"edgegap-setup"}'
  local cid cuser csecret remote="$host/$project/$APP:$TAG"
  cid="$(jq -r .id <<<"$BODY")"; cuser="$(jq -r .username <<<"$BODY")"; csecret="$(jq -r .secret <<<"$BODY")"
  cleanup() { OK=404 call DELETE "/v3/container-registry/short-lived-credentials/$cid" || true; docker logout "$host" >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  docker tag "$IMAGE" "$remote"
  for i in 1 2 3 4; do # new credentials can take a few seconds to be accepted
    printf '%s' "$csecret" | docker login "$host" --username "$cuser" --password-stdin
    docker push "$remote" && break
    [ "$i" = 4 ] && { echo "docker push failed" >&2; exit 1; }
    sleep 5
  done
  cleanup; trap - EXIT
  OK=404 call PATCH "/v1/app/$APP/version/$TAG" "$(jq -n --arg t "$TAG" --arg i "$project/$APP" '{docker_tag:$t,docker_image:$i}')"
  if [ "$CODE" = 404 ]; then
    call POST "/v1/app/$APP/version" "$(jq -n --arg t "$TAG" --arg h "$host" --arg i "$project/$APP" \
      --argjson p "$PORT" --argjson c "$CPU" --argjson m "$MEMORY" \
      '{name:$t,is_active:true,docker_repository:$h,registry_profile:"Edgegap",docker_image:$i,docker_tag:$t,
        req_cpu:$c,req_memory:$m,req_video:0,max_duration:60,termination_grace_period_seconds:5,
        ports:[{port:$p,protocol:"UDP",to_check:false,tls_upgrade:false,name:"gameport"}]}')"
  fi
  echo "Version: $APP/$TAG (gameport $PORT/UDP)"
}

# instance KIND NAME CONFIG_JSON SERVICE_VERSION: finds by name (or creates), starts, waits for /access; sets ACCESS
instance() {
  local kind="$1" name="$2" config="$3" version="$4" base="/v3/managed-services/$1/instances" inst id
  call GET "$base?limit=100"
  inst="$(jq -c --arg n "$name" '[.data[]|select(.name==$n)][0] // empty' <<<"$BODY")"
  if [ "$DELETE" = 1 ]; then
    [ -z "$inst" ] && { echo "$kind '$name' not found"; return; }
    id="$(jq -r .id <<<"$inst")"
    if [ "$(jq -r .status <<<"$inst")" != stopped ]; then
      OK=409 call POST "$base/$id/stop"
      for _ in $(seq 60); do call GET "$base/$id"; [ "$(jq -r .status <<<"$BODY")" = stopped ] && break; sleep 5; done
    fi
    call DELETE "$base/$id"; echo "$kind '$name' deleted"; return
  fi
  if [ -z "$inst" ]; then
    call POST "$base" "$(jq -n --arg n "$name" --argjson c "$config" --arg v "$version" \
      '{name:$n,description:"Edgegap SDK for Unreal Engine",config:$c,tier:"free",location:null,service_version:$v}')"
    inst="$BODY"; echo "$kind '$name' created"
  else echo "$kind '$name' reused (update its config with PATCH, or delete it with --delete)"; fi
  id="$(jq -r .id <<<"$inst")"; INST_ID="$id"
  if [ "$(jq -r .status <<<"$inst")" != running ]; then OK=409 call POST "$base/$id/start"; fi
  ACCESS=""
  for _ in $(seq 60); do
    OK="404 409" call GET "$base/$id/access"
    if [ "$CODE" = 200 ] && [ -n "$(jq -r '.url // empty' <<<"$BODY")" ]; then ACCESS="$BODY"; break; fi
    sleep 5
  done
  if [ -z "$ACCESS" ]; then echo "$kind '$name' did not start in time." >&2; exit 1; fi
}

matchmaker() {
  local config
  config="$(jq --arg a "$APP" --arg v "$TAG" 'del(.version)|.profiles|=map_values(.application.name=$a|.application.version=$v)' "$MM_CONFIG")"
  instance matchmaking "$NAME" "$config" "$MM_VERSION"
  if [ "$DELETE" = 1 ]; then return; fi
  echo
  echo "Matchmaker URL:   $(jq -r .url <<<"$ACCESS")"
  echo "Matchmaker token: $(jq -r .token <<<"$ACCESS")"
  echo "Put them in Project Settings > Plugins > Edgegap (Matchmaker Url / Token), or EDGEGAP_MM_URL / EDGEGAP_MM_TOKEN."
  echo "Profiles as nodes: python generator/generate.py --service matchmaker --spec $(jq -r .url <<<"$ACCESS") --out Plugin/EdgegapSDK/Source"
  echo "Free-tier instances stop after 3 hours; run this script again to start it again."
}

server_browser() {
  instance server-browser "$NAME-sb" "$(jq -c . "$SB_CONFIG")" "$SB_VERSION"
  if [ "$DELETE" = 1 ]; then return; fi
  echo
  echo "Server browser URL:          $(jq -r .url <<<"$ACCESS")"
  echo "Server browser client token: $(jq -r .client_token <<<"$ACCESS")"
  echo "Server browser server token: $(jq -r .server_token <<<"$ACCESS")"
  echo "Clients: Project Settings > Plugins > Edgegap (Server Browser Url / Client Token). Servers: EDGEGAP_SB_SERVER_TOKEN on the app version."
  echo "Typed calls: curl -H \"authorization: \$EDGEGAP_API_TOKEN\" $API/v3/managed-services/server-browser/instances/$INST_ID/openapi -o server-browser.json"
  echo "             python generator/generate.py --service serverbrowser --spec server-browser.json --out Plugin/EdgegapSDK/Source"
}

case "$ONLY" in
  registry) registry;;
  matchmaker) matchmaker;;
  server-browser) server_browser;;
  all)
    if [ "$DELETE" = 0 ]; then registry; fi
    matchmaker
    if [ "$SB" = 1 ]; then server_browser; fi
    ;;
  *) echo "--only takes registry, matchmaker or server-browser" >&2; exit 1;;
esac
