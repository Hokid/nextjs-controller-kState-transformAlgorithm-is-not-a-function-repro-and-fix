#!/usr/bin/env bash
# One-command reproduction of the Node 22 TransformStream kState regression
# against a self-contained minimum Next.js 15 app that lives in ./nextjs-app/.
#
# Usage (from anywhere):
#   ./run.sh                         # both envs with the broken Node version
#   ./run.sh local | docker | both   # pick env
#   ./run.sh --with-fix              # same envs but on the candidate-fix Node
#   ./run.sh --with-fix local        # can be combined with a mode arg
#
# --with-fix swaps:
#   NODE_VERSION  22.22.2       →  24.15.0        (host run via nvm)
#   NODE_IMAGE    node:jod-alpine → node:24-alpine (docker run)
# Use it to verify a Node upgrade actually kills the bug: both rows of the
# results table should go from ~94% hit rate to 0.
#
# Environment knobs (override either stack):
#   NODE_VERSION=22.22.2         # nvm version for the host run
#   NODE_IMAGE=node:jod-alpine   # base image for the docker run
#   NODE_VERSION_FIX=24.15.0     # what --with-fix uses for the host run
#   NODE_IMAGE_FIX=node:24-alpine# what --with-fix uses for the docker run
#   PORT_LOCAL=3001              # port for the host-run server
#   PORT_DOCKER=3002             # port for the docker-run server
#   SLUG=example-1               # path segment used in the dynamic route
#
# Exit 0 if the TransformStream kState error was reproduced in ANY env;
# 1 if not reproduced anywhere (bug is a race — rerun).

set -uo pipefail

# Resolve directories regardless of where the script is invoked from.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/nextjs-app"

# --- argument parsing (mode + flags can be in any order) ---------------------
WITH_FIX=0
MODE=""
for arg in "$@"; do
  case "$arg" in
    --with-fix) WITH_FIX=1 ;;
    local|docker|both) MODE="$arg" ;;
    -h|--help)
      sed -n '2,30p' "$0"
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$arg" >&2
      exit 2
      ;;
  esac
done
MODE="${MODE:-both}"

if [[ $WITH_FIX -eq 1 ]]; then
  NODE_VERSION="${NODE_VERSION_FIX:-24.15.0}"
  NODE_IMAGE="${NODE_IMAGE_FIX:-node:24-alpine}"
else
  NODE_VERSION="${NODE_VERSION:-22.22.2}"
  NODE_IMAGE="${NODE_IMAGE:-node:jod-alpine}"
fi

PORT_LOCAL="${PORT_LOCAL:-3001}"
PORT_DOCKER="${PORT_DOCKER:-3002}"
SLUG="${SLUG:-example-1}"

NEEDLE='transformAlgorithm is not a function'
LOCAL_LOG="$SCRIPT_DIR/local.log"
DOCKER_LOG="$SCRIPT_DIR/docker.log"

# -1 sentinel = env not exercised. 0+ = real hit count.
LOCAL_HITS=-1
DOCKER_HITS=-1
LOCAL_ATTEMPTS=0
DOCKER_ATTEMPTS=0

log() { printf '[repro] %s\n' "$*" >&2; }

# -----------------------------------------------------------------------------
# Abort load: 3 rounds × 800 mid-body RST aborts at concurrency 50.
# Stdout is only the total number of requests that reached response headers.
# Round-by-round status goes to stderr for visibility.
# -----------------------------------------------------------------------------
run_abort_load() {
  local base="$1"
  local total=0
  for round in 1 2 3; do
    local out
    out="$(node "$SCRIPT_DIR/abort-client.mjs" "$base/example/$SLUG" 800 50 2>/dev/null || true)"
    printf '  round %s: %s\n' "$round" "$out" >&2
    local hdr
    hdr="$(printf '%s' "$out" | sed -n 's/.*"hdr":\([0-9]*\).*/\1/p')"
    total=$(( total + ${hdr:-0} ))
  done
  printf '%s\n' "$total"
}

