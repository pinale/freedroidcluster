#!/usr/bin/env bash
# =============================================================================
# start_cluster.sh — Avvia l'intero cluster Android LLM
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG="$ROOT_DIR/config/cluster.yaml"
LOG_DIR="/var/log/android-cluster"
PID_FILE="/tmp/cluster_manager.pid"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'

log()  { echo -e "${GREEN}[START]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*"; }

# ── Leggi nodi dalla config ───────────────────────────────────────────────────
read_nodes() {
  python3 - <<'EOF'
import yaml, sys
with open(sys.argv[1]) as f:
    cfg = yaml.safe_load(f)
for n in cfg['nodes']:
    if n['enabled']:
        print(f"{n['host']} {n['ssh_port']} {n['id']}")
EOF
"$CONFIG"
}

# ── Avvia server LLM su un nodo Android ──────────────────────────────────────
start_node() {
  local host=$1 ssh_port=$2 node_id=$3
  log "Starting LLM server on $node_id ($host)..."

  ssh -p "$ssh_port" \
      -o ConnectTimeout=10 \
      -o StrictHostKeyChecking=no \
      -o BatchMode=yes \
      "user@$host" \
      "pkill -f llama-server 2>/dev/null; sleep 1; nohup bash ~/start_llm_server.sh > ~/llm_server.log 2>&1 &"

  if [ $? -eq 0 ]; then
    log "  ✓ $node_id started"
  else
    warn "  ✗ Could not reach $node_id — will retry via health check"
  fi
}

# ── Attendi che un nodo sia pronto ───────────────────────────────────────────
wait_node_ready() {
  local host=$1 port=$2 node_id=$3
  local max_wait=120 elapsed=0
  log "Waiting for $node_id to be ready..."

  while [ $elapsed -lt $max_wait ]; do
    if curl -sf "http://$host:$port/v1/models" > /dev/null 2>&1; then
      log "  ✓ $node_id is ready"
      return 0
    fi
    sleep 5
    elapsed=$((elapsed + 5))
    echo -n "."
  done

  warn "  ✗ $node_id not ready after ${max_wait}s — check logs"
  return 1
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  echo ""
  echo "╔══════════════════════════════════════════╗"
  echo "║   Android LLM Cluster — Starting Up      ║"
  echo "╚══════════════════════════════════════════╝"
  echo ""

  mkdir -p "$LOG_DIR"

  # 1. Avvia container Docker (monitoring stack)
  log "Starting monitoring stack (Docker)..."
  cd "$ROOT_DIR"
  docker-compose up -d prometheus grafana
  log "  ✓ Prometheus + Grafana started"

  # 2. Avvia server LLM sui nodi Android
  log "Starting LLM servers on Android nodes..."
  while IFS=' ' read -r host ssh_port node_id; do
    start_node "$host" "$ssh_port" "$node_id"
  done < <(read_nodes)

  # 3. Attendi che i nodi siano pronti
  sleep 5
  while IFS=' ' read -r host _ node_id; do
    wait_node_ready "$host" "8080" "$node_id" &
  done < <(read_nodes)
  wait

  # 4. Avvia cluster manager (API gateway)
  log "Starting Cluster Manager (API Gateway)..."
  if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    warn "Cluster manager already running (PID $(cat "$PID_FILE"))"
  else
    cd "$ROOT_DIR"
    source venv/bin/activate
    python3 scripts/cluster_manager.py \
      --config "$CONFIG" \
      --host 0.0.0.0 \
      --port 11434 \
      > "$LOG_DIR/cluster_manager.log" 2>&1 &
    echo $! > "$PID_FILE"
    log "  ✓ API Gateway started on port 11434 (PID $!)"
  fi

  # 5. Verifica finale
  sleep 3
  if curl -sf "http://localhost:11434/health" > /dev/null 2>&1; then
    echo ""
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║   ✅  Cluster is UP and running!                         ║"
    echo "║                                                           ║"
    echo "║   API Gateway:  http://localhost:11434/v1               ║"
    echo "║   Models:       http://localhost:11434/v1/models        ║"
    echo "║   Status:       http://localhost:11434/cluster/status   ║"
    echo "║   Grafana:      http://localhost:3000                   ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo ""
  else
    err "API Gateway not responding. Check: $LOG_DIR/cluster_manager.log"
    exit 1
  fi
}

main "$@"
