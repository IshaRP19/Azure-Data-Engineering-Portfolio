-- SCD Type 2 loads for dw.dim_policyholder and dw.dim_agent.
-- Mirrors warehouse/scd2.py (the unit-tested reference implementation).
--
-- Rules
--   1. Incoming rows are trimmed, typed and de-duplicated on (business key, updated_at).
--   2. A hash of the TRACKED columns detects change. A row is a change when its hash differs from the previous row for the
--      same key in the batch, or (for the first row) from the current dimension row.
--   3. Tracked change  -> close the current version (effective_to = new effective_from) and insert a new version.
--      Untracked change -> overwrite in place (Type 1), no new version.
--   4. First version of a brand-new key starts at 1900-01-01 so facts that arrive before the dimension row still resolve.
--   5. A change dated on/before the current version's start is ignored (cannot be placed in history).
--   6. Re-running the same batch inserts nothing (idempotent).
-- Synapse notes: no MERGE for SCD2 (documented as preview/unsafe for this), so UPDATE + INSERT inside one transaction;
-- temp tables are created with CTAS; the surrogate key is ROW_NUMBER() + MAX so that -1 stays available for "Unknown".

CREATE PROCEDURE etl.usp_load_dim_policyholder @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @closed INT = 0, @inserted INT = 0, @type1 INT = 0;

    -- 1) typed, trimmed, de-duplicated incoming rows + change hash
    IF OBJECT_ID('tempdb..#inc') IS NOT NULL DROP TABLE #inc;
    CREATE TABLE #inc WITH (DISTRIBUTION = HASH(policyholder_id), HEAP) AS
    SELECT  policyholder_id, full_name, gender, date_of_birth, marital_status, city, state, risk_tier, updated_dt, row_hash,
            LAG(row_hash) OVER (PARTITION BY policyholder_id ORDER BY updated_dt) AS prev_hash
    FROM (
        SELECT  LTRIM(RTRIM(s.policyholder_id))                       AS policyholder_id,
                NULLIF(LTRIM(RTRIM(s.full_name)), '')                 AS full_name,
                NULLIF(LTRIM(RTRIM(s.gender)), '')                    AS gender,
                TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.date_of_birth)), ''), 23) AS date_of_birth,
                NULLIF(LTRIM(RTRIM(s.marital_status)), '')            AS marital_status,
                NULLIF(LTRIM(RTRIM(s.city)), '')                      AS city,
                NULLIF(LTRIM(RTRIM(s.state)), '')                     AS state,
                NULLIF(LTRIM(RTRIM(s.risk_tier)), '')                 AS risk_tier,
                TRY_CONVERT(DATE, s.updated_at, 23)                   AS updated_dt,
                CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', CONCAT(ISNULL(LTRIM(RTRIM(s.marital_status)), ''), '|',
                        ISNULL(LTRIM(RTRIM(s.city)), ''), '|', ISNULL(LTRIM(RTRIM(s.state)), ''), '|',
                        ISNULL(LTRIM(RTRIM(s.risk_tier)), ''))), 2)   AS row_hash,
                ROW_NUMBER() OVER (PARTITION BY LTRIM(RTRIM(s.policyholder_id)), s.updated_at ORDER BY (SELECT NULL)) AS rn
        FROM stg.policyholders AS s
        WHERE LTRIM(RTRIM(ISNULL(s.policyholder_id, ''))) <> '' AND TRY_CONVERT(DATE, s.updated_at, 23) IS NOT NULL
    ) AS x
    WHERE rn = 1;

    -- 2) rows that really change tracked attributes, with their validity start
    IF OBJECT_ID('tempdb..#chg') IS NOT NULL DROP TABLE #chg;
    CREATE TABLE #chg WITH (DISTRIBUTION = HASH(policyholder_id), HEAP) AS
    SELECT  i.policyholder_id, i.full_name, i.gender, i.date_of_birth, i.marital_status, i.city, i.state, i.risk_tier, i.row_hash,
            CASE WHEN c.policyholder_sk IS NULL
                      AND ROW_NUMBER() OVER (PARTITION BY i.policyholder_id ORDER BY i.updated_dt) = 1
                 THEN CAST('1900-01-01' AS DATE) ELSE i.updated_dt END AS effective_from
    FROM #inc AS i
    LEFT JOIN dw.dim_policyholder AS c ON c.policyholder_id = i.policyholder_id AND c.is_current = 1
    WHERE (COALESCE(i.prev_hash, c.row_hash) IS NULL OR COALESCE(i.prev_hash, c.row_hash) <> i.row_hash)
      AND (c.effective_from IS NULL OR i.updated_dt > c.effective_from);

    BEGIN TRANSACTION;

    -- 3) Type 1: untracked attributes overwrite the current version when nothing tracked changed
    IF OBJECT_ID('tempdb..#latest') IS NOT NULL DROP TABLE #latest;
    CREATE TABLE #latest WITH (DISTRIBUTION = HASH(policyholder_id), HEAP) AS
    SELECT policyholder_id, full_name, gender, date_of_birth, row_hash
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY policyholder_id ORDER BY updated_dt DESC) AS r FROM #inc) AS t
    WHERE r = 1;

    UPDATE dw.dim_policyholder
       SET full_name = l.full_name, gender = l.gender, date_of_birth = l.date_of_birth
      FROM #latest AS l
     WHERE dw.dim_policyholder.policyholder_id = l.policyholder_id
       AND dw.dim_policyholder.is_current = 1
       AND dw.dim_policyholder.row_hash = l.row_hash
       AND (ISNULL(dw.dim_policyholder.full_name, '') <> ISNULL(l.full_name, '')
         OR ISNULL(dw.dim_policyholder.gender, '') <> ISNULL(l.gender, '')
         OR ISNULL(CONVERT(VARCHAR(10), dw.dim_policyholder.date_of_birth, 23), '') <> ISNULL(CONVERT(VARCHAR(10), l.date_of_birth, 23), ''));
    SET @type1 = @@ROWCOUNT;

    -- 4) close the superseded current versions
    UPDATE dw.dim_policyholder
       SET effective_to = f.first_from, is_current = 0
      FROM (SELECT policyholder_id, MIN(effective_from) AS first_from FROM #chg GROUP BY policyholder_id) AS f
     WHERE dw.dim_policyholder.policyholder_id = f.policyholder_id AND dw.dim_policyholder.is_current = 1;
    SET @closed = @@ROWCOUNT;

    -- 5) insert the new versions (effective_to = start of the next version, open-ended for the newest)
    INSERT INTO dw.dim_policyholder (policyholder_sk, policyholder_id, full_name, gender, date_of_birth, marital_status, city,
                                     state, risk_tier, row_hash, effective_from, effective_to, is_current)
    SELECT  (SELECT ISNULL(MAX(CASE WHEN policyholder_sk > 0 THEN policyholder_sk END), 0) FROM dw.dim_policyholder)
              + ROW_NUMBER() OVER (ORDER BY n.policyholder_id, n.effective_from),
            n.policyholder_id, n.full_name, n.gender, n.date_of_birth, n.marital_status, n.city, n.state, n.risk_tier, n.row_hash,
            n.effective_from, n.next_from,
            CASE WHEN n.next_from = CAST('9999-12-31' AS DATE) THEN 1 ELSE 0 END
    FROM (
        SELECT c.*, ISNULL(LEAD(c.effective_from) OVER (PARTITION BY c.policyholder_id ORDER BY c.effective_from),
                           CAST('9999-12-31' AS DATE)) AS next_from
        FROM #chg AS c
    ) AS n;
    SET @inserted = @@ROWCOUNT;

    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(CASE WHEN log_id > 0 THEN log_id END), 0) + 1, @batch_id, 'usp_load_dim_policyholder', 'dw.dim_policyholder', @inserted, @closed + @type1, 0,
           @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO

