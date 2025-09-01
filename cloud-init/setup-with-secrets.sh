#!/bin/bash
set -e

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting VLLM setup script with AWS Secrets Manager"

# Verify NVIDIA is working (should already be installed in custom AMI)
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Verifying NVIDIA drivers"
nvidia-smi

# Install AWS CLI
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Installing AWS CLI"
apt-get update
apt-get install -y unzip curl
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
unzip -q awscliv2.zip
./aws/install --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli --update
rm -rf awscliv2.zip aws

# Clone and setup VLLM
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Cloning VLLM repository"
git clone https://github.com/Tandemn-Labs/tandemn-vllm.git
cd tandemn-vllm
git checkout model-loading-speedup


# Clone and setup LMCache
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Cloning LMCache repository"
cd experimental_code
git clone https://github.com/LMCache/LMCache.git
cd LMCache
git checkout v0.2.1
cd ../../..

# Install UV package manager
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Installing UV"
curl -LsSf https://astral.sh/uv/install.sh | sh

# Setup Python environment and start machine runner
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Setting up Python environment"
cd tandemn-vllm
export PATH="/root/.local/bin:$PATH"
uv venv -p 3.12
. .venv/bin/activate

unset LD_LIBRARY_PATH || true
export LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu

uv pip install -r requirements.peer.txt

# Build LMCache
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Building LMCache"
cd experimental_code/LMCache
if ! command -v nvcc >/dev/null 2>&1; then
  echo "ERROR: nvcc not found; install nvidia-cuda-toolkit." >&2
  exit 1
fi
NVCC_PATH="$(readlink -f "$(command -v nvcc)")"
CUDA_HOME="$(dirname "$(dirname "$NVCC_PATH")")"
export CUDA_HOME TORCH_CUDA_HOME="$CUDA_HOME"
export CUDACXX="$CUDA_HOME/bin/nvcc" NVCC="$CUDA_HOME/bin/nvcc"
export PATH="$CUDA_HOME/bin:$PATH"

python setup.py clean --all || true
rm -f lmcache/c_ops*.so || true
rm -rf build *.egg-info lmcache/**/__pycache__ || true

uv pip install -e . --no-build-isolation --no-deps -v

python - <<'PY'
import torch, lmcache
import lmcache.c_ops as _c
print("LMCache OK | torch:", torch.__version__, "| CUDA:", torch.version.cuda)
PY
cd ../..

# Create .env file from AWS Secrets Manager
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Creating .env file from AWS Secrets Manager"

# Fetch secrets from AWS Secrets Manager
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Fetching secrets from AWS Secrets Manager"
SECRETS=$(aws secretsmanager get-secret-value --secret-id tandemn-vllm-env --query SecretString --output text)

# Create .env file with secrets and dynamic SERVER_HOST
cat > .env << EOF
# Server settings
SERVER_HOST=${server_host}
SERVER_PORT=8000

# Environment variables from AWS Secrets Manager
$SECRETS
EOF
echo "Environment file created from AWS Secrets Manager"

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Starting machine runner"
nohup .venv/bin/python -m src.machine_runner > /var/log/machine_runner.log 2>&1 &
echo $! > /var/run/machine_runner.pid

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Setup completed - machine runner started"