# -----------------------------------------------------------------------------
# 1. Make sure the mini app has been installed + built.
#    Called from both run_local and run_docker-not-strictly (docker builds its
#    own copy, but pre-installing on the host is cheap and speeds iteration).
# -----------------------------------------------------------------------------
ensure_app_built() {
  cd "$APP_DIR" || return 2

  # We key the build on the active Node version so --with-fix rebuilds
  # cleanly against the new Node (Next.js's build output can be sensitive
  # to the Node that ran the build).
  local stamp_file=".next/.built-for-node"
  local current
  current="$(node --version 2>/dev/null || echo none)"

  if [[ ! -d node_modules ]]; then
    log "  installing nextjs-app dependencies (first run)"
    npm install --no-audit --no-fund >/dev/null || { log "FAIL: npm install"; return 2; }
  fi

  if [[ ! -f .next/standalone/server.js ]] || [[ "$(cat "$stamp_file" 2>/dev/null || true)" != "$current" ]]; then
    log "  building nextjs-app (next build) for $current"
    rm -rf .next
    npm run build >/dev/null || { log "FAIL: next build"; return 2; }
    mkdir -p "$(dirname "$stamp_file")"
    printf '%s\n' "$current" > "$stamp_file"
  else
    log "  reusing existing .next/standalone (built for $current)"
  fi
}

# -----------------------------------------------------------------------------
# 2. Host run — uses nvm to select NODE_VERSION, then starts the standalone
#    server on PORT_LOCAL. Serves as a glibc control on Ubuntu/macOS hosts.
# -----------------------------------------------------------------------------
run_local() {
  log "=== local: host Node (nvm use $NODE_VERSION) ==="

  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then
    log "  nvm not found at $NVM_DIR — skipping local run"
    return 0
  fi
  # shellcheck disable=SC1091
  source "$NVM_DIR/nvm.sh"
  # Auto-install the requested version if nvm doesn't already have it —
  # avoids "N/A: version not found" when --with-fix asks for a new Node.
  if ! nvm use "$NODE_VERSION" >/dev/null 2>&1; then
    log "  $NODE_VERSION not installed in nvm — running nvm install"
    nvm install "$NODE_VERSION" >/dev/null \
      || { log "FAIL: nvm install $NODE_VERSION"; return 2; }
    nvm use "$NODE_VERSION" >/dev/null \
      || { log "FAIL: nvm use $NODE_VERSION"; return 2; }
  fi
  log "  node $(node --version)  (expected v$NODE_VERSION)"

  ensure_app_built || return $?

  : > "$LOCAL_LOG"
  log "  starting standalone server on :$PORT_LOCAL"
  cd "$APP_DIR" || return 2
  PORT="$PORT_LOCAL" HOSTNAME=127.0.0.1 \
    node .next/standalone/server.js > "$LOCAL_LOG" 2>&1 &
  local pid=$!

  for i in $(seq 1 40); do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT_LOCAL/"; then
      log "  server up after ${i}s"
      break
    fi
    sleep 1
    kill -0 "$pid" 2>/dev/null \
      || { log "FAIL: server died during startup"; tail -40 "$LOCAL_LOG"; return 3; }
  done

  # No fetch cache to warm (no upstream APIs), but we still pre-hit to give
  # Next.js a chance to compile any lazy modules before the abort storm.
  curl -s -o /dev/null --max-time 10 "http://127.0.0.1:$PORT_LOCAL/example/$SLUG" || true

  log "  firing abort load (3 × 800 @ conc 50)"
  LOCAL_ATTEMPTS="$(run_abort_load "http://127.0.0.1:$PORT_LOCAL")"

  # Errors fire in process.nextTick — give a few seconds for queued ticks.
  sleep 3

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  LOCAL_HITS="$(grep -c "$NEEDLE" "$LOCAL_LOG" || true)"
  log "  local: $LOCAL_HITS hit(s) across $LOCAL_ATTEMPTS requests that reached headers"
}

