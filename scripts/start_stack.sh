#!/bin/bash
# Bring up the observer stack in a detached tmux session. Idempotent: if the session
# already exists, it does nothing. Each window runs under supervise.sh, so a crashed
# service is restarted automatically without affecting the rest of the stack.
# Invoked by the launchd agent at login/reboot, and usable by hand:
#   bash scripts/start_stack.sh
#
# Entry points live under ob_code/ and are launched as `python -m ob_code.run_*`.
# Paths default to this repo + tools on PATH; override with OBSERVER_DIR / OBSERVER_PY /
# OBSERVER_NATS / OBSERVER_TMUX if needed (legacy absolute Mac paths kept as fallbacks).
set -u

SESSION="observer"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="${OBSERVER_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# Prefer an explicit override, then a known Mac mlx env, then python3 on PATH.
if [ -n "${OBSERVER_PY:-}" ]; then
  PY="$OBSERVER_PY"
elif [ -x "/Users/caribou/miniforge3/envs/mlx-env/bin/python3" ]; then
  PY="/Users/caribou/miniforge3/envs/mlx-env/bin/python3"
else
  PY="$(command -v python3)"
fi
if [ -n "${OBSERVER_NATS:-}" ]; then
  NATS="$OBSERVER_NATS"
elif [ -x "/opt/homebrew/bin/nats-server" ]; then
  NATS="/opt/homebrew/bin/nats-server"
else
  NATS="$(command -v nats-server)"
fi
if [ -n "${OBSERVER_TMUX:-}" ]; then
  TMUX="$OBSERVER_TMUX"
elif [ -x "/opt/homebrew/bin/tmux" ]; then
  TMUX="/opt/homebrew/bin/tmux"
else
  TMUX="$(command -v tmux)"
fi
SUP="bash $DIR/scripts/supervise.sh"

# cofiswarm orchestration backend (dispatch + the four mode responders that fan out
# to the live model servers). Ports: dispatch 8010; flat 8025 (8021 is held by a stale
# launchd socket), pipeline 8022, cascade 8023, router 8024.
COFI="/Users/caribou/cofiswarm/repos"
VARLIB="$HOME/.cofiswarm"
SWARM_CONFIG="/Users/caribou/cofiswarmdev/swarm-config.json"
DISPATCH_BIN="$COFI/cofiswarm-dispatch/bin/cofiswarm-dispatch"
FLAT_PORT=8025
declare -A MODE_PORT=( [flat]=$FLAT_PORT [pipeline]=8022 [cascade]=8023 [router]=8024 )

cd "$DIR" || { echo "cannot cd to $DIR"; exit 1; }
mkdir -p .run "$VARLIB/dispatch/sessions" "$VARLIB/dispatch/history" "$VARLIB/modes"

# Generate a mode responder config if it's missing (reboot-safe; preserves edits).
ensure_mode_cfg() {
  local mode="$1" port="$2" path="$VARLIB/modes/mode-$mode.yaml"
  [ -f "$path" ] && return 0
  cat > "$path" <<YAML
mode: mode-$mode
listen: ":$port"
dispatch_url: http://127.0.0.1:8010
slot_manager_url: http://127.0.0.1:8013
kvpool_url: http://127.0.0.1:8014
agent_registry_url: http://127.0.0.1:8012
swarm_config_path: $SWARM_CONFIG
infer_host: 127.0.0.1
default_max_tokens: 96
YAML
}

if "$TMUX" has-session -t "$SESSION" 2>/dev/null; then
  echo "observer: session already running — nothing to do"
  exit 0
fi

port_open() {
  local host="$1" port="$2"
  if command -v nc >/dev/null 2>&1; then
    nc -z "$host" "$port" >/dev/null 2>&1
  else
    # bash /dev/tcp fallback (no netcat required)
    (echo >/dev/tcp/"$host"/"$port") >/dev/null 2>&1
  fi
}

# window 0: the broker (own it; supervised so a crash self-heals — clients auto-reconnect)
"$TMUX" new-session -d -s "$SESSION" -n nats -c "$DIR" "$SUP nats $NATS -p 4222"
# wait for the broker to accept connections before starting clients
for _ in $(seq 1 20); do port_open 127.0.0.1 4222 && break; sleep 0.5; done

