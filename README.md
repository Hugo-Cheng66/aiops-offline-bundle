# AIOps 拆分部署方案（Part 1: MCP + sync-worker / Part 2: 其他所有）

本目录将整套 AIOps 平台彻底解耦为**两个独立 Compose 工程 + 两份独立离线包**，专为**公司内网已有定制版 LiteLLM（不想重装）**以及**单机分开启停 / 双机分机部署**场景设计。

---

## 一、两部分职责与端口隔离

| 模块 | Compose 工程名 | 包含服务 | 默认宿主机端口 | 离线镜像体积 | 说明 |
| :--- | :--- | :--- | :---: | :---: | :--- |
| **Part 1：`part1-mcp/`**<br>（所有 MCP + `sync-worker`） | `aiops-mcp` | `mcp-caddy`、`mcp-postgres`（仅 `aiops` 缓存库）、`glpi-mcp`、`sync-worker`、可选 `wazuh-mcp` + `mcp-redis` | HTTPS `9443`<br>Metrics `127.0.0.1:9101` | **~178 MB**（含可选 Redis 约 ~198 MB） | **100% 独立自包含**，不依赖外部 Postgres，不与现有 LiteLLM 冲突 |
| **Part 2：`part2-platform/`**<br>（其他所有） | `aiops-platform` | 默认：`open-webui` + `platform-caddy`（直连你现有定制 LiteLLM）；<br>可选 `--with-litellm`：`litellm` + `platform-postgres` + `platform-redis` | HTTPS `8443` | 仅 WebUI：~1.44 GB<br>全套含 LiteLLM：~2.1 GB | **默认不启动内置 LiteLLM**，完全保护你已定制好的 LiteLLM |

> **关键设计**：`aiops-mcp`（Part 1）与 `aiops-platform`（Part 2）使用完全独立的 Compose 项目名、Docker/Podman 网络名、数据卷名与宿主机端口（`9443` vs `8443`），**既可装在同一台机器上（与现有 LiteLLM 共存），也可分装在两台不同内网服务器上**。

---

## 二、典型部署路径（复用你已有的定制 LiteLLM）

### 场景 1：公司已有定制 LiteLLM + 已有 Open WebUI → **只需部署 Part 1！**

1. 拷贝并解压 **Part 1 离线包**（仅 ~178 MB），运行 `bash install-part1-mcp.sh /opt/aiops-mcp`；
2. 配置 `/opt/aiops-mcp/part1-mcp`：
   ```bash
   cd /opt/aiops-mcp/part1-mcp
   bash scripts/gen-env-secrets.sh
   # 如 GLPI 为企业内部 CA HTTPS，把企业 CA 放进 ./ca/corp-ca.crt
   # 编辑 .env：填 MCP_EXTRA_SAN_IP=<本机IP>、GLPI_HOST_NAME、GLPI_HOST_IP、GLPI_CA_BUNDLE=/opt/ca/corp-ca.crt
   # 编辑 env/glpi-mcp.env：填 GLPI_BASE_URL、GLPI_APP_TOKEN、GLPI_USER_TOKEN
   bash scripts/deploy-mcp.sh
   ```
3. 把 Part 1 生成的 `caddy/certs/internal-ca.crt` 导入你现有 Open WebUI 的 CA 信任链，在现有 Open WebUI 后台添加外部 MCP：
   - **Type**：`MCP (Streamable HTTP)`
   - **URL**：`https://<Part1_HOST_IP>:9443/glpi/mcp`
   - **Auth**：`Bearer` + `part1-mcp/.env` 中的 `GLPI_MCP_GATEWAY_TOKEN`

### 场景 2：公司已有定制 LiteLLM，但需要全新 Open WebUI → **部署 Part 1 + Part 2（默认模式）**

1. 先按上面步骤部署 **Part 1**；
2. 解压 **Part 2 离线包**，执行 `bash install-part2-platform.sh /opt/aiops-platform`；
3. 把 Part 1 的 `caddy/certs/internal-ca.crt` 拷贝到 `/opt/aiops-platform/part2-platform/ca/mcp-ca.crt`（如有企业内部 CA 也放进 `ca/` 目录）；
4. 编辑 `/opt/aiops-platform/part2-platform/.env`，只填你**已有 LiteLLM** 的地址和 Key：
   ```bash
   cd /opt/aiops-platform/part2-platform
   bash scripts/gen-env-secrets.sh
   # 编辑 .env：
   #   PLATFORM_EXTRA_SAN_IP=<本机IP>
   #   OPENAI_API_BASE_URL=http(s)://<你现有LiteLLM地址>/v1
   #   OPENAI_API_KEY=<你现有LiteLLM Key>
   bash scripts/deploy-platform.sh
   ```
   *(默认不加 `--with-litellm`，绝不启动内置 LiteLLM/Postgres/Redis，你的定制 LiteLLM 零改动！)*

### 场景 3：全新环境连 LiteLLM 也要新建 → **Part 1 + Part 2（`--with-litellm`）**

```bash
cd /opt/aiops-platform/part2-platform
# 在 .env 中填 OPENAI_API_BASE_URL=http://litellm:4000/v1、OPENAI_API_KEY=<LITELLM_MASTER_KEY>、LLM_BASE_URL/LLM_API_KEY/LLM_MODEL
bash scripts/deploy-platform.sh --with-litellm
```
