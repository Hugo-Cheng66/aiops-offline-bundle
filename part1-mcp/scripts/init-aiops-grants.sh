#!/bin/bash
# =============================================================================
# aiops 库内授权（30-）
#
# 为什么必须独立成文件、且用 30- 前缀：
#
#   20-aiops.sql 里的三条内容对**执行时机**极敏感：
#     ① ALTER DEFAULT PRIVILEGES —— 只对未来建的表生效
#     ② DO 块 "MCP 不可读 sync_state"  —— to_regclass() 为 NULL 时静默跳过
#     ③ DO 块 "report_job 是唯一写例外" —— 同上
#
#   而 initdb.d 的字母序只排「脚本之间」的顺序。原先把 20-aiops.sql
#   塞在 10-init.sh 内部串行执行，15-schema.sh 就只能排在它后面，形成
#   10 → 20（授权）→ 15（建表）：三条全部落空，且**初始化零报错**。
#   2026-10-20 实测日志确认了这个顺序。
#
#   现在顺序由文件名决定：
#       10-init.sh      角色 / 双库 / CONNECT 隔离
#       15-schema.sh    建表（owner=asset_cache_rw）
#       30-aiops.sh     本文件：授权 + 例外规则（此时表已存在，全部命中）
#
# 本脚本必须能证明自己生效了，所以末尾做一次实测断言：
# 用 glpi_mcp 身份尝试读 sync_state，**必须被拒**。
# 只写 GRANT/REVOKE 而不实测，是本项目已经踩过一次的"假保护"。
# =============================================================================

set -u

fail() {
    echo "FATAL(aiops-grants): $*" >&2
    echo "  容器退出是期望行为 —— 宁可起不来，也不要起一个「表在、保护不在」的库。" >&2
    exit 1
}

AIOPS_DB="aiops"

echo "==> 30-aiops.sh：库内授权（GRANT / 例外规则 / 会话超时）"

# ---- 1. 前置：表必须已建好，否则本脚本的三条全部会静默失效 ---------------
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$AIOPS_DB" --no-psqlrc -tAc "
DO \$\$
DECLARE n INT;
BEGIN
    SELECT count(*) INTO n
      FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
     WHERE ns.nspname = 'public' AND c.relkind IN ('r','p')
       AND c.relname IN ('asset','net_device','software','net_iface','disk',
                         'sync_state','sync_epoch','report_job','audit_log');
    IF n <> 9 THEN
        RAISE EXCEPTION '授权前置失败：aiops 库只有 % 张表（期望 9）—— 15-schema.sh 未成功', n;
    END IF;
END
\$\$;
" || fail "表不存在，拒绝继续（否则授权会静默落空）"

# ---- 2. 执行 20-aiops.sql ------------------------------------------------
# 该文件内部有 \connect aiops，故此处以 postgres 库连接即可。
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres --no-psqlrc \
    -f /opt/init/20-aiops.sql || fail "20-aiops.sql 执行失败"

# ---- 3. 实测断言：保护到底生效了没有 -------------------------------------
# 不信任"我写了 REVOKE"，只信任"尝试被拒"。
#
# ⚠ 两条必须遵守的写法，否则断言会说谎：
#
#   ① 不能加 -h 127.0.0.1
#      initdb 阶段 entrypoint 起的临时实例是 `-c listen_addresses=''` ——
#      只监听 unix socket，**不监听 TCP**。加 -h 127.0.0.1 会连不上，
#      而 fail() 只看退出码，就会把"连不上"报成"权限不足"。
#      2026-10-20 实际踩到：日志写"GRANT SELECT 未生效"，实际是连不上。
#      （TCP 路径的密码认证由 test-pg-permissions.sh 在容器起来后另测。）
#
#   ② 不能把 stderr 丢进 /dev/null
#      必须区分三种结果：成功 / permission denied / 其他错误。
#      其他错误（连不上、库不存在、语法错）一律单独 fail 并打印原文，
#      否则排查方向会跑到 GRANT 上去。
#
# 用法：assert_sql <allow|deny> <说明> <SQL>
assert_sql() {
    local want="$1" desc="$2" sql="$3"
    local out rc
    out=$(psql -U glpi_mcp -d "$AIOPS_DB" -tAc "$sql" 2>&1)
    rc=$?

    if [ "$want" = "allow" ]; then
        if [ $rc -ne 0 ]; then
            fail "$desc —— 期望允许，实际失败：$(echo "$out" | head -1)"
        fi
    else
        if [ $rc -eq 0 ]; then
            fail "$desc —— 期望被拒，实际成功执行了（保护未生效）"
        fi
        # 必须是"权限不足"，不能是别的错误碰巧返回非 0
        case "$out" in
            *"permission denied"*) : ;;
            *) fail "$desc —— 被拒了，但原因不是权限不足：$(echo "$out" | head -1)" ;;
        esac
    fi
    echo "      [$want] $desc"
}

echo "==> 实测断言（以 glpi_mcp 身份，验证 4 条权限边界）"

# 3.1 能读资产表 —— 若失败，说明 GRANT SELECT ON ALL TABLES 没生效
assert_sql allow "读 asset 表"            "SELECT count(*) FROM asset"

# 3.2 不能读 sync_state —— 例外一（MCP 不与 sync-worker 内部实现耦合）
assert_sql deny  "禁读 sync_state"        "SELECT 1 FROM sync_state LIMIT 1"

# 3.3 不能写资产表 —— 单向镜像的底线
assert_sql deny  "禁写 asset 表"          "INSERT INTO asset(glpi_id,name,glpi_date_mod) VALUES (1,'x',now())"

# 3.4 不能建表 —— 运行角色不得常驻 DDL 权限
assert_sql deny  "禁建表"                 "CREATE TABLE _probe(id int)"

# 3.5 能写 report_job —— 例外二（唯一的写白名单）
#     没有这条，报表功能会整体不可用，而其他 3 条全绿 —— 最难发现的那类
assert_sql allow "可写 report_job"        "INSERT INTO report_job(report_type, expires_at) VALUES ('_probe', now())"

# 清理探针数据
psql -U glpi_mcp -d "$AIOPS_DB" -tAc "DELETE FROM report_job WHERE report_type = '_probe'" >/dev/null 2>&1 || true

echo "==> 30-aiops 完成：5 条权限断言全部通过"
echo "      读资产 ✓  禁读 sync_state ✓  禁写资产 ✓  禁建表 ✓  可写 report_job ✓"
