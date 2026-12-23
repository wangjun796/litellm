# LiteLLM 中国版/企业版 ARM64 镜像：昇腾 + openEuler + vLLM + K8s 部署指南

本目录提供把 `litellm_cn_enterprise_arm64` 分支源码做成 **linux/arm64 容器镜像** 并在内网 K8s 集群落地所需的全部文件。

## 0. 先明确架构边界

| 组件 | 角色 | 是否需要昇腾 NPU |
| --- | --- | --- |
| vLLM（已有部署） | 模型推理，占用昇腾 NPU，暴露 OpenAI 兼容 `/v1` 接口 | 是 |
| LiteLLM Proxy（本镜像） | 纯 CPU 的 API 网关：统一 OpenAI 格式、路由/负载均衡、虚拟 Key、花费统计、中文管理台 | 否 |

- 镜像是 **linux/arm64**，基础镜像为 Wolfi（musl/apk）；容器镜像与宿主机发行版解耦，openEuler 只需有 arm64 容器运行时（containerd / Docker / cri-o）即可，**无需在宿主机安装 Python 或 CANN**。
- 本镜像**不包含 vLLM、不包含 CANN/驱动**，也不做 NPU 设备挂载；NPU 由 vLLM 侧负责。
- 本分支已默认解锁企业版功能、管理台默认中文。

## 1. 目录与构建链路

| 路径 | 作用 |
| --- | --- |
| `litellm/deploy/docker/Dockerfile` | 多阶段构建（uv 锁文件依赖 → Rust bridge → Next.js 管理台 → Prisma → 精简运行态），产出 linux/arm64 镜像 |
| `.github/workflows/build-arm64-image.yml` | push 到分支后由 `ubuntu-24.04-arm` 原生构建，推送 GHCR 并**发布离线镜像 Release** |
| `litellm/deploy/kubernetes/litellm-cn-arm64-offline.yaml` | **离线/内网推荐清单**：`IfNotPresent`、无数据库也能跑、金丝雀健康探针 |
| `litellm/deploy/kubernetes/litellm-cn-arm64.yaml` | 在线清单（要求可达 ghcr.io 与 PostgreSQL） |
| `litellm/deploy/kubernetes/deploy-cn-arm64.sh` | 一键校验+导入镜像+生成密钥+apply+验证 |

镜像 tag：`ghcr.io/wangjun796/litellm:cn-arm64`（另有 `:cn-arm64-<7位sha>` 固定版本 tag）。
离线包 Release：`https://github.com/wangjun796/litellm/releases/tag/image-v<version>-cn-arm64`，asset 为 `litellm-v<version>-cn-arm64.tar.gz`（gzip 的 docker-archive）与 `.sha256`。

> 集群能上外网时，可跳过第 2、3 步，直接让节点拉取 GHCR 镜像并使用 `litellm-cn-arm64.yaml`。

## 2. 获取并校验离线镜像包

在能上网的机器：

```sh
# 从 Release 页面下载（或 gh 命令）
gh release download image-v1.116.0-cn-arm64 \
  --repo wangjun796/litellm \
  --pattern 'litellm-*-cn-arm64.tar.gz*'

echo "<Release 中给出的 sha256>  litellm-v1.116.0-cn-arm64.tar.gz" | sha256sum -c -
# 或已下载 .sha256 文件： sha256sum -c litellm-v1.116.0-cn-arm64.tar.gz.sha256
```

把 `.tar.gz` 与 `.sha256` 传到每台 K8s worker 节点（openEuler）。

## 3. 在 worker 节点导入镜像

**containerd（K8s 默认，必须导入 `k8s.io` namespace）：**

```sh
gunzip -c litellm-v1.116.0-cn-arm64.tar.gz > litellm-image.tar
sudo ctr -n k8s.io images import litellm-image.tar
sudo ctr -n k8s.io images ls | grep litellm
# 期望看到 ghcr.io/wangjun796/litellm:cn-arm64
# 若没有 tag： sudo ctr -n k8s.io images import --base-name ghcr.io/wangjun796/litellm:cn-arm64 litellm-image.tar
```

**Docker / nerdctl：**

