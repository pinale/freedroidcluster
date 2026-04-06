#!/usr/bin/env bash
# stop_cluster.sh — Arresta il cluster in modo ordinato
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG="$ROOT_DIR/config/cluster.yaml"
PID_FILE="/tmp/cluster_manager.pid"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[STOP]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }

# 1. Ferma API Gateway
if [ -f "$PID_FILE" ]; then
  PID=$(cat "$PID_FILE")
  if kill -0 "$PID" 2>/dev/null; then
    kill "$PID"
    log "Cluster Manager stopped (PID $PID)"
  fi
  rm -f "$PID_FILE"
else
  warn "No PID file found for cluster manager"
fi

# 2. Ferma llama-server sui nodi Android
log "Stopping LLM servers on nodes..."
python3 - <<EOF
import yaml
with open("$CONFIG") as f:
    cfg = yaml.safe_load(f)
for n in cfg['nodes']:
    if n['enabled']:
        print(f"{n['host']} {n['ssh_port']} {n['id']}")
EOF
| while IFS=' ' read -r host ssh_port node_id; do
  log "  Stopping $node_id ($host)..."
  ssh -p "$ssh_port" -o ConnectTimeout=5 -o BatchMode=yes \
    -o StrictHostKeyChecking=no "user@$host" \
    "pkill -f llama-server 2>/dev/null; echo done" 2>/dev/null || warn "  Could not reach $node_id"
done

# 3. Ferma stack Docker
log "Stopping Docker stack..."
cd "$ROOT_DIR"
docker-compose down

log "✓ Cluster stopped."
