#!/usr/bin/env bash
# What the container runs (docker-compose.yml). Settings come from .env through the environment, as before.
#
# ROUTER=1 (the default): llama.cpp's router mode. The router listens on PORT and loads the model on request -
# POST /models/load {"model": MODEL_ID}, POST /models/unload, GET /models for its status; a chat request for an
# unloaded model loads it first (autoload). Nothing is loaded at start (LOAD_ON_STARTUP=false): Cortex loads it when an
# agent is set to the local model and unloads it when none is (CORTEX_LOCAL_MODEL_ON_DEMAND, Cortex register #739), so
# the GPU's share of memory is free while every agent answers through Claude.
# ROUTER=0: one llama-server with the model loaded at start (the previous behaviour; LLAMA_ARG_* as docker-compose.yml sets).
set -euo pipefail
export LD_LIBRARY_PATH="/usr/lib/wsl/lib:${LD_LIBRARY_PATH:-}"

if [[ "${ROUTER:-1}" == "0" ]]; then
  exec /app/llama-server
fi

# Router mode: the model's settings go into the preset; every LLAMA_ARG_* is cleared, since the router passes its
# environment to the model's own process (an inherited port 8080 would clash with the router's).
for v in $(env | sed -n 's/^\(LLAMA_ARG_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
P=/tmp/models.ini
{
  echo "version = 1"
  echo "[${MODEL_ID:-gemma-4}]"
  echo "model = /models/${MODEL:?set MODEL in .env to your .gguf filename}"
  [[ -n "${MMPROJ:-}" ]] && echo "mmproj = /models/${MMPROJ}"
  echo "n-gpu-layers = ${N_GPU_LAYERS:-99}"
  echo "ctx-size = ${CTX_SIZE:-4096}"
  [[ -n "${N_PARALLEL:-}" ]] && echo "parallel = ${N_PARALLEL}"
  echo "fit = ${FIT:-on}"
  echo "threads = ${THREADS:-4}"
  echo "load-mode = ${LOAD_MODE:-auto}"
  if [[ -n "${SPEC_DRAFT_MODEL:-}" && "${SPEC_TYPE:-none}" != "none" ]]; then
    echo "spec-type = ${SPEC_TYPE}"
    echo "spec-draft-model = /models/${SPEC_DRAFT_MODEL}"
    echo "n-gpu-layers-draft = ${SPEC_DRAFT_NGL:-99}"
  fi
  echo "load-on-startup = ${LOAD_ON_STARTUP:-false}"
} > "$P"
echo "router preset ($P):"; sed 's/^/  /' "$P"

# The model files dropped from the page cache once the model is loaded, and again once unloaded. On the Arc the GPU's
# copy of the weights is in the system's memory already; the file's pages stayed cached beside it - 4.8 GB while
# loaded, 5.0 GB after unloading - and Windows counts them as WSL's. Measured 2026-12-01 with this: loaded 2.3 GB (the
# part the model runs on the CPU, Gemma E4B's per-layer embeddings, mapped and read in place: not a copy, not
# droppable), unloaded 32 MB; load time unchanged (15 s with the file's pages evicted, as with them cached); answers as
# fast (40-44 t/s). Direct I/O (LOAD_MODE=dio) cannot do it here: its reads into the GPU's buffers fail (EFAULT, "Bad
# address") and fall back to buffered ones, 163 s a load. LOAD_MODE=none (plain reads) caches the file all the same.
# The router's state read with bash's /dev/tcp (the image has no curl).
evict() { local f; for f in /models/*.gguf; do dd if="$f" iflag=nocache count=0 status=none || true; done; }
evict_watch() {
  local last="" s
  while sleep 2; do
    s=$({ exec 3<>"/dev/tcp/127.0.0.1/${PORT:-8080}" && printf 'GET /models HTTP/1.0\r\nHost: localhost\r\n\r\n' >&3 \
          && cat <&3; } 2>/dev/null | grep -o '"value":"[a-z]*"' | head -1 | cut -d'"' -f4) || true
    if [[ -n "$s" && "$s" != "$last" && ( "$s" == loaded || "$s" == unloaded ) ]]; then
      evict
      echo "serve.sh: model $s - its files dropped from the page cache"
    fi
    [[ -n "$s" ]] && last=$s
  done
}
evict_watch &
exec /app/llama-server --models-preset "$P" --models-max 1 --host 0.0.0.0 --port "${PORT:-8080}"