```sh
gunzip -c litellm-v1.116.0-cn-arm64.tar.gz | sudo docker load
# 或： sudo nerdctl -n k8s.io load -i litellm-image.tar
```

**节点较多时更省事的做法**（在有外网的跳板机执行一次）：

```sh
docker pull ghcr.io/wangjun796/litellm:cn-arm64
docker tag ghcr.io/wangjun796/litellm:cn-arm64 registry.internal/litellm:cn-arm64
docker push registry.internal/litellm:cn-arm64
# 然后把清单里的 image 换成 registry.internal/litellm:cn-arm64
```

> k3s 若使用自带 containerd，可用 `sudo k3s ctr images import litellm-image.tar`。
> 用 Docker 作为 K8s 运行时时 `docker load` 即可；用 containerd 时**只做 docker load 不会生效**。

## 3.5 完整离线包（DCE 5.0 / Kangaroo 上传推荐）

Release 中另有 **`litellm-cn-arm64-offline-bundle.tar.gz`**，是经典 **docker-archive** 格式（非 OCI 布局），老版本 `docker load`、DCE 5.0（Kangaroo）镜像仓库的"上传镜像"入口均可直接识别，单包含两个镜像：

| 镜像 | 用途 |
| --- | --- |
| `ghcr.io/wangjun796/litellm:cn-arm64` | LiteLLM 网关本体（基础镜像 Wolfi 的层已含在内，无需另拉任何镜像） |
| `docker.io/library/postgres:16-alpine` | 管理台/组织/花费统计所需的 PostgreSQL（内网无数据库时集群内自建） |

```sh
# 校验
sha256sum -c litellm-cn-arm64-offline-bundle.tar.gz.sha256

# 老 docker：一次加载两个镜像
gunzip -c litellm-cn-arm64-offline-bundle.tar.gz | docker load

# containerd 节点：先解出 tar 再导入
gunzip -c litellm-cn-arm64-offline-bundle.tar.gz > offline-bundle.tar
ctr -n k8s.io images import offline-bundle.tar

# DCE 5.0 上传：解出内层 .tar 后在"镜像仓库 -> 上传"处选择；
# 或 docker load 后 docker tag 成 DCE 仓库地址再 docker push（最稳）
```

> 说明：镜像是分层文件系统，`docker save` 出来的归档始终包含基础镜像的全部层，**不存在需要单独下载的"基础镜像"**。若之前的 OCI 布局包在某个工具里导入异常，用本 docker-archive 包即可。

内网没有现成 PostgreSQL 时，导入本包后可直接 `kubectl apply -f litellm/deploy/kubernetes/postgres-cn-arm64.yaml` 在集群内起一个单实例库（改好 Secret 里的密码与 StorageClass），再把 `DATABASE_URL: postgresql://litellm:<密码>@postgres.litellm.svc:5432/litellm` 填入 litellm-secrets。

## 3.6 All-in-one 单镜像（一个 tar 只含一个镜像，内置 PostgreSQL）

如果镜像仓库的上传入口一个包只允许一个镜像，直接用 all-in-one 包，一次上传即可，
镜像内部自带 PostgreSQL，不再需要单独的 postgres 包或外部数据库：

```sh
# 下载（Release: image-v1.116.0-cn-arm64）
#   litellm-cn-arm64-allinone.tar.gz  仅含 ghcr.io/wangjun796/litellm:cn-arm64-allinone
gunzip -c litellm-cn-arm64-allinone.tar.gz > allinone.tar
# DCE 5.0：控制台"镜像仓库 -> 上传"选择 allinone.tar
# 或节点导入： sudo ctr -n k8s.io images import allinone.tar
```

部署清单换成 `litellm/deploy/kubernetes/litellm-cn-arm64-allinone.yaml`
（Secret 里必须设置 `POSTGRES_PASSWORD`；数据库数据在 `/var/lib/litellm-pg`，
清单已配 PVC，Pod 重建数据不丢）。

说明：`ghcr.io/wangjun796/litellm:cn-arm64` 本体其实已经是自包含的完整镜像
（31 层里包含全部基础镜像内容），postgres 只是可选的外部数据库服务，
不是它的运行依赖；all-in-one 只是把两者装进同一个容器方便离线交付。

