#!/usr/bin/env bash
# =============================================================================
# deploy_node.sh — Configura un nuovo telefono Android come nodo LLM
# Uso: ./deploy_node.sh --ip 192.168.1.23 --model phi-3-mini [--ssh-port 8022]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
log()  { echo -e "${GREEN}[DEPLOY]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# Defaults
NODE_IP=""
NODE_MODEL="phi-3-mini"
SSH_PORT=8022
SSH_USER="user"

# Parse argomenti
while [[ $# -gt 0 ]]; do
  case $1 in
    --ip)       NODE_IP="$2";    shift 2 ;;
    --model)    NODE_MODEL="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2";   shift 2 ;;
    --user)     SSH_USER="$2";   shift 2 ;;
    *) err "Unknown argument: $1" ;;
  esac
done

[ -z "$NODE_IP" ] && err "Usage: $0 --ip <IP> [--model <model>] [--ssh-port <port>]"

SSH_CMD="ssh -p $SSH_PORT -o StrictHostKeyChecking=no -o ConnectTimeout=15"
SCP_CMD="scp -P $SSH_PORT -o StrictHostKeyChecking=no"

# Mappa modello → URL di download
declare -A MODEL_URLS=(
  ["phi-3-mini"]="https://huggingface.co/microsoft/Phi-3-mini-4k-instruct-gguf/resolve/main/Phi-3-mini-4k-instruct-q4.gguf"
  ["llama-3.2-3b"]="https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf"
  ["gemma-2b"]="https://huggingface.co/google/gemma-2-2b-it-GGUF/resolve/main/gemma-2-2b-it-Q4_K_M.gguf"
  ["codellama-7b"]="https://huggingface.co/TheBloke/CodeLlama-7B-Instruct-GGUF/resolve/main/codellama-7b-instruct.Q4_K_M.gguf"
  ["mistral-7b"]="https://huggingface.co/TheBloke/Mistral-7B-Instruct-v0.3-GGUF/resolve/main/mistral-7b-instruct-v0.3.Q4_K_M.gguf"
)

MODEL_URL="${MODEL_URLS[$NODE_MODEL]:-}"
[ -z "$MODEL_URL" ] && err "Unknown model: $NODE_MODEL. Available: ${!MODEL_URLS[*]}"

echo ""
echo "╔══════════════════════════════════════════╗"
echo "║   Deploying Android LLM Node             ║"
echo "╚══════════════════════════════════════════╝"
log "Target: $SSH_USER@$NODE_IP:$SSH_PORT"
log "Model:  $NODE_MODEL"
echo ""

# ── Step 1: Verifica connessione ─────────────────────────────────────────────
log "Step 1/7 — Checking SSH connectivity..."
$SSH_CMD "$SSH_USER@$NODE_IP" "echo 'Connection OK'" || \
  err "Cannot connect to $NODE_IP:$SSH_PORT. Ensure SSH is running in Termux."
log "  ✓ SSH connection established"

# ── Step 2: Aggiorna pacchetti Termux ────────────────────────────────────────
log "Step 2/7 — Updating Termux packages..."
$SSH_CMD "$SSH_USER@$NODE_IP" "
  export DEBIAN_FRONTEND=noninteractive
  yes | pkg update 2>/dev/null
  pkg install -y git cmake clang binutils make python openssh wget curl htop 2>/dev/null
  echo 'Packages installed'
"
log "  ✓ Packages updated"

# ── Step 3: Compila llama.cpp ────────────────────────────────────────────────
log "Step 3/7 — Compiling llama.cpp (this takes 15-40 min on first run)..."
$SSH_CMD "$SSH_USER@$NODE_IP" "
  if [ -f ~/llama.cpp/build/bin/llama-server ]; then
    echo 'Already compiled, pulling latest...'
    cd ~/llama.cpp && git pull
  else
    echo 'Cloning llama.cpp...'
    git clone --depth=1 https://github.com/ggerganov/llama.cpp ~/llama.cpp
  fi
  cd ~/llama.cpp
  cmake -B build -DLLAMA_NATIVE=ON -DLLAMA_NEON=ON -DCMAKE_BUILD_TYPE=Release -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF 2>&1
  cmake --build build --config Release -j\$(nproc) 2>&1
  echo 'Build completed'
" 2>&1 | tail -5
log "  ✓ llama.cpp compiled"

