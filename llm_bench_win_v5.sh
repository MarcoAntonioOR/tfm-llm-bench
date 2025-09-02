#!/usr/bin/env bash
set -euo pipefail

# ==========================================================
# llm_bench_win_v5.sh — Bench multi-modelo para Windows (Git Bash)
# - RAM vía PowerShell ejecutando un .ps1 en background (sin quoting raro)
# - VRAM con nvidia-smi/rocm-smi si existen (opcional)
# - Autodetecta modelos si no pasas -m
# - Métricas nativas de Ollama: first_token_ms, tokens/s, etc.
# - Exporta CSV y JSONL
# ==========================================================

HOST="${HOST:-http://127.0.0.1:11434}"
ENDPOINT="$HOST/api/generate"

MODELS=""
ITER=3
NUM_PREDICT=256
TEMP=0.2
TOP_P=0.9
NUM_CTX=4096
SEED=123
OUTDIR="./bench_out"

usage() {
  cat <<EOF
Uso: $(basename "$0") [opciones]
  -m  "modelo1,modelo2,..." (si se omite, usa todos los instalados)
  -n  iteraciones por modelo (default: $ITER)
  -t  tokens de salida num_predict (default: $NUM_PREDICT)
  -c  num_ctx (default: $NUM_CTX)
  -o  directorio salida (default: $OUTDIR)
  -h  ayuda
EOF
}

# Parseo simple
while getopts ":m:n:t:c:o:h" opt; do
  case "$opt" in
    m) MODELS="$OPTARG" ;;
    n) ITER="$OPTARG" ;;
    t) NUM_PREDICT="$OPTARG" ;;
    c) NUM_CTX="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    h) usage; exit 0 ;;
    \?) echo "Opción inválida: -$OPTARG" >&2; usage; exit 1 ;;
  esac
done

need_cmd() { command -v "$1" >/dev/null 2>&1; }
if ! need_cmd curl; then echo "Falta 'curl'"; exit 1; fi
if ! need_cmd jq; then
  echo "Falta 'jq'. Asegúrate de que 'jq --version' funciona en Git Bash."; exit 1
fi
if ! need_cmd powershell; then
  echo "Falta 'powershell' en PATH (debe venir con Windows)."; exit 1
fi

mkdir -p "$OUTDIR"/logs "$OUTDIR"/exams
TS="$(date +%Y%m%d_%H%M%S)"
CSV="$OUTDIR/llm_bench_$TS.csv"
JSONL="$OUTDIR/llm_bench_$TS.jsonl"

echo "timestamp,model,iter,num_predict,first_token_ms,tokens_per_sec,eval_count,eval_ms,prompt_ms,load_ms,total_ms,vram_peak_mb,ram_peak_delta_mb,error" > "$CSV"

# Healthcheck
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "$HOST/")
if [ "$HTTP_CODE" != "200" ]; then
  echo "Ollama no responde en $HOST (HTTP $HTTP_CODE)"; exit 1
fi
echo "200 OK → Ollama está corriendo en $HOST"
echo

# Autodetectar modelos si no se pasa -m
if [ -z "$MODELS" ]; then
  if ! need_cmd ollama; then echo "Falta 'ollama' en PATH"; exit 1; fi
  MODELS="$(ollama list 2>/dev/null | awk 'NR>1 {print $1}' | paste -sd, -)"
  if [ -z "$MODELS" ]; then
    echo "No se detectaron modelos. Usa -m o ejecuta 'ollama pull ...'"; exit 1
  fi
fi

# ----------------------------------------------------------
# RAM Sampler (PowerShell .ps1)
# ----------------------------------------------------------
PS_SAMPLER="$OUTDIR/ram_sampler.ps1"
cat > "$PS_SAMPLER" <<'PS1'
param([string]$OutPath)
while ($true) {
  try {
    $os = Get-CimInstance Win32_OperatingSystem
    $usedMB = ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory)/1024
    [math]::Round($usedMB) | Out-File -FilePath $OutPath -Append -Encoding ascii
  } catch {
    Start-Sleep -Milliseconds 200
  }
  Start-Sleep -Milliseconds 200
}
PS1

