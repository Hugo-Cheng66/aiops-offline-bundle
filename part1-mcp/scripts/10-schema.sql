-- =============================================================================
-- aiops 库：asset_cache 表结构（DDL）
--
-- 来源：aiops-architecture/02-datalayer.md 第三章 + 第四章（索引）
-- 执行者：15-schema.sh，以 asset_cache_rw 身份（SET ROLE 后执行）
-- 执行时机：postgres 首次初始化，在 10-init.sh 之后、20-aiops.sh 之前
--
-- 为什么不建在 aiops_admin（超级用户）名下：
--   若表 owner 是超级用户，日后 sync-worker 出错时"改表结构"这件事
--   会变成需要超级用户介入，运维成本高且容易绕过审计。
--   统一由 asset_cache_rw 持有，权限链清晰：rw 管结构与数据，ro 只读。
--
-- 本文件必须满足：**能在空库上一次性跑通，且重复运行不报错**（幂等）。
-- 判据见 02-datalayer.md §5.8，验收见 04-acceptance.md DC 组。
-- =============================================================================

SET ROLE asset_cache_rw;

-- ============ 扩展 ============
-- pg_trgm：模糊/拼写容错（用户输入半截词、拼错时唯一可用手段）
-- btree_gin：GIN 复合索引（本项目暂未用到，但扩展存在不占资源，留作后续）
-- 注意：CREATE EXTENSION 需要超级用户，这里由 15-schema.sh 提前在库级装好，
--       本文件只做存在性断言，避免以 rw 身份执行时报权限错误。
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_trgm') THEN
    RAISE EXCEPTION 'pg_trgm 扩展缺失 —— 15-schema.sh 应在切库后先 CREATE EXTENSION';
  END IF;
END $$;

-- ============ 1. 计算机资产主表 ============
CREATE TABLE IF NOT EXISTS asset (
    glpi_id           BIGINT PRIMARY KEY,           -- GLPI Computer.id，直接用，不做代理主键
    name              TEXT        NOT NULL,
    serial            TEXT,
    uuid              TEXT,
    os_family         TEXT,                          -- windows / linux / esxi ...
    os_version        TEXT,
    location          TEXT,
    status            TEXT,                          -- in_use / retired / spare
    agent_version     TEXT,                          -- GLPI Agent 版本
    manufacturer      TEXT,
    model             TEXT,
    cpu_cores         SMALLINT,
    memory_mb         INTEGER,
    last_inventory_at TIMESTAMPTZ,                   -- 最后一次成功清单上报
    glpi_date_mod     TIMESTAMPTZ NOT NULL,          -- 增量水位源字段
    synced_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    is_deleted        BOOLEAN     NOT NULL DEFAULT false,  -- GHOST 标记：GLPI 侧已不存在
    extra             JSONB       NOT NULL DEFAULT '{}'::jsonb,
    search_tsv        tsvector GENERATED ALWAYS AS (
        to_tsvector('simple',
            coalesce(name,'') || ' ' || coalesce(serial,'') || ' ' ||
            coalesce(uuid,'') || ' ' || coalesce(os_family,'') || ' ' ||
            coalesce(os_version,'') || ' ' || coalesce(location,''))
    ) STORED
);
COMMENT ON TABLE asset IS '计算机资产缓存，服务 asset_summary/asset_inventory_query/glpi_agent_list';
COMMENT ON COLUMN asset.search_tsv IS 'GIN 全文检索列，服务 asset_inventory_query 的文本过滤';
COMMENT ON COLUMN asset.glpi_date_mod IS '增量水位源字段，必须来自 GLPI 的 date_mod，禁止写成 now()';
COMMENT ON COLUMN asset.is_deleted IS 'GHOST 标记：GLPI 侧已不存在。物理删除会让 7 个工具读不到历史，故用软删';

-- glpi_date_mod 是水位源，为空会让增量同步永久漏掉该行 —— 用 NOT NULL 挡住
-- （已在列定义里约束，此处只留说明，不再重复 ADD CONSTRAINT）