# ── Step 4: Scarica modello ──────────────────────────────────────────────────
log "Step 4/7 — Downloading model: $NODE_MODEL..."
MODEL_FILENAME=$(basename "$MODEL_URL")
$SSH_CMD "$SSH_USER@$NODE_IP" "
  mkdir -p ~/models
  if [ -f ~/models/$MODEL_FILENAME ]; then
    echo 'Model already present, skipping download'
  else
    echo 'Downloading $MODEL_FILENAME ...'
    wget -q --show-progress -O ~/models/$MODEL_FILENAME '$MODEL_URL'
    echo 'Download complete'
  fi
"
log "  ✓ Model ready"

# ── Step 5: Copia script di avvio ────────────────────────────────────────────
log "Step 5/7 — Deploying startup scripts..."
$SSH_CMD "$SSH_USER@$NODE_IP" "cat > ~/start_llm_server.sh" << SCRIPT
#!/data/data/com.termux/files/usr/bin/bash
MODEL_PATH="\$HOME/models/$MODEL_FILENAME"
PORT=8080
THREADS=\$(nproc)
TOTAL_MEM=\$(free -m | awk '/^Mem:/{print \$2}')
if [ "\$TOTAL_MEM" -gt 10000 ]; then N_PARALLEL=4
elif [ "\$TOTAL_MEM" -gt 7000 ]; then N_PARALLEL=2
else N_PARALLEL=1; fi
CTX_SIZE=4096
echo "[\$(date)] Starting llama-server | model=\$MODEL_PATH | port=\$PORT | threads=\$THREADS | parallel=\$N_PARALLEL"
renice -n -10 \$\$
exec "\$HOME/llama.cpp/build/bin/llama-server" \\
  --model "\$MODEL_PATH" \\
  --host 0.0.0.0 \\
  --port "\$PORT" \\
  --threads "\$THREADS" \\
  --ctx-size "\$CTX_SIZE" \\
  --n-predict 512 \\
  --parallel "\$N_PARALLEL" \\
  --cont-batching \\
  --flash-attn \\
  --log-disable \\
  2>&1 | tee -a "\$HOME/llm_server.log"
SCRIPT

$SSH_CMD "$SSH_USER@$NODE_IP" "chmod +x ~/start_llm_server.sh"

# Configura Termux:Boot
$SSH_CMD "$SSH_USER@$NODE_IP" "
  mkdir -p ~/.termux/boot
  cat > ~/.termux/boot/start_cluster_node.sh << 'EOF'
#!/data/data/com.termux/files/usr/bin/bash
sleep 30
sshd
nohup bash ~/start_llm_server.sh > ~/llm_server.log 2>&1 &
EOF
  chmod +x ~/.termux/boot/start_cluster_node.sh
"
log "  ✓ Scripts deployed"

# ── Step 6: Avvia il server ──────────────────────────────────────────────────
log "Step 6/7 — Starting LLM server..."
$SSH_CMD "$SSH_USER@$NODE_IP" "
  pkill -f llama-server 2>/dev/null || true
  sleep 2
  nohup bash ~/start_llm_server.sh > ~/llm_server.log 2>&1 &
  echo 'Server started in background'
"
log "  ✓ Server launched"

# ── Step 7: Verifica ─────────────────────────────────────────────────────────
log "Step 7/7 — Waiting for API to be ready (up to 120s)..."
elapsed=0
while [ $elapsed -lt 120 ]; do
  if curl -sf "http://$NODE_IP:8080/v1/models" > /dev/null 2>&1; then
    echo ""
    log "  ✓ Node is responding!"
    break
  fi
  sleep 5; elapsed=$((elapsed+5)); echo -n "."
done

if ! curl -sf "http://$NODE_IP:8080/v1/models" > /dev/null 2>&1; then
  warn "API not responding yet — the model might still be loading."
  warn "Check with: ssh -p $SSH_PORT $SSH_USER@$NODE_IP 'tail -20 ~/llm_server.log'"
fi

# Test veloce
log "Running quick inference test..."
RESULT=$(curl -sf -X POST "http://$NODE_IP:8080/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -d '{"model":"test","messages":[{"role":"user","content":"Reply with only: OK"}],"max_tokens":5}' \
  2>/dev/null || echo '{"error":"timeout"}')

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║   ✅  Node Deployment Complete!                               ║"
echo "║                                                               ║"
echo "║   IP:     $NODE_IP                                            "
echo "║   Model:  $NODE_MODEL                                         "
echo "║   API:    http://$NODE_IP:8080/v1                            "
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""
log "Add to config/cluster.yaml:"
echo "  - id: \"node-XX\""
echo "    host: \"$NODE_IP\""
echo "    port: 8080"
echo "    ssh_port: $SSH_PORT"
echo "    model: \"$NODE_MODEL\""
echo "    ram_gb: 8"
echo "    enabled: true"
echo ""
log "Then run: ./scripts/cluster_manager.py reload"