"$TMUX" new-window -t "$SESSION" -n middleman -c "$DIR" "$SUP middleman $PY -m ob_code.run_middleman"
sleep 1
"$TMUX" new-window -t "$SESSION" -n echo-fast  -c "$DIR" "$SUP echo-fast $PY -m ob_code.run_model --name echo-fast"
"$TMUX" new-window -t "$SESSION" -n registry   -c "$DIR" "$SUP registry $PY -m ob_code.run_registry"
"$TMUX" new-window -t "$SESSION" -n lifecycle  -c "$DIR" "$SUP lifecycle $PY -m ob_code.run_lifecycle"
"$TMUX" new-window -t "$SESSION" -n data       -c "$DIR" "$SUP data $PY -m ob_code.run_data"
"$TMUX" new-window -t "$SESSION" -n tools      -c "$DIR" "$SUP tools $PY -m ob_code.run_tools"
"$TMUX" new-window -t "$SESSION" -n observ     -c "$DIR" "$SUP observ $PY -m ob_code.run_observability"
"$TMUX" new-window -t "$SESSION" -n recorder   -c "$DIR" "$SUP recorder $PY -m ob_code.run_recorder"

# resource tier (Go, standalone repos) — bus-native via -bus; each announces presence so
# "down" is visible. Built separately: (cd <repo> && go build -o bin/<repo> ./cmd/<repo>).
KVPOOL_BIN="$COFI/cofiswarm-kvpool/bin/cofiswarm-kvpool"
SLOTMGR_BIN="$COFI/cofiswarm-slot-manager/bin/cofiswarm-slot-manager"
LAUNCHER_BIN="$COFI/cofiswarm-launcher/bin/cofiswarm-configure"
[ -x "$KVPOOL_BIN" ] && "$TMUX" new-window -t "$SESSION" -n kvpool \
  -c "$DIR" "$SUP kvpool $KVPOOL_BIN -bus" \
  || echo "observer: WARN kvpool binary missing ($KVPOOL_BIN) — skipping" >&2
[ -x "$SLOTMGR_BIN" ] && "$TMUX" new-window -t "$SESSION" -n slot-manager \
  -c "$DIR" "$SUP slot-manager $SLOTMGR_BIN -bus" \
  || echo "observer: WARN slot-manager binary missing ($SLOTMGR_BIN) — skipping" >&2
[ -x "$LAUNCHER_BIN" ] && "$TMUX" new-window -t "$SESSION" -n launcher \
  -c "$DIR" "$SUP launcher $LAUNCHER_BIN -bus" \
  || echo "observer: WARN launcher binary missing ($LAUNCHER_BIN) — skipping" >&2
"$TMUX" new-window -t "$SESSION" -n gui        -c "$DIR" "$SUP gui $PY -m ob_code.run_gui --port 8099"
"$TMUX" new-window -t "$SESSION" -n gateway    -c "$DIR" "$SUP gateway $PY -m ob_code.run_gateway --port 8100"
sleep 1
# bridge all live cofiswarm agents (skips any whose backing server is down)
"$TMUX" new-window -t "$SESSION" -n cofiswarm  -c "$DIR" "$SUP cofiswarm $PY -m ob_code.run_cofiswarm"

# cofiswarm orchestration backend: dispatch + the four mode responders. Needed before the
# 'modes' window only when using --bridge (dispatch :8010); native modes need no HTTP.
if [ -x "$DISPATCH_BIN" ]; then
  "$TMUX" new-window -t "$SESSION" -n dispatch -c "$DIR" \
    "$SUP dispatch env COFISWARM_MODE_FLAT_PORT=$FLAT_PORT $DISPATCH_BIN -listen :8010 -state $VARLIB/dispatch"
  for mode in flat pipeline cascade router; do
    bin="$COFI/cofiswarm-mode-$mode/bin/cofiswarm-mode-$mode"
    if [ -x "$bin" ]; then
      ensure_mode_cfg "$mode" "${MODE_PORT[$mode]}"
      "$TMUX" new-window -t "$SESSION" -n "mode-$mode" -c "$DIR" \
        "$SUP mode-$mode $bin -config $VARLIB/modes/mode-$mode.yaml"
    else
      echo "observer: WARN mode-$mode binary missing ($bin) — skipping" >&2
    fi
  done
  # wait for dispatch to accept connections before bridging the modes
  for _ in $(seq 1 20); do port_open 127.0.0.1 8010 && break; sleep 0.5; done
else
  echo "observer: WARN dispatch binary missing ($DISPATCH_BIN) — modes will run degraded" >&2
fi

# bridge cofiswarm orchestration modes (flat/pipeline/cascade/router); native bus by default
"$TMUX" new-window -t "$SESSION" -n modes      -c "$DIR" "$SUP modes $PY -m ob_code.run_modes"

echo "observer: stack started (tmux session '$SESSION', all windows supervised)"