-- ============ 2. 网络设备表 ============
CREATE TABLE IF NOT EXISTS net_device (
    glpi_id       BIGINT PRIMARY KEY,
    name          TEXT NOT NULL,
    ip            INET,
    mac           MACADDR,
    device_type   TEXT,           -- switch / router / firewall / ap
    manufacturer  TEXT,
    model         TEXT,
    serial        TEXT,
    location      TEXT,
    status        TEXT,
    firmware      TEXT,
    glpi_date_mod TIMESTAMPTZ NOT NULL,
    synced_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    extra         JSONB NOT NULL DEFAULT '{}'::jsonb
);
COMMENT ON TABLE net_device IS '网络设备缓存，服务 network_device_report';

-- ============ 3. 软件清单（大表，24~45 万行）============
CREATE TABLE IF NOT EXISTS software (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    glpi_id        BIGINT NOT NULL,               -- GLPI Software.id，同软件多机复用
    asset_glpi_id  BIGINT NOT NULL,               -- FK asset.glpi_id
    name           TEXT   NOT NULL,
    version        TEXT,
    vendor         TEXT,
    install_date   DATE,
    glpi_date_mod  TIMESTAMPTZ NOT NULL,
    synced_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    search_tsv     tsvector GENERATED ALWAYS AS (
        to_tsvector('simple', coalesce(name,'') || ' ' || coalesce(vendor,''))
    ) STORED
);
COMMENT ON TABLE software IS '软件清单关系表，服务 software_inventory_query/software_inventory_report';
COMMENT ON COLUMN software.version IS '可为空。空值参与唯一键，故 uq_software 必须 NULLS NOT DISTINCT（见下）';