start_ram_sampler() {
  local tag="$1"
  RAM_FILE="$OUTDIR/logs/ram_${tag}_$TS.log"; : > "$RAM_FILE"
  # RAM base (MB) → corregido
RAM_BASE="$(powershell -NoProfile -Command "(Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize - (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory | ForEach-Object { \$_/1024 }" | tr -d '\r')"
  powershell -NoProfile -ExecutionPolicy Bypass -File "$PS_SAMPLER" -OutPath "$RAM_FILE" &
  RAM_PID=$!
}

stop_ram_sampler_compute_peak() {
  if [[ -n "${RAM_PID:-}" ]]; then
    taskkill //PID "$RAM_PID" //F >/dev/null 2>&1 || kill "$RAM_PID" >/dev/null 2>&1 || true
  fi
  if [[ -s "$RAM_FILE" ]]; then
    local peak
    peak="$(awk 'BEGIN{m=0} {if($1>m)m=$1} END{print m}' "$RAM_FILE")"
    ram_peak_delta=$(( ${peak:-$RAM_BASE} - ${RAM_BASE:-0} ))
  else
    ram_peak_delta=0
  fi
}

# ----------------------------------------------------------
# VRAM Sampler (NVIDIA/AMD, opcional)
# ----------------------------------------------------------
start_vram_sampler() {
  local tag="$1"
  GPU_FILE=""
  GPU_PID=""
  GPU_BASE=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    GPU_FILE="$OUTDIR/logs/gpu_${tag}_$TS.log"; : > "$GPU_FILE"
    GPU_BASE="$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -n1)"
    GPU_PID=$(bash -c "nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits -lms 200 >> '$GPU_FILE' & echo \$!")
  elif command -v rocm-smi >/dev/null 2>&1; then
    GPU_FILE="$OUTDIR/logs/gpu_${tag}_$TS.log"; : > "$GPU_FILE"
    GPU_BASE="$(rocm-smi --showmemuse 2>/dev/null | awk -F': *' '/V[RG]AM Used/ {print $2; exit}' | tr -dc '0-9')"
    GPU_PID=$(bash -c "while :; do rocm-smi --showmemuse 2>/dev/null | awk -F': *' '/V[RG]AM Used/ {print \$2}' | tr -dc '0-9' >> '$GPU_FILE'; sleep 0.2; done & echo \$!")
  fi
}
stop_vram_sampler_compute_peak() {
  vram_peak="NA"
  if [[ -n "${GPU_PID:-}" ]]; then
    kill "$GPU_PID" >/dev/null 2>&1 || true
    if [[ -s "$GPU_FILE" ]]; then
      local gpu_max
      gpu_max="$(awk 'BEGIN{m=0} {if($1>m)m=$1} END{print m}' "$GPU_FILE")"
      vram_peak=$(( ${gpu_max:-$GPU_BASE} - ${GPU_BASE:-0} ))
    fi
  fi
}

# ----------------------------------------------------------
# Construcción del payload
# ----------------------------------------------------------
build_payload() {
  local model="$1"; local prompt="$2"
  local OPTS
  read -r -d '' OPTS <<JSON
{"num_predict":$NUM_PREDICT,"temperature":$TEMP,"top_p":$TOP_P,"seed":$SEED,"num_ctx":$NUM_CTX}
JSON
  jq -n \
    --arg m "$model" \
    --arg p "$prompt" \
    --arg opts "$OPTS" \
    '{model:$m, prompt:$p, options:($opts|fromjson), stream:false}'
}

warmup() {
  local model="$1"
  curl -s -X POST "$ENDPOINT" -H "Content-Type: application/json" \
    -d "$(build_payload "$model" "Di solo: OK.")" >/dev/null || true
}

make_prompt() {
  echo "Escribe 250-300 palabras sobre buenas prácticas para redactar exámenes justos y válidos."
}

IFS=',' read -r -a MODELS_ARR <<< "$MODELS"

echo "=== 2) Warmup (no medido) ==="
for model in "${MODELS_ARR[@]}"; do
  echo "==> Warmup: $model"
  warmup "$model"
done
echo "Warmup OK"
echo

echo "=== 4) Métricas precisas (N=$ITER) ==="
for model in "${MODELS_ARR[@]}"; do
  echo "==> Modelo: $model"

  for i in $(seq 1 "$ITER"); do
    prompt="$(make_prompt)"
    start_ram_sampler "$model"
    start_vram_sampler "$model"

    OUT="$(curl -s -X POST "$ENDPOINT" -H "Content-Type: application/json" \
      -d "$(build_payload "$model" "$prompt")" || true)"

    stop_ram_sampler_compute_peak
    stop_vram_sampler_compute_peak

    TS_HUMAN="$(date +"%Y-%m-%dT%H:%M:%S%z")"
    ERR="$(echo "$OUT" | jq -r '.error // empty')"
    EVAL_COUNT="$(echo "$OUT" | jq -r '.eval_count // 0')"
    EVAL_DUR_NS="$(echo "$OUT" | jq -r '.eval_duration // 0')"
    PROMPT_NS="$(echo "$OUT" | jq -r '.prompt_eval_duration // 0')"
    LOAD_NS="$(echo "$OUT" | jq -r '.load_duration // 0')"
    TOTAL_NS="$(echo "$OUT" | jq -r '.total_duration // 0')"

    TOKS_PER_SEC="$(awk -v c="$EVAL_COUNT" -v d="$EVAL_DUR_NS" 'BEGIN{ if(d==0){print 0}else{printf "%.2f", c/(d/1e9)} }')"
    FIRST_MS="$(awk -v p="$PROMPT_NS" -v l="$LOAD_NS" 'BEGIN{printf "%.0f", (p+l)/1e6}')"
    EVAL_MS="$(awk -v d="$EVAL_DUR_NS" 'BEGIN{printf "%.0f", d/1e6}')"
    PROMPT_MS="$(awk -v d="$PROMPT_NS" 'BEGIN{printf "%.0f", d/1e6}')"
    LOAD_MS="$(awk -v d="$LOAD_NS" 'BEGIN{printf "%.0f", d/1e6}')"
    TOTAL_MS="$(awk -v d="$TOTAL_NS" 'BEGIN{printf "%.0f", d/1e6}')"

    echo "   Iter $i → 1er token: ${FIRST_MS} ms | t/s: ${TOKS_PER_SEC} | VRAM+${vram_peak} MB | RAM+${ram_peak_delta} MB | ${ERR:-OK}"

    echo "$TS_HUMAN,$model,$i,$NUM_PREDICT,$FIRST_MS,$TOKS_PER_SEC,$EVAL_COUNT,$EVAL_MS,$PROMPT_MS,$LOAD_MS,$TOTAL_MS,${vram_peak},${ram_peak_delta},${ERR:-}" >> "$CSV"

    jq -n \
      --arg ts "$TS_HUMAN" --arg model "$model" --arg i "$i" \
      --arg np "$NUM_PREDICT" --arg fms "$FIRST_MS" --arg tps "$TOKS_PER_SEC" \
      --arg evalc "$EVAL_COUNT" --arg evalms "$EVAL_MS" \
      --arg pms "$PROMPT_MS" --arg lms "$LOAD_MS" --arg tms "$TOTAL_MS" \
      --arg vram "${vram_peak}" --arg rram "${ram_peak_delta}" --arg err "${ERR:-}" \
<<'JQ' >> "$JSONL"
{
  "timestamp": $ts,
  "model": $model,
  "iter": ($i|tonumber),
  "num_predict": ($np|tonumber),
  "first_token_ms": ($fms|tonumber),
  "tokens_per_sec": ($tps|tonumber),
  "eval_count": ($evalc|tonumber),
  "eval_duration_ms": ($evalms|tonumber),
  "prompt_eval_ms": ($pms|tonumber),
  "load_ms": ($lms|tonumber),
  "total_ms": ($tms|tonumber),
  "vram_peak_mb": ($vram=="NA"?null:($vram|tonumber)),
  "ram_peak_delta_mb": ($rram|tonumber),
  "error": ($err==""?null:$err)
}
JQ
  done
done

echo
echo "CSV  → $CSV"
echo "JSONL→ $JSONL"
echo "OK."
