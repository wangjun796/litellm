#!/usr/bin/env bash
# LiteLLM 中国版/企业版 ARM64 离线部署助手
# 适用：昇腾服务器 + openEuler + vLLM + Kubernetes（内网，节点无法访问 ghcr.io）
#
# 在本机（能操作 kubectl 且能登录 worker 节点的机器）执行：
#   ./deploy-cn-arm64.sh --archive ./litellm-v1.116.0-cn-arm64.tar.gz \
#       --vllm-url http://vllm.vllm-system.svc.cluster.local:8000/v1
#
# 镜像导入只作用于本机容器运行时；多节点集群需在每台 worker 上执行导入
# （可加 --skip-import 在其余节点跳过导入，或把镜像推到内网 registry）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="${SCRIPT_DIR}/litellm-cn-arm64-offline.yaml"
NAMESPACE="litellm"
ARCHIVE=""
VLLM_URL=""
MASTER_KEY=""
DATABASE_URL=""
SKIP_IMPORT=0

usage() {
    sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --archive)      ARCHIVE="${2:?--archive needs a path}"; shift 2 ;;
        --vllm-url)     VLLM_URL="${2:?--vllm-url needs a URL}"; shift 2 ;;
        --master-key)   MASTER_KEY="${2:?--master-key needs a value}"; shift 2 ;;
        --database-url) DATABASE_URL="${2:?--database-url needs a value}"; shift 2 ;;
        --namespace)    NAMESPACE="${2:?--namespace needs a value}"; shift 2 ;;
        --skip-import)  SKIP_IMPORT=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

SUDO=""
if [ "$(id -u)" -ne 0 ]; then SUDO="sudo"; fi

command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found" >&2; exit 1; }
kubectl cluster-info >/dev/null 2>&1 || { echo "cannot reach the Kubernetes API" >&2; exit 1; }

# --- 1. 校验并导入离线镜像 ---------------------------------------------------
if [ "${SKIP_IMPORT}" -eq 0 ] && [ -n "${ARCHIVE}" ]; then
    [ -f "${ARCHIVE}" ] || { echo "archive not found: ${ARCHIVE}" >&2; exit 1; }
    if [ -f "${ARCHIVE}.sha256" ]; then
        echo "==> verifying sha256"
        ( cd "$(dirname "${ARCHIVE}")" && sha256sum -c "$(basename "${ARCHIVE}").sha256" )
    else
        echo "==> WARNING: ${ARCHIVE}.sha256 not found, skipping checksum verification" >&2
    fi

    TARBALL="$(mktemp --suffix=.tar)"
    trap 'rm -f "${TARBALL}"' EXIT
    echo "==> decompressing ${ARCHIVE}"
    gunzip -c "${ARCHIVE}" > "${TARBALL}"

    if command -v ctr >/dev/null 2>&1 && ${SUDO} ctr -n k8s.io version >/dev/null 2>&1; then
        echo "==> importing into containerd k8s.io namespace"
        ${SUDO} ctr -n k8s.io images import "${TARBALL}"
        ${SUDO} ctr -n k8s.io images ls | grep -F "ghcr.io/wangjun796/litellm:cn-arm64" \
            || echo "WARNING: expected tag not found, check 'ctr -n k8s.io images ls'" >&2
    elif command -v nerdctl >/dev/null 2>&1; then
        echo "==> importing with nerdctl (k8s.io namespace)"
        ${SUDO} nerdctl -n k8s.io load -i "${TARBALL}"
    elif command -v docker >/dev/null 2>&1; then
        echo "==> importing with docker load"
        ${SUDO} docker load -i "${TARBALL}"
    else
        echo "no supported container runtime found (ctr / nerdctl / docker)" >&2
        exit 1
    fi
    rm -f "${TARBALL}"
    trap - EXIT
elif [ "${SKIP_IMPORT}" -eq 0 ]; then
    echo "==> no --archive given; assuming ghcr.io/wangjun796/litellm:cn-arm64 is already present or pullable"
fi

# --- 2. 生成密钥 -------------------------------------------------------------
if [ -z "${MASTER_KEY}" ]; then
    MASTER_KEY="sk-$(openssl rand -hex 32)"
fi
SALT_KEY="sk-$(openssl rand -hex 32)"
if kubectl -n "${NAMESPACE}" get secret litellm-secrets >/dev/null 2>&1; then
    echo "==> existing litellm-secrets found, keeping current keys"
    MASTER_KEY="$(kubectl -n "${NAMESPACE}" get secret litellm-secrets -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)"
    SALT_KEY="$(kubectl -n "${NAMESPACE}" get secret litellm-secrets -o jsonpath='{.data.LITELLM_SALT_KEY}' | base64 -d)"
else
    echo "==> generated LITELLM_MASTER_KEY=${MASTER_KEY} (save it, you will need it for API calls)"
fi

# --- 3. 按需改写清单并 apply --------------------------------------------------
APPLY_FILE="${MANIFEST}"
if [ -n "${VLLM_URL}" ] || [ -n "${DATABASE_URL}" ]; then
    APPLY_FILE="$(mktemp --suffix=.yaml)"
    trap 'rm -f "${APPLY_FILE}"' EXIT
    cp "${MANIFEST}" "${APPLY_FILE}"
    if [ -n "${VLLM_URL}" ]; then
        sed -i "s#api_base: .*#api_base: ${VLLM_URL}#" "${APPLY_FILE}"
        echo "==> vLLM api_base -> ${VLLM_URL}"
    fi
    if [ -n "${DATABASE_URL}" ]; then
        # 在 Secret 的 SALT_KEY 之后插入，避免改动仓库里的清单文件
        if ! grep -q '^  DATABASE_URL:' "${APPLY_FILE}"; then
            sed -i "/^  LITELLM_SALT_KEY:/a\\  DATABASE_URL: \"${DATABASE_URL}\"" "${APPLY_FILE}"
        fi
        echo "==> DATABASE_URL enabled"
    fi
fi

echo "==> kubectl apply"
kubectl apply -f "${APPLY_FILE}"
[ "${APPLY_FILE}" = "${MANIFEST}" ] || { rm -f "${APPLY_FILE}"; trap - EXIT; }

# 用真实密钥覆盖占位符 Secret（不修改仓库里的清单文件）
SECRET_ARGS=(--from-literal="LITELLM_MASTER_KEY=${MASTER_KEY}" --from-literal="LITELLM_SALT_KEY=${SALT_KEY}")
[ -z "${DATABASE_URL}" ] || SECRET_ARGS+=(--from-literal="DATABASE_URL=${DATABASE_URL}")
kubectl -n "${NAMESPACE}" create secret generic litellm-secrets "${SECRET_ARGS[@]}" \
    --dry-run=client -o yaml | kubectl apply -f -

kubectl -n "${NAMESPACE}" rollout restart deploy/litellm >/dev/null
echo "==> waiting for rollout"
kubectl -n "${NAMESPACE}" rollout status deploy/litellm --timeout=300s

cat <<EOF

Done. Verify with:

  kubectl -n ${NAMESPACE} get pods -o wide
  kubectl -n ${NAMESPACE} port-forward svc/litellm 4000:4000 &
  curl -s http://127.0.0.1:4000/health/readiness
  curl -s http://127.0.0.1:4000/v1/chat/completions \\
    -H "Content-Type: application/json" \\
    -H "Authorization: Bearer ${MASTER_KEY}" \\
    -d '{"model":"qwen3-32b","messages":[{"role":"user","content":"你好"}]}'

Admin UI: http://127.0.0.1:4000/ui (中文默认)
EOF