# -----------------------------------------------------------------------------
# 3. Docker run — builds a node:jod-alpine image from Dockerfile with
#    nextjs-app/ as the build context, then runs the same abort load.
#    This mirrors the production runtime where the bug was originally seen.
# -----------------------------------------------------------------------------
run_docker() {
  log "=== docker: $NODE_IMAGE ==="

  if ! command -v docker >/dev/null; then
    log "  docker not available — skipping"
    return 0
  fi

  # Sanitize the image ref into a docker tag (replace : and /).
  local tag
  tag="$(printf '%s' "$NODE_IMAGE" | tr ':/' '--')"
  local image="transformstream-repro:$tag"
  local name="transformstream-repro-$$"

  log "  building image $image from $NODE_IMAGE (first build is slow; reuse is fast)"
  docker build --quiet \
    --build-arg "NODE_IMAGE=$NODE_IMAGE" \
    -f "$SCRIPT_DIR/Dockerfile" \
    -t "$image" \
    "$APP_DIR" \
    || { log "FAIL: docker build"; return 2; }

  log "  starting container on :$PORT_DOCKER"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --rm --name "$name" \
    -p "$PORT_DOCKER:3000" \
    "$image" >/dev/null

  # Ensure the container is torn down regardless of how this function exits.
  trap 'docker rm -f "'"$name"'" >/dev/null 2>&1 || true' RETURN

  for i in $(seq 1 60); do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT_DOCKER/"; then
      log "  container up after ${i}s"
      break
    fi
    sleep 1
    docker ps --filter "name=$name" --format '{{.Names}}' | grep -q "$name" \
      || { log "FAIL: container exited"; docker logs "$name" 2>&1 | tail -40; return 3; }
  done

  curl -s -o /dev/null --max-time 10 "http://127.0.0.1:$PORT_DOCKER/example/$SLUG" || true

  log "  firing abort load (3 × 800 @ conc 50)"
  DOCKER_ATTEMPTS="$(run_abort_load "http://127.0.0.1:$PORT_DOCKER")"

  sleep 3
  docker logs "$name" > "$DOCKER_LOG" 2>&1 || true

  DOCKER_HITS="$(grep -c "$NEEDLE" "$DOCKER_LOG" || true)"
  log "  docker: $DOCKER_HITS hit(s) across $DOCKER_ATTEMPTS requests that reached headers"
}

# -----------------------------------------------------------------------------
# 4. Driver
# -----------------------------------------------------------------------------
case "$MODE" in
  local)  run_local ;;
  docker) run_docker ;;
  both)   run_local; run_docker ;;
  *) printf 'usage: %s [local|docker|both]\n' "$0" >&2; exit 2 ;;
esac

echo
echo '=============================================================='
echo 'TransformStream kState reproduction — results'
echo '=============================================================='
if [[ $WITH_FIX -eq 1 ]]; then
  echo "Mode: --with-fix (candidate fix stack)"
else
  echo "Mode: baseline (known-broken stack)"
fi
printf '%-32s %-12s %-18s %s\n' 'Environment' 'Node' 'libc / image' 'Hits / Attempts'
printf '%-32s %-12s %-18s %s\n' '--------------------------------' '------------' '------------------' '-----------------'
if [[ $LOCAL_HITS -ge 0 ]]; then
  printf '%-32s %-12s %-18s %d / %d\n' 'Host (nvm)'                  "v$NODE_VERSION" 'glibc' "$LOCAL_HITS"  "$LOCAL_ATTEMPTS"
fi
if [[ $DOCKER_HITS -ge 0 ]]; then
  printf '%-32s %-12s %-18s %d / %d\n' 'Docker'                      "v$NODE_VERSION" "$NODE_IMAGE"      "$DOCKER_HITS" "$DOCKER_ATTEMPTS"
fi
echo

any_hits=0
[[ $LOCAL_HITS  -gt 0 ]] && any_hits=1
[[ $DOCKER_HITS -gt 0 ]] && any_hits=1

if [[ $WITH_FIX -eq 1 ]]; then
  # Under --with-fix the happy outcome is zero hits — exit 0 means the
  # candidate Node actually fixes the bug; exit 1 means the bug still fires.
  if [[ $any_hits -eq 0 ]]; then
    log "FIX VERIFIED — 0 hits across all exercised envs on v$NODE_VERSION"
    exit 0
  else
    log "FIX FAILED — bug still reproduces on v$NODE_VERSION; see logs"
    exit 1
  fi
else
  # Baseline mode: we expect the bug to fire.
  if [[ $any_hits -eq 1 ]]; then
    log "REPRODUCED — see $LOCAL_LOG and/or $DOCKER_LOG for full stack traces"
    exit 0
  fi
  log "NOT reproduced in this run (bug is a race — try rerunning)"
  exit 1
fi
