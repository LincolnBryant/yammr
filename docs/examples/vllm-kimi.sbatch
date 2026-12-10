#!/bin/bash
# Slurm batch job: serve Kimi-K3 with vLLM from an Apptainer image on one
# 8x MI355X node. See "Alternative: a Slurm cluster with Apptainer" in
# docs/setup-guide.md.
#
# Change the partition, node name and the five paths below for your site.
# The log directory (vllm-logs) must exist before you submit.
#SBATCH --job-name=vllm-kimi-k3
#SBATCH --partition=gpu-partition
#SBATCH --nodelist=gpu-node-01
#SBATCH --exclusive
#SBATCH --time=24:00:00
#SBATCH --output=vllm-logs/vllm-%j.out
#SBATCH --error=vllm-logs/vllm-%j.err

set -euo pipefail

# Fast local disk on the GPU node.
SCRATCH_DIR="/scratch/${USER}"
# Container image on shared storage, and its copy on local disk.
SIF_SRC="${HOME}/containers/rocm-vllm-latest.sif"
SIF_LOCAL="${SCRATCH_DIR}/rocm-vllm-latest.sif"
# Model weights on shared storage, and their copy on local disk.
MODEL_SRC="/shared/models/Kimi-K3"
MODEL_DIR="${SCRATCH_DIR}/Kimi-K3"
SERVED_MODEL="kimi-k3"
PORT=8000

VLLM_API_KEY="$(openssl rand -base64 32)"
NODE="$(hostname -f 2>/dev/null || hostname)"

cat <<BANNER
========================================
api_key=${VLLM_API_KEY}
model=${SERVED_MODEL}
base_url=http://${NODE}:${PORT}/v1
========================================
BANNER

mkdir -p "${SCRATCH_DIR}"/{triton,flydsl,vllm,torchinductor,hf,aiter-jit}-cache

echo "Syncing container image..."
rsync -a "${SIF_SRC}" "${SIF_LOCAL}"

# Seed AITER_JIT_DIR with prebuilt .so kernels from the SIF (only copies missing files)
apptainer exec --cleanenv --bind "${SCRATCH_DIR}:${SCRATCH_DIR}" "${SIF_LOCAL}" \
  bash -c "cp -n /usr/local/lib/python3.14/dist-packages/aiter/jit/*.so '${SCRATCH_DIR}/aiter-jit-cache/' 2>/dev/null || true"

if [[ ! -f "${MODEL_DIR}/config.json" ]]; then
  if [[ ! -f "${MODEL_SRC}/config.json" ]]; then
    echo "ERROR: Model missing at ${MODEL_DIR} and source not found at ${MODEL_SRC}" >&2
    exit 1
  fi
  echo "Model missing in scratch; syncing from ${MODEL_SRC}..."
  rsync -a "${MODEL_SRC}/" "${MODEL_DIR}/"
fi

ENV_ARGS=(
  --env "VLLM_ROCM_USE_AITER=1"
  --env "VLLM_ROCM_USE_AITER_MOE_SITUV2=1"
  --env "AITER_FLYDSL_STAGE2_FP8=1"
  --env "VLLM_USE_BREAKABLE_CUDAGRAPH=0"
  --env "SAFETENSORS_FAST_GPU=1"
  --env "VLLM_ENGINE_READY_TIMEOUT_S=7200"
  --env "VLLM_API_KEY=${VLLM_API_KEY}"
  --env "TRITON_CACHE_DIR=${SCRATCH_DIR}/triton-cache"
  --env "FLYDSL_CACHE_DIR=${SCRATCH_DIR}/flydsl-cache"
  --env "VLLM_CACHE_ROOT=${SCRATCH_DIR}/vllm-cache"
  --env "TORCHINDUCTOR_CACHE_DIR=${SCRATCH_DIR}/torchinductor-cache"
  --env "HF_HOME=${SCRATCH_DIR}/hf-cache"
  --env "AITER_JIT_DIR=${SCRATCH_DIR}/aiter-jit-cache"
)

for var in CUDA_VISIBLE_DEVICES ROCR_VISIBLE_DEVICES HIP_VISIBLE_DEVICES; do
  if [[ -n "${!var:-}" ]]; then
    ENV_ARGS+=(--env "${var}=${!var}")
  fi
done

# AITER JIT writes into site-packages inside the read-only SIF, so flydsl_cache
# must be bind-mounted writable (update python3.14 if the SIF bumps Python).
exec apptainer exec --cleanenv \
  --bind "${SCRATCH_DIR}:${SCRATCH_DIR}" \
  --bind "${SCRATCH_DIR}/flydsl-cache:/usr/local/lib/python3.14/dist-packages/aiter/jit/flydsl_cache" \
  "${ENV_ARGS[@]}" \
  "${SIF_LOCAL}" \
  vllm serve "${MODEL_DIR}" \
    --served-model-name "${SERVED_MODEL}" \
    --api-key "${VLLM_API_KEY}" \
    --host 0.0.0.0 \
    --port "${PORT}" \
    --trust-remote-code \
    --load-format runai_streamer \
    --model-loader-extra-config '{"distributed":true,"concurrency":8,"memory_limit":8589934592}' \
    --tensor-parallel-size 8 \
    --language-model-only \
    --max-num-seqs 128 \
    --max-num-batched-tokens 4096 \
    --max-model-len 1048576 \
    --gpu-memory-utilization 0.9 \
    --enable-prefix-caching \
    --kv-cache-dtype fp8 \
    --attention-config '{"mla_prefill_backend":"ROCM_AITER_FA"}' \
    --compilation-config '{"cudagraph_mode":"FULL_DECODE_ONLY","custom_ops":["+fused_rms_norm_gated"]}' \
    --enable-auto-tool-choice \
    --tool-call-parser kimi_k3 \
    --reasoning-parser kimi_k3