-- ============ 4. 网络接口（一台机器多网卡）============
CREATE TABLE IF NOT EXISTS net_iface (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    asset_glpi_id  BIGINT NOT NULL,
    iface_name     TEXT,            -- eth0 / 以太网
    ip             INET,
    mac            MACADDR,
    netmask        CIDR,
    is_primary     BOOLEAN NOT NULL DEFAULT false,
    synced_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE net_iface IS '多网卡明细，服务 asset_inventory_query 按 IP/MAC 查、asset_full_details';

-- ============ 5. 磁盘 ============
CREATE TABLE IF NOT EXISTS disk (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    asset_glpi_id  BIGINT NOT NULL,
    device         TEXT,             -- /dev/sda1 / C:
    mount_point    TEXT,
    total_mb       BIGINT,
    free_mb        BIGINT,
    fs_type        TEXT,
    synced_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE disk IS '磁盘明细，服务 asset_full_details 和容量报表';

-- ============ 关系表外键 ============
-- ON DELETE CASCADE：父资产在 GLPI 侧消失时，子记录随父一起清理，防止孤儿行单向膨胀
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_software_asset') THEN
    ALTER TABLE software  ADD CONSTRAINT fk_software_asset  FOREIGN KEY (asset_glpi_id)
        REFERENCES asset(glpi_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_netiface_asset') THEN
    ALTER TABLE net_iface ADD CONSTRAINT fk_netiface_asset  FOREIGN KEY (asset_glpi_id)
        REFERENCES asset(glpi_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_disk_asset') THEN
    ALTER TABLE disk      ADD CONSTRAINT fk_disk_asset      FOREIGN KEY (asset_glpi_id)
        REFERENCES asset(glpi_id) ON DELETE CASCADE;
  END IF;
END $$;

-- ============ UPSERT 落地键 ============
--
-- ⚠⚠ 为什么必须写 NULLS NOT DISTINCT（PG 15+ 语法）
--
-- 02-datalayer.md 原文写的是普通 UNIQUE。在 PostgreSQL 的默认语义下，
-- **NULL 与 NULL 互不相等**，因此下面两种真实数据会绕过唯一约束：
--
--   software : version 为空（很多软件在 GLPI 里就是没版本号）
--              → (1001, 55, NULL) 每次同步都算"新行"
--              → ON CONFLICT 永不命中 → 每轮插入一遍 → 表无限膨胀
--   net_iface: mac 为空（虚拟网卡、未上报）
--   disk     : device / mount_point 为空（Windows 盘符未识别）
--
-- 后果不是报错，是**数据重复且无人察觉**：报表里同一台机器的同一个软件
-- 出现 N 次，计数虚高。这类错误在 SQL 里完全安静，只有对比行数才发现。
--
-- NULLS NOT DISTINCT 让 NULL 视为相等，唯一键才真正唯一。
-- 需要 PostgreSQL >= 15（本项目 16.4）。若将来降级到 14，必须改用
-- COALESCE(version,'') 生成列做键，不能退回普通 UNIQUE。
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'uq_software') THEN
    ALTER TABLE software ADD CONSTRAINT uq_software
        UNIQUE NULLS NOT DISTINCT (asset_glpi_id, glpi_id, version);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'uq_netiface') THEN
    ALTER TABLE net_iface ADD CONSTRAINT uq_netiface
        UNIQUE NULLS NOT DISTINCT (asset_glpi_id, iface_name, mac);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'uq_disk') THEN
    ALTER TABLE disk ADD CONSTRAINT uq_disk
        UNIQUE NULLS NOT DISTINCT (asset_glpi_id, device, mount_point);
  END IF;
END $$;

-- ============ 6. 同步水位/元数据 ============
-- 分两表：sync_state 存"每实体的同步进度"（运维视角），
--         sync_epoch 存"数据截至何时"（对外契约视角，MCP 只读这一张）
CREATE TABLE IF NOT EXISTS sync_state (
    entity          TEXT PRIMARY KEY,              -- 'computer'|'software'|'net_device'|'net_iface'|'disk'
    last_glpi_date_mod TIMESTAMPTZ,                -- 增量水位（date_mod 上界）
    last_sync_at    TIMESTAMPTZ,
    last_sync_status TEXT                          -- running|ok|failed|partial|aborted
                    CHECK (last_sync_status IN ('running','ok','failed','partial','aborted')),
    last_error      TEXT,
    rows_last_run   INTEGER,
    rows_total      BIGINT,
    -- 断点续传：记录已处理到的 GLPI id 区间（批级翻页游标，不是增量水位）
    -- 它只在"首次全量"期间有意义；增量轮次一律按 last_glpi_date_mod 走，
    -- 不得用 resume_offset 代替 last_glpi_date_mod 判断"数据截至何时"（见 02 §5.8）
    resume_offset   BIGINT
);
COMMENT ON TABLE sync_state IS '每个实体的增量水位与断点，服务 sync-worker 内部恢复逻辑；MCP 不读此表';
COMMENT ON COLUMN sync_state.resume_offset IS '全量翻页游标（bigint），非增量水位，不得用于新鲜度判定';

-- 对外水位：单行表，MCP 用它回答"数据截至何时"
CREATE TABLE IF NOT EXISTS sync_epoch (
    id                 BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),  -- 强制单行
    last_started_at    TIMESTAMPTZ NOT NULL,
    last_completed_at  TIMESTAMPTZ NOT NULL,
    source_watermark   TIMESTAMPTZ NOT NULL,   -- = 本轮生效的 max(date_mod)
    entities_ok        SMALLINT NOT NULL,      -- 本轮成功实体数
    entities_total     SMALLINT NOT NULL,      -- 应为 5
    is_full_refresh    BOOLEAN NOT NULL DEFAULT false,
    duration_ms        INTEGER
);

-- 水位必须严格早于完成时刻。用严格 `<` 而非 `<=`，因为 `<=` 会放过
-- "水位 = 完成时刻"，这种写法的唯一来源就是 `source_watermark = now()`。
-- 一旦这么写，lag_seconds 恒为 0，缓存会假装实时 —— 静默错误里最坏的一类：
-- 调用方拿到 0 滞后，会认为数据刚刚更新过。
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_watermark_strictly_past') THEN
    ALTER TABLE sync_epoch ADD CONSTRAINT chk_watermark_strictly_past
        CHECK (source_watermark < last_completed_at);
  END IF;
  -- 全实体失败时不得写入 epoch。否则"本轮什么都没同步成功，但
  -- last_completed_at 前进了" —— lag_seconds 变小而数据更旧，谎报新鲜。
  -- 注意：本约束只拦 entities_ok = 0，拦不住"部分实体失败"，
  -- 后者靠 is_full_refresh / entities_ok 对比暴露，写入逻辑必须自己守。
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_at_least_one_entity') THEN
    ALTER TABLE sync_epoch ADD CONSTRAINT chk_at_least_one_entity
        CHECK (entities_ok >= 1 AND entities_ok <= entities_total);
  END IF;