CREATE PROCEDURE etl.usp_load_dim_agent @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @closed INT = 0, @inserted INT = 0, @type1 INT = 0;

    IF OBJECT_ID('tempdb..#inc') IS NOT NULL DROP TABLE #inc;
    CREATE TABLE #inc WITH (DISTRIBUTION = HASH(agent_id), HEAP) AS
    SELECT  agent_id, agent_name, branch_code, channel_code, agent_tier, updated_dt, row_hash,
            LAG(row_hash) OVER (PARTITION BY agent_id ORDER BY updated_dt) AS prev_hash
    FROM (
        SELECT  LTRIM(RTRIM(s.agent_id))                      AS agent_id,
                NULLIF(LTRIM(RTRIM(s.agent_name)), '')        AS agent_name,
                NULLIF(LTRIM(RTRIM(s.branch_code)), '')       AS branch_code,
                NULLIF(LTRIM(RTRIM(s.channel_code)), '')      AS channel_code,
                NULLIF(LTRIM(RTRIM(s.agent_tier)), '')        AS agent_tier,
                TRY_CONVERT(DATE, s.updated_at, 23)           AS updated_dt,
                CONVERT(VARCHAR(64), HASHBYTES('SHA2_256', CONCAT(ISNULL(LTRIM(RTRIM(s.branch_code)), ''), '|',
                        ISNULL(LTRIM(RTRIM(s.channel_code)), ''), '|', ISNULL(LTRIM(RTRIM(s.agent_tier)), ''))), 2) AS row_hash,
                ROW_NUMBER() OVER (PARTITION BY LTRIM(RTRIM(s.agent_id)), s.updated_at ORDER BY (SELECT NULL)) AS rn
        FROM stg.agents AS s
        WHERE LTRIM(RTRIM(ISNULL(s.agent_id, ''))) <> '' AND TRY_CONVERT(DATE, s.updated_at, 23) IS NOT NULL
    ) AS x
    WHERE rn = 1;

    IF OBJECT_ID('tempdb..#chg') IS NOT NULL DROP TABLE #chg;
    CREATE TABLE #chg WITH (DISTRIBUTION = HASH(agent_id), HEAP) AS
    SELECT  i.agent_id, i.agent_name, i.branch_code, i.channel_code, i.agent_tier, i.row_hash,
            CASE WHEN c.agent_sk IS NULL AND ROW_NUMBER() OVER (PARTITION BY i.agent_id ORDER BY i.updated_dt) = 1
                 THEN CAST('1900-01-01' AS DATE) ELSE i.updated_dt END AS effective_from
    FROM #inc AS i
    LEFT JOIN dw.dim_agent AS c ON c.agent_id = i.agent_id AND c.is_current = 1
    WHERE (COALESCE(i.prev_hash, c.row_hash) IS NULL OR COALESCE(i.prev_hash, c.row_hash) <> i.row_hash)
      AND (c.effective_from IS NULL OR i.updated_dt > c.effective_from);

    BEGIN TRANSACTION;

    IF OBJECT_ID('tempdb..#latest') IS NOT NULL DROP TABLE #latest;
    CREATE TABLE #latest WITH (DISTRIBUTION = HASH(agent_id), HEAP) AS
    SELECT agent_id, agent_name, row_hash
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY agent_id ORDER BY updated_dt DESC) AS r FROM #inc) AS t
    WHERE r = 1;

    UPDATE dw.dim_agent
       SET agent_name = l.agent_name
      FROM #latest AS l
     WHERE dw.dim_agent.agent_id = l.agent_id AND dw.dim_agent.is_current = 1 AND dw.dim_agent.row_hash = l.row_hash
       AND ISNULL(dw.dim_agent.agent_name, '') <> ISNULL(l.agent_name, '');
    SET @type1 = @@ROWCOUNT;

    UPDATE dw.dim_agent
       SET effective_to = f.first_from, is_current = 0
      FROM (SELECT agent_id, MIN(effective_from) AS first_from FROM #chg GROUP BY agent_id) AS f
     WHERE dw.dim_agent.agent_id = f.agent_id AND dw.dim_agent.is_current = 1;
    SET @closed = @@ROWCOUNT;

    INSERT INTO dw.dim_agent (agent_sk, agent_id, agent_name, branch_code, channel_code, agent_tier, row_hash,
                              effective_from, effective_to, is_current)
    SELECT  (SELECT ISNULL(MAX(CASE WHEN agent_sk > 0 THEN agent_sk END), 0) FROM dw.dim_agent) + ROW_NUMBER() OVER (ORDER BY n.agent_id, n.effective_from),
            n.agent_id, n.agent_name, n.branch_code, n.channel_code, n.agent_tier, n.row_hash, n.effective_from, n.next_from,
            CASE WHEN n.next_from = CAST('9999-12-31' AS DATE) THEN 1 ELSE 0 END
    FROM (
        SELECT c.*, ISNULL(LEAD(c.effective_from) OVER (PARTITION BY c.agent_id ORDER BY c.effective_from),
                           CAST('9999-12-31' AS DATE)) AS next_from
        FROM #chg AS c
    ) AS n;
    SET @inserted = @@ROWCOUNT;

    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(CASE WHEN log_id > 0 THEN log_id END), 0) + 1, @batch_id, 'usp_load_dim_agent', 'dw.dim_agent', @inserted, @closed + @type1, 0,
           @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO
