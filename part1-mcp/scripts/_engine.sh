#!/usr/bin/env bash
# =============================================================================
# 容器引擎适配层 —— 让同一套脚本同时跑在 docker 与 podman 上
#
# 用法（在被 source 的脚本里）：
#     source "$(dirname "${BASH_SOURCE[0]}")/_engine.sh"
#     $CE ps                       # 任意容器命令
#     $COMPOSE "${FILES[@]}" up -d # 任意 compose 命令
#
# 为什么需要这一层，而不是"直接把 docker 换成 podman"：
#   podman 的 CLI 与 docker 高度兼容（ps / inspect -f / logs / exec / network
#   inspect --format / image inspect / run / build 全部同参数，实测于 podman 5.8），
#   真正要处理的差异只有四处：
#     1. 可执行文件不同（docker vs podman）
#     2. compose 不是内置的：podman 要靠 provider（podman compose 或 podman-compose），
#        而且 provider 不同，容器命名规则不同（aiops-x-1 vs aiops_x_1）
#     3. rootless podman 的 API socket 在用户级 systemd 下
#     4. 企业 SELinux 机器上 bind mount 需要标签（见 eng_selinux_note）
#
# 强制选型：AIOPS_ENGINE=docker 或 AIOPS_ENGINE=podman
# =============================================================================

# 不设 -e：本文件被 source 进调用方，不能改变调用方的错误处理行为。

ENG_KIND=""          # docker | podman
ENG_ROOTLESS=0       # 仅 podman 有意义
ENG_COMPOSE_KIND=""  # compose-v2 | podman-compose-go | podman-compose-py
ENG_SELINUX=""       # Enforcing | Permissive | Disabled | ""
ENG_WARNINGS=()

_eng_die() { echo "❌ $*" >&2; exit 1; }

# 探测并设置 $CE / $COMPOSE。任何脚本在做实际动作前先调它一次。
eng_detect() {
  local want="${AIOPS_ENGINE:-auto}"
  local has_d=0 has_p=0

  command -v docker >/dev/null 2>&1 && has_d=1
  command -v podman >/dev/null 2>&1 && has_p=1

  if [[ "$want" == "auto" ]]; then
    # 两个都装时优先 docker（它的组合在 CI 里验证得最久）。
    # 但 docker 装了却没起 daemon（常见于只装了 docker-cli 的机器）不算可用，
    # 否则会报 "Cannot connect to the Docker daemon" 而把真正可用的 podman 挡在外面。
    if [[ $has_d == 1 ]] && docker info >/dev/null 2>&1; then
      want=docker
    elif [[ $has_p == 1 ]]; then
      want=podman
    elif [[ $has_d == 1 ]]; then
      want=docker
    else
      _eng_die "既没有 docker 也没有 podman。
   装一个即可（二选一）：
     Rocky/RHEL/麒麟:  sudo dnf install -y podman
     Debian/Ubuntu:    sudo apt install -y podman
     docker:           见 https://docs.docker.com/engine/install/
   装完重跑本脚本。"
    fi
  fi

  case "$want" in
    docker)
      [[ $has_d == 1 ]] || _eng_die "AIOPS_ENGINE=docker，但找不到 docker 命令"
      docker info >/dev/null 2>&1 || _eng_die "docker 装了但连不上 daemon。
   启动：sudo systemctl start docker
   权限：sudo usermod -aG docker \$USER（然后重新登录）"
      CE=docker
      ENG_KIND=docker
      if docker compose version >/dev/null 2>&1; then
        COMPOSE="docker compose"
        ENG_COMPOSE_KIND=compose-v2
      elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE="docker-compose"
        ENG_COMPOSE_KIND=compose-v1
      else
        _eng_die "docker 缺少 compose。装 docker-compose-plugin
   （docker compose version 失败，docker-compose 命令也不存在）"
      fi
      ;;

    podman)
      [[ $has_p == 1 ]] || _eng_die "AIOPS_ENGINE=podman，但找不到 podman 命令"
      CE=podman
      ENG_KIND=podman
      if [[ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" == "true" ]]; then
        ENG_ROOTLESS=1
      fi

      # compose provider 三选一。注意 podman 5 自带 `podman compose` 子命令，
      # 但它只是个转发器 —— 真正的 provider 缺失时，`podman compose version`
      # 会失败，所以这条探测是有效的。
      if podman compose version >/dev/null 2>&1; then
        COMPOSE="podman compose"
        ENG_COMPOSE_KIND=podman-compose-go
        # podman 5 每次调用 provider 都会往输出里插一行
        #   >>>> Executing external compose provider "..." <<<<
        # 这行进了 stdout 会污染 "$(...)" 捕获的结果（check-llm.sh 的 --alias
        # 曾因此报"无法判定"）。官方开关在 5.5+ 提供。
        export PODMAN_COMPOSE_WARNING_LOGS=false
        _eng_start_podman_socket
      elif command -v podman-compose >/dev/null 2>&1; then
        COMPOSE="podman-compose"
        ENG_COMPOSE_KIND=podman-compose-py
      else
        _eng_die "podman 缺少 compose provider，两种都没有：
     podman compose version      → 失败
     podman-compose --version    → 命令不存在

   有网的机器上二选一：
     sudo dnf install -y podman-compose        # Rocky/RHEL（需 EPEL）
     sudo pip3 install podman-compose          # 通用，纯 Python，约 2MB
     sudo dnf install -y docker-compose-plugin # 让 podman compose 找到 go 版 provider

   完全离线的机器：找一台有网的机器执行
     pip3 download podman-compose -d ./pkg && 拷过来 pip3 install --no-index -f ./pkg podman-compose"
      fi
      ;;

    *) _eng_die "AIOPS_ENGINE=$want 不认识，只能是 docker / podman / auto" ;;
  esac

  _eng_detect_selinux
}