END $$;

COMMENT ON TABLE sync_epoch IS '对外数据水位契约源。meta.last_completed_at 取自 last_completed_at，meta.source_watermark 取自 source_watermark；单行表保证读到的是一致快照';
COMMENT ON COLUMN sync_epoch.source_watermark IS '本轮生效的 max(glpi_date_mod)，禁止写成 now()（见 chk_watermark_strictly_past）';
COMMENT ON COLUMN sync_epoch.entities_ok IS '本轮成功实体数；< entities_total 即 partial，= 0 时禁止写入本行';

-- ============ 7. 报表任务表 ============
CREATE TABLE IF NOT EXISTS report_job (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    report_type   TEXT NOT NULL,          -- software_inventory_report / asset_inventory_report / network_device_report
    params        JSONB NOT NULL DEFAULT '{}'::jsonb,
    status        TEXT NOT NULL DEFAULT 'queued',  -- queued|running|done|failed
    file_path     TEXT,
    file_bytes    BIGINT,
    row_count     INTEGER,
    requested_by  TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    started_at    TIMESTAMPTZ,
    finished_at   TIMESTAMPTZ,
    error         TEXT,
    expires_at    TIMESTAMPTZ NOT NULL    -- 对应 GLPI_REPORT_RETENTION_SECONDS
);
COMMENT ON TABLE report_job IS '报表产物元数据（GLPI_REPORT_RETENTION_SECONDS=86400 的落库表达）';

