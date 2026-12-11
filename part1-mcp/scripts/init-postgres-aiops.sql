-- =============================================================================
-- aiops 库（asset_cache）权限细化
-- 由 postgres entrypoint 在 10-init.sql 之后执行（20- 前缀保证顺序）
--
-- 契约：缓存是 GLPI 的单向只读镜像。
--   asset_cache_rw (→ glpi_sync) → 全部 DML
--   asset_cache_ro (→ glpi_mcp)  → 仅 SELECT，且**有明确例外白名单**
-- =============================================================================

-- ---------------------------------------------------------------------------
-- ⚠⚠ 必须先切库 —— 这一行是本脚本能否生效的前提
--
-- postgres 官方 entrypoint 执行 docker-entrypoint-initdb.d/*.sql 时，
-- 连接的是环境变量 POSTGRES_DB（本项目 = `postgres`），**不是 aiops**。
-- 不切库的后果：
--   ALTER DEFAULT PRIVILEGES ... IN SCHEMA public  → 作用于 postgres 库的 public
--   ALTER DATABASE aiops SET ...                   → 这个不受影响（它按名字操作）
--   两条 DO 块里的 REVOKE/GRANT                     → 作用于 postgres 库（表也不在那）
-- 结果：aiops 库一条授权都没生效，MCP 连上后 SELECT 全部 permission denied，
--       而 init 阶段"全部成功、零报错" —— 典型的假保护。
--
-- 原先脚本头注释写"以 aiops 库身份执行"，但没有这条语句，是错的。
-- ---------------------------------------------------------------------------
\connect aiops

GRANT USAGE ON SCHEMA public TO asset_cache_ro;

-- ---------------------------------------------------------------------------
-- 建表权归属 —— 当前状态：**悬空**，必须在首次部署前补齐
--
-- 事实核对（三方说法冲突，这里记录实测）：
--   ① 架构/数据层要求：建表由 init 脚本以 owner 身份执行，
--      sync-worker 运行角色只有 DML，不给 CREATE。
--   ② 但 scripts/ 目录内目前**没有任何 CREATE TABLE** ——
--      9 张表的 DDL 只存在于 02-datalayer.md（asset/net_device/software/
--      net_iface/disk/sync_state/sync_epoch/report_job/audit_log）。
--   ③ 而 10-init.sql 里 `REVOKE CREATE ON SCHEMA public FROM PUBLIC`
--      且没有任何角色被显式授予 CREATE ON SCHEMA public。
--
-- 三者合起来的后果，分两种情况都说清楚，避免猜：
--
--   情况 A（若 DDL 由 sync-worker 首轮执行，即现状 05-code-gaps 的写法）：
--     glpi_sync 是 aiops 库的 owner（asset_cache_rw 是 owner，glpi_sync 继承它），
--     **库 owner 对其库内 schema 的隐式 CREATE 权限无法被 REVOKE** ——
--     所以 CREATE TABLE 实际上能成功。这条路径"能跑通"，但它违反了
--     数据层"建表权不该常驻运行角色"的要求：运行角色永久持有 DROP TABLE 能力。
--
--   情况 B（若 DDL 放进 init 脚本）：
--     必须以 `SET ROLE asset_cache_rw`（或 psql 以该角色连接）执行，
--     且必须先 `GRANT USAGE, CREATE ON SCHEMA public TO asset_cache_rw;`
--     —— 否则报 permission denied for schema public，
--     且初始化在此中断 → pg_data 卷半初始化，修复需删卷重来。
--
-- 【已决 2026-10-20】选 B：DDL 放进初始化链，由 15-schema.sh 以
-- asset_cache_rw 身份执行（见 scripts/10-schema.sql、scripts/init-schema.sh）。
-- 本脚本因此**不**授予 CREATE —— 建表权只在 15-schema.sh 里临时授予，
-- 运行角色 glpi_sync 始终没有 DDL 权限。
--
-- 由此产生一条硬依赖：本脚本必须在 15-schema.sh **之后**执行，
-- 否则下面两个 DO 块的 to_regclass(...) 全为 NULL，例外规则静默跳过
-- （表建出来了，但"MCP 不可读 sync_state"这条保护没生效）。
-- 顺序固定为：10-init.sh → 15-schema.sh → 20-aiops.sh。
-- ---------------------------------------------------------------------------

-- 默认只读：今后由 asset_cache_rw 建的每一张表，ro 都能 SELECT
ALTER DEFAULT PRIVILEGES FOR ROLE asset_cache_rw IN SCHEMA public
  GRANT SELECT ON TABLES TO asset_cache_ro;
ALTER DEFAULT PRIVILEGES FOR ROLE asset_cache_rw IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO asset_cache_ro;

-- ---------------------------------------------------------------------------
-- ⚠⚠ 关键：DEFAULT PRIVILEGES 只对**此后新建**的表生效
--
-- ALTER DEFAULT PRIVILEGES 是"未来规则"，不是"补发历史"。表由 15-schema.sh
-- 在**本脚本之前**建好，所以上面两条对它们完全无效。
--
-- 漏掉下面这条的后果：MCP 连上 aiops 库，执行第一条 SELECT 就
--   ERROR: permission denied for table asset
-- 而初始化全过程零报错、容器 healthy。变现为"7 个缓存工具全部失败"，
-- 排查方向会先怀疑网络/DNS/连接串，而根因只是一条缺掉的 GRANT。
--
-- 这是本项目第二次踩同一类坑（第一次是 REVOKE CONNECT 漏了 PUBLIC），
-- 共同点：**PG 的权限默认值总往"更宽松"或"更安静"的方向走**。
-- ---------------------------------------------------------------------------
GRANT SELECT ON ALL TABLES IN SCHEMA public TO asset_cache_ro;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO asset_cache_ro;

-- ---------------------------------------------------------------------------
-- ⚠ 例外一：MCP 不得读 sync_state
--
-- sync_state 是 sync-worker 的**内部进度表**（增量水位与断点）。
-- MCP 读它会让两个模块的内部实现耦合 —— 一旦 sync-worker 改表结构，
-- MCP 就跟着坏，而 MCP 本来只需要"读资产数据"这一件事。
-- 需要跨轮次状态请看 sync_epoch（那是为对外契约设计的）。
--
-- 依赖顺序说明：表由 sync-worker 首轮创建，此处对不存在的表 GRANT/REVOKE 会报错，
-- 因此用 DO 块做存在性判断；表存在后由下一轮的 sync-worker 迁移重申本约束。
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.sync_state') IS NOT NULL THEN
    REVOKE ALL ON TABLE public.sync_state FROM asset_cache_ro;
    REVOKE ALL ON TABLE public.sync_state FROM glpi_mcp;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- ⚠ 例外二：MCP 唯一允许写的表是 report_job
--
-- report_job 是"任务请求"不是"资产数据"，不违反单向镜像原则。
-- 但边界必须写死在注释里，否则有人会类推到 asset 表 ——
-- 一旦 asset 可写，缓存就变成第二写入口，与 GLPI 永久分叉。
--
-- 同样用 DO 块做存在性判断（表由 sync-worker/mcp 迁移创建）。
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('public.report_job') IS NOT NULL THEN
    GRANT SELECT, INSERT, UPDATE ON TABLE public.report_job TO asset_cache_ro;
    GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO asset_cache_ro;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 连接级护栏
-- ---------------------------------------------------------------------------
-- sync 每批小事务，长事务会拖住报表的 REPEATABLE READ 快照
ALTER DATABASE aiops SET idle_in_transaction_session_timeout = '60s';
-- 报表全量聚合可能跑十几秒，不能按 OLTP 设 5s
ALTER DATABASE aiops SET statement_timeout = '300s';
ALTER DATABASE aiops SET default_transaction_isolation = 'read committed';