## 4. 配置

编辑 `litellm-cn-arm64-offline.yaml` 的 ConfigMap，把 `api_base` 指向集群内 vLLM 服务：

```sh
kubectl get svc -A | grep -i vllm
# api_base: http://<vllm-svc>.<namespace>.svc.cluster.local:8000/v1
# litellm_params.model: openai/<vLLM 启动时的 --served-model-name>
```

密钥（`LITELLM_MASTER_KEY` 必须改，`LITELLM_SALT_KEY` 必须固定保存，否则重启后已加密凭据失效）：

```sh
LITELLM_MASTER_KEY=sk-$(openssl rand -hex 32)
LITELLM_SALT_KEY=sk-$(openssl rand -hex 32)
```

`DATABASE_URL` 为**可选**：不填则以无数据库模式启动，网关功能正常；需要管理台登录、虚拟 Key、组织/花费跟踪时，在 Secret 中取消注释并填入可达的 PostgreSQL。

## 5. 部署

**方式 A：一键脚本**（自动校验 sha256、导入本机镜像、生成密钥、改 vLLM 地址、apply、等待 rollout）：

```sh
chmod +x litellm/deploy/kubernetes/deploy-cn-arm64.sh
litellm/deploy/kubernetes/deploy-cn-arm64.sh \
  --archive ./litellm-v1.116.0-cn-arm64.tar.gz \
  --vllm-url http://vllm.vllm-system.svc.cluster.local:8000/v1 \
  --database-url 'postgresql://user:pass@pg.litellm.svc:5432/litellm'   # 可选
```

多节点时先在每台 worker 手动导入，再在控制节点加 `--skip-import` 执行脚本。

**方式 B：手动 apply**

```sh
kubectl apply -f litellm/deploy/kubernetes/litellm-cn-arm64-offline.yaml
kubectl -n litellm rollout status deploy/litellm
# 用真实密钥覆盖占位符
kubectl -n litellm create secret generic litellm-secrets \
  --from-literal=LITELLM_MASTER_KEY="$LITELLM_MASTER_KEY" \
  --from-literal=LITELLM_SALT_KEY="$LITELLM_SALT_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n litellm rollout restart deploy/litellm
```

## 6. 验证

```sh
kubectl -n litellm get pods -o wide
kubectl -n litellm port-forward svc/litellm 4000:4000 &

curl -s http://127.0.0.1:4000/health/readiness
curl -s http://127.0.0.1:4000/v1/models -H "Authorization: Bearer $LITELLM_MASTER_KEY"
curl -s http://127.0.0.1:4000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -d '{"model":"qwen3-32b","messages":[{"role":"user","content":"你好"}]}'
```

管理台：`http://127.0.0.1:4000/ui`（默认中文）。无 Ingress/LB 时把 Service 的 `type` 改成 `NodePort` 并设 `nodePort: 30400`。

## 7. 常见问题

| 现象 | 原因与处理 |
| --- | --- |
| `ImagePullBackOff` / `ErrImageNeverPull` | 节点没导入镜像或导入到了错误的 namespace；确认 `ctr -n k8s.io images ls`，且清单为 `imagePullPolicy: IfNotPresent` |
| `exec format error` | 拉成了 amd64 镜像；确认 `docker image inspect --format '{{.Architecture}}'` 为 `arm64` |
| 就绪探针一直失败 | 常为 `DATABASE_URL` 指向不可达的 PostgreSQL；先去掉该变量以无数据库模式启动，或检查网络策略/安全组 |
| 调用 vLLM 报 404 / 模型不存在 | `api_base` 缺少 `/v1` 后缀，或 `litellm_params.model` 与 vLLM 的 `--served-model-name` 不一致 |
| 需要多副本 | `kubectl -n litellm scale deploy/litellm --replicas=3`；启用数据库后建议共用一个 PostgreSQL |
| 日志出现 Slack 告警相关报错 | 离线清单已去掉 `alerting: ["slack"]`；如自定义配置需要告警，请同时提供 `SLACK_WEBHOOK_URL` |
