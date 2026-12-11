#!/bin/bash
# =============================================================================
# 建表入口（schema）
#
# 顺序：10-init.sh（角色/库）→ 15-schema.sh（本文件，建表）→ 20-aiops.sh（授权）
#
# 为什么建表要单独一个脚本、且排在授权之前：
#
#   20-aiops.sql 里的 `ALTER DEFAULT PRIVILEGES ... GRANT SELECT ... TO asset_cache_ro`
#   只对**此后创建的表**生效。若表在它之后才建，那条语句没问题；
#   但本项目选择让表在它之前建好（便于 20 里的例外规则命中真实表），
#   于是 20 必须额外补一条 `GRANT SELECT ON ALL TABLES`（已补）。
#
#   反过来如果表建在 20 之后，20 里的 DO 块（sync_state 不可读、report_job 可写）
#   全部 `to_regclass(...) IS NULL` 静默跳过 —— 表建出来了，例外规则一条没生效，
#   而初始化全程零报错。这是"假保护"，比没写更危险。
#
#   → 结论：表必须先建。本文件占 15，就是为了固定在 20 之前。
# =============================================================================

set -u

fail() {
    echo "FATAL(schema): $*" >&2
    echo "  容器退出是期望行为 —— 宁可起不来，也不要起一个没有表的库。" >&2
    exit 1
}

DB="${POSTGRES_DB:-postgres}"
# postgres 库是 entrypoint 建的默认库；业务库 aiops 由 10-init.sql 建
AIOPS_DB="aiops"

echo "==> 15-schema.sh 前置：确认 ${AIOPS_DB} 库与 asset_cache_rw 角色存在"

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$DB" --no-psqlrc -tAc "
DO \$\$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = '${AIOPS_DB}') THEN
        RAISE EXCEPTION '库 ${AIOPS_DB} 不存在 —— 10-init.sql 未成功执行';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'asset_cache_rw') THEN
        RAISE EXCEPTION '角色 asset_cache_rw 不存在 —— 10-init.sql 未成功执行';
    END IF;
END
\$\$;
" || fail "前置检查失败"

# ---- 扩展（需要超级用户，故在 SET ROLE 之前、以 POSTGRES_USER 执行）--------
# pg_trgm：模糊搜索。缺了它，idx_asset_name_trgm 这类索引直接建不出来，
#           表现为"用户输入半截机器名搜不到"，而不是报错。
echo "==> 安装扩展 pg_trgm / btree_gin（库：${AIOPS_DB}）"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$AIOPS_DB" --no-psqlrc -c "
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS btree_gin;
" || fail "扩展安装失败"

# ---- 建表权：只给 asset_cache_rw，不给运行角色常驻 DDL 权限 ----------------
# 表 owner 是 asset_cache_rw（NOLOGIN 组角色），glpi_sync 只是它的成员。
# 这样"谁能改表结构"与"谁能跑同步"在角色层面是分开的两件事。
echo "==> 授予 asset_cache_rw 在 public schema 的建表权（仅组角色，非登录角色）"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$AIOPS_DB" --no-psqlrc -c "
GRANT USAGE, CREATE ON SCHEMA public TO asset_cache_rw;
" || fail "授予建表权失败"

# ---- 建表 ----------------------------------------------------------------
# 10-schema.sql 内部第一句是 SET ROLE asset_cache_rw，
# 因此最终 owner 是 asset_cache_rw 而非 POSTGRES_USER。
echo "==> 10-schema.sql（9 张表 + 索引 + 约束 + 自检）"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$AIOPS_DB" --no-psqlrc \
    -f /opt/init/10-schema.sql || fail "10-schema.sql 执行失败"

# ---- 独立复核：表真的建在 aiops 库、且 owner 正确吗 ----------------------
# 这一步防的是"SQL 没报错但落在别的库/别的 owner 名下"。
# 之前踩过的坑：init 脚本连的是 postgres 库（POSTGRES_DB），
# 忘了 \connect aiops，结果表全建在 postgres 库里，全程零报错。
echo "==> 复核表归属"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$AIOPS_DB" --no-psqlrc -tAc "
DO \$\$
DECLARE
    n INT;
    wrong_owner TEXT;
BEGIN
    -- ⚠ relkind 必须含 'p'（partitioned table）：audit_log 是分区表，
    --   它的 relkind 是 'p' 不是 'r'。只查 'r' 会漏掉它，
    --   于是「9 张表」被数成 8 张、断言误报失败 —— 2026-10-20 实际踩到。
    SELECT count(*) INTO n
      FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
     WHERE ns.nspname = 'public' AND c.relkind IN ('r','p')
       AND c.relname IN ('asset','net_device','software','net_iface','disk',
                         'sync_state','sync_epoch','report_job','audit_log');
    IF n <> 9 THEN
        RAISE EXCEPTION '在库 % 只找到 % 张表（期望 9）—— 大概率建到了别的库', current_database(), n;
    END IF;

    SELECT string_agg(c.relname, ', ') INTO wrong_owner
      FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
      JOIN pg_roles r ON r.oid = c.relowner
     WHERE ns.nspname = 'public' AND c.relkind IN ('r','p')
       AND c.relname IN ('asset','net_device','software','net_iface','disk',
                         'sync_state','sync_epoch','report_job','audit_log')
       AND r.rolname <> 'asset_cache_rw';
    IF wrong_owner IS NOT NULL THEN
        RAISE EXCEPTION '以下表 owner 不是 asset_cache_rw：%', wrong_owner;
    END IF;
END
\$\$;
" || fail "表归属复核失败"

echo "==> schema 完成：9 张表已建在 ${AIOPS_DB}，owner=asset_cache_rw"