# podman compose 走的是 Docker API 兼容层，需要 API socket 存在。
# rootful 在 /run/podman/podman.sock（podman.socket 系统级单元）；
# rootless 在 $XDG_RUNTIME_DIR/podman/podman.sock（用户级单元）。
# 起不来不致命（provider 可能自己拉起了 socket），所以只提示不退出。
_eng_start_podman_socket() {
  if [[ -S /run/podman/podman.sock ]] || [[ -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock" ]]; then
    return 0
  fi
  if [[ $ENG_ROOTLESS == 1 ]]; then
    systemctl --user start podman.socket >/dev/null 2>&1 || true
  else
    systemctl start podman.socket >/dev/null 2>&1 || true
  fi
}

_eng_detect_selinux() {
  if command -v getenforce >/dev/null 2>&1; then
    ENG_SELINUX="$(getenforce 2>/dev/null || echo "")"
  fi
}

# SELinux 是 podman 与 docker 之间最容易被忽略的差异：
# docker 默认不管标签（很多发行版的 docker 甚至是 Disabled），
# podman 在 Enforcing 下 bind mount 宿主文件到容器，容器里读会 Permission denied，
# 而日志往往只说"配置文件不存在"或"权限不足"，指向的不是真正原因。
# 这里给调用方一句可执行的话，而不是让它在 40 行日志里猜。
eng_selinux_note() {
  [[ "$ENG_SELINUX" == "Enforcing" ]] || return 0
  echo "  ⚠ SELinux=Enforcing：容器挂载宿主目录需要文件标签。"
  echo "    若看到 'Permission denied' 且路径明明存在，用以下任一种："
  echo "      a) 部署目录打标： sudo chcon -Rt container_file_t $(pwd)"
  echo "      b) 临时关标签：   AIOPS_SELINUX_DISABLE=1 bash scripts/deploy.sh"
  echo "        （等效于给容器加 --security-opt label=disable）"
}

# 打印一行引擎摘要，部署开始时显示，出问题时第一眼就能确认跑在哪个引擎上
eng_banner() {
  local extra=""
  [[ "$ENG_KIND" == "podman" ]] && extra=" (rootless=$([[ $ENG_ROOTLESS == 1 ]] && echo yes || echo no))"
  echo "  引擎：$ENG_KIND$extra  compose：$COMPOSE  [$ENG_COMPOSE_KIND]"
}

# service 名 → 容器 ID。不要用 `$CE ps` 过滤名字：
# docker compose 生成 aiops-litellm-1，podman-compose（python 版）生成 aiops_litellm_1，
# 硬编码容器名会在换 provider 后集体失效。让 compose 自己回答最稳。
# 用法： cid litellm   →   容器 ID（找不到则空）
eng_cid() {
  local svc="$1" cid=""
  cid=$($COMPOSE ${FILES[@]+"${FILES[@]}"} ps -q "$svc" 2>/dev/null | grep -E '^[0-9a-f]{12,64}$' | head -1 || true)
  if [[ -z "$cid" ]]; then
    cid=$($CE ps -aq --filter "label=com.docker.compose.service=${svc}" 2>/dev/null | head -1 || true)
  fi
  if [[ -z "$cid" ]]; then
    cid=$($CE ps -aq --filter "name=${svc}" 2>/dev/null | head -1 || true)
  fi
  printf '%s' "$cid"
}