-- ============ 8. 审计日志 ============
CREATE TABLE IF NOT EXISTS audit_log (
    id          BIGINT GENERATED ALWAYS AS IDENTITY,
    ts          TIMESTAMPTZ NOT NULL DEFAULT now(),
    principal   TEXT,                -- 调用方身份
    source      TEXT NOT NULL,       -- 'glpi-asset-mcp' | 'wazuh-mcp' | 'llm-gateway'
    tool        TEXT,                -- tool 名
    params_digest TEXT,              -- 参数摘要，不存原文（避免敏感）
    status      TEXT,                -- ok|error|denied
    latency_ms  INTEGER,
    error       TEXT,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
COMMENT ON TABLE audit_log IS '审计日志，月度分区，服务审计查询与合规导出';

-- ⚠ 分区表必须在插入前有匹配的分区，否则报
--   "no partition of relation audit_log found for row"
-- 而 02 文档只写了 PARTITION BY RANGE，没写谁来建分区 ——
-- 首次调用工具时就会由于这条报错，表现为"所有工具都失败"，
-- 且错误信息完全不提审计，排查方向会跑偏到 MCP 本身。
-- 用 DEFAULT 分区兜住：它永远存在，落进来的行不会丢，按月分区的
-- 迁移由后续 cron 把 default 里的行搬到月分区（见 02 §八）。
CREATE TABLE IF NOT EXISTS audit_log_default PARTITION OF audit_log DEFAULT;

-- ============ 索引 ============
-- 原则：每条索引对应一个具体查询，不建"以防万一"的索引（02 §4.5）

-- asset：文本搜索（GIN tsvector 主 + pg_trgm 兜底）
CREATE INDEX IF NOT EXISTS idx_asset_tsv           ON asset USING GIN (search_tsv);
CREATE INDEX IF NOT EXISTS idx_asset_name_trgm     ON asset USING GIN (name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_asset_serial_trgm   ON asset USING GIN (serial gin_trgm_ops);
-- asset：等值/范围过滤
CREATE INDEX IF NOT EXISTS idx_asset_os            ON asset (os_family, os_version);
CREATE INDEX IF NOT EXISTS idx_asset_status        ON asset (status);
CREATE INDEX IF NOT EXISTS idx_asset_loc           ON asset (location);
-- asset：glpi_agent_list 的陈旧度查询
CREATE INDEX IF NOT EXISTS idx_asset_inventory_at  ON asset (last_inventory_at);
CREATE INDEX IF NOT EXISTS idx_asset_agent_ver     ON asset (agent_version, last_inventory_at);
-- asset：asset_summary 复合计数
CREATE INDEX IF NOT EXISTS idx_asset_os_status     ON asset (os_family, status);

-- net_device：按 IP 查、按名模糊查
CREATE INDEX IF NOT EXISTS idx_netdevice_ip        ON net_device (ip) WHERE ip IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_netdevice_name_trgm ON net_device USING GIN (name gin_trgm_ops);

-- software：按名反查机器、报表分组计数
CREATE INDEX IF NOT EXISTS idx_software_name_trgm  ON software USING GIN (name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_software_name_ver   ON software (name, version);
CREATE INDEX IF NOT EXISTS idx_software_report     ON software (name, version, asset_glpi_id);
CREATE INDEX IF NOT EXISTS idx_software_asset      ON software (asset_glpi_id);
CREATE INDEX IF NOT EXISTS idx_software_tsv        ON software USING GIN (search_tsv);

-- net_iface：按 IP / MAC 查机器
CREATE INDEX IF NOT EXISTS idx_netiface_ip         ON net_iface (ip)  WHERE ip  IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_netiface_mac        ON net_iface (mac) WHERE mac IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_netiface_asset      ON net_iface (asset_glpi_id);

-- disk：按资产查（FK 也需要）
CREATE INDEX IF NOT EXISTS idx_disk_asset          ON disk (asset_glpi_id);

-- report_job：按过期时间清理
CREATE INDEX IF NOT EXISTS idx_reportjob_expires   ON report_job (expires_at);
CREATE INDEX IF NOT EXISTS idx_reportjob_status    ON report_job (status) WHERE status IN ('queued','running');

-- audit_log：按时间与工具查
CREATE INDEX IF NOT EXISTS idx_audit_ts            ON audit_log (ts DESC);
CREATE INDEX IF NOT EXISTS idx_audit_source_tool   ON audit_log (source, tool);

RESET ROLE;

-- ============ 自检 ============
-- 初始化脚本必须自己证明"建成了什么"，而不是假设成功。
-- 之前踩过的坑：psql 遇错不中断（-v ON_ERROR_STOP 未开时），
-- SQL 报 syntax error 而容器仍然 healthy —— 空壳库、面板全绿。
DO $$
DECLARE
    n_tables INT;
    n_indexes INT;
    missing TEXT;
BEGIN
    SELECT count(*) INTO n_tables
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relkind IN ('r','p')
       AND c.relname IN ('asset','net_device','software','net_iface','disk',
                         'sync_state','sync_epoch','report_job','audit_log');
    SELECT count(*) INTO n_indexes
      FROM pg_indexes WHERE schemaname = 'public';

    IF n_tables <> 9 THEN
        RAISE EXCEPTION '表数量不符：期望 9，实际 %', n_tables;
    END IF;
    IF n_indexes < 20 THEN
        RAISE EXCEPTION '索引数量偏少：期望 >= 20，实际 %', n_indexes;
    END IF;

    -- 关键约束存在性（02 §5.8 的四条可验证判据）
    SELECT string_agg(x, ', ') INTO missing FROM (
        SELECT 'chk_watermark_strictly_past' AS x WHERE NOT EXISTS
            (SELECT 1 FROM pg_constraint WHERE conname = 'chk_watermark_strictly_past')
        UNION ALL
        SELECT 'chk_at_least_one_entity' WHERE NOT EXISTS
            (SELECT 1 FROM pg_constraint WHERE conname = 'chk_at_least_one_entity')
        UNION ALL
        SELECT 'uq_software' WHERE NOT EXISTS
            (SELECT 1 FROM pg_constraint WHERE conname = 'uq_software')
        UNION ALL
        SELECT 'uq_netiface' WHERE NOT EXISTS
            (SELECT 1 FROM pg_constraint WHERE conname = 'uq_netiface')
        UNION ALL
        SELECT 'uq_disk' WHERE NOT EXISTS
            (SELECT 1 FROM pg_constraint WHERE conname = 'uq_disk')
    ) t;
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION '关键约束缺失：%', missing;
    END IF;

    RAISE NOTICE 'schema OK: % 张表, % 个索引', n_tables, n_indexes;
END $$;
