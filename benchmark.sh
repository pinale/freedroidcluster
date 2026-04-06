#!/usr/bin/env bash
# benchmark.sh — Test performance token/s su uno o tutti i nodi
# Uso: ./benchmark.sh [--node all|node-01] [--prompt "..."] [--config ...]
set -euo pipefail

CONFIG="config/cluster.yaml"
TARGET_NODE="all"
PROMPT="Write a Python function that implements binary search on a sorted list. Include type hints, docstring, and a test case."
RUNS=3

while [[ $# -gt 0 ]]; do
  case $1 in
    --node)   TARGET_NODE="$2"; shift 2 ;;
    --prompt) PROMPT="$2";      shift 2 ;;
    --config) CONFIG="$2";      shift 2 ;;
    --runs)   RUNS="$2";        shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# Leggi nodi
NODES=$(python3 - <<EOF
import yaml
with open("$CONFIG") as f:
    cfg = yaml.safe_load(f)
for n in cfg['nodes']:
    if n['enabled']:
        print(f"{n['id']} {n['host']} {n['port']}")
EOF
)

benchmark_node() {
  local node_id=$1 host=$2 port=$3
  local url="http://$host:$port/v1/chat/completions"

  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "  Node: $node_id ($host:$port)"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  total_tps=0
  success=0

  for i in $(seq 1 "$RUNS"); do
    echo -n "  Run $i/$RUNS: "
    START=$(date +%s%3N)

    RESPONSE=$(curl -sf -X POST "$url" \
      -H "Content-Type: application/json" \
      -d "{\"model\":\"bench\",\"messages\":[{\"role\":\"user\",\"content\":\"$PROMPT\"}],\"max_tokens\":200}" \
      --max-time 120 2>/dev/null || echo "ERROR")

    END=$(date +%s%3N)
    ELAPSED=$(( END - START ))

    if echo "$RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); t=d['usage']['completion_tokens']; e=$ELAPSED/1000; print(f'{t} tokens in {e:.1f}s = {t/e:.1f} tok/s')" 2>/dev/null; then
      TPS=$(echo "$RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); t=d['usage']['completion_tokens']; e=$ELAPSED/1000; print(t/e)" 2>/dev/null || echo 0)
      total_tps=$(echo "$total_tps + $TPS" | bc)
      success=$((success+1))
    else
      echo "  FAILED (timeout or error)"
    fi
  done

  if [ "$success" -gt 0 ]; then
    AVG=$(echo "scale=1; $total_tps / $success" | bc)
    echo ""
    echo "  📊 Average: $AVG tok/s over $success/$RUNS successful runs"
  fi
}

echo ""
echo "╔══════════════════════════════════════════╗"
echo "║   Android LLM Cluster — Benchmark        ║"
echo "╚══════════════════════════════════════════╝"
echo "  Prompt length: ${#PROMPT} chars"
echo "  Runs per node: $RUNS"

while IFS=' ' read -r node_id host port; do
  if [ "$TARGET_NODE" = "all" ] || [ "$TARGET_NODE" = "$node_id" ]; then
    benchmark_node "$node_id" "$host" "$port"
  fi
done <<< "$NODES"

echo ""
echo "Benchmark complete."
