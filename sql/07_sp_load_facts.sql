-- Fact loads. Same pattern for every fact (mirrors warehouse/build.py):
--   1. CTAS a typed copy of staging with a REJECT_REASONS string built from the validation rules
--   2. rows with reasons go to dq.rejected_rows (never silently dropped)
--   3. valid rows are de-duplicated on the business id (last wins) and re-loaded idempotently (DELETE matching ids, INSERT)
--   4. dimension keys come from a POINT-IN-TIME join: the dimension version whose [effective_from, effective_to) contains the
--      event date; unmatched keys fall back to the Unknown member (-1).
-- Branch and channel are taken from the agent version valid on the event date.

CREATE PROCEDURE etl.usp_load_fact_premiums @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @rejected INT = 0, @inserted INT = 0;

    IF OBJECT_ID('tempdb..#t') IS NOT NULL DROP TABLE #t;
    CREATE TABLE #t WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  premium_id, policy_no, due_dt, paid_dt, due_amt, paid_amt,
            CONCAT(CASE WHEN premium_id = ''                                  THEN 'MISSING_ID;' ELSE '' END,
                   CASE WHEN policy_no = ''                                   THEN 'MISSING_POLICY;' ELSE '' END,
                   CASE WHEN policy_no <> '' AND NOT EXISTS (SELECT 1 FROM dw.policy p WHERE p.policy_no = x.policy_no) THEN 'ORPHAN_POLICY;' ELSE '' END,
                   CASE WHEN due_dt IS NULL                                   THEN 'INVALID_DUE_DATE;' ELSE '' END,
                   CASE WHEN due_amt IS NULL OR due_amt < 0                   THEN 'INVALID_DUE_AMOUNT;' ELSE '' END,
                   CASE WHEN paid_amt IS NULL OR paid_amt < 0                 THEN 'INVALID_PAID_AMOUNT;' ELSE '' END,
                   CASE WHEN paid_raw <> '' AND paid_dt IS NULL               THEN 'INVALID_PAID_DATE;' ELSE '' END) AS reject_reasons
    FROM (
        SELECT LTRIM(RTRIM(ISNULL(premium_id, ''))) AS premium_id, LTRIM(RTRIM(ISNULL(policy_no, ''))) AS policy_no,
               TRY_CONVERT(DATE, due_date, 23) AS due_dt, TRY_CONVERT(DATE, NULLIF(paid_date, ''), 23) AS paid_dt,
               LTRIM(RTRIM(ISNULL(paid_date, ''))) AS paid_raw,
               TRY_CONVERT(DECIMAL(18,2), due_amount) AS due_amt, TRY_CONVERT(DECIMAL(18,2), paid_amount) AS paid_amt
        FROM stg.premiums
    ) AS x;

    INSERT INTO dq.rejected_rows
    SELECT @batch_id, 'dw.fact_premiums', premium_id, reject_reasons, SYSUTCDATETIME() FROM #t WHERE reject_reasons <> '';
    SET @rejected = @@ROWCOUNT;

    IF OBJECT_ID('tempdb..#v') IS NOT NULL DROP TABLE #v;
    CREATE TABLE #v WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  t.premium_id, t.policy_no,
            CAST(CONVERT(CHAR(8), t.due_dt, 112) AS INT)                         AS date_key,
            ISNULL(CAST(CONVERT(CHAR(8), t.paid_dt, 112) AS INT), -1)           AS paid_date_key,
            ISNULL(ph.policyholder_sk, -1) AS policyholder_key, ISNULL(ag.agent_sk, -1) AS agent_key,
            ISNULL(pr.product_sk, -1) AS product_key, ISNULL(br.branch_sk, -1) AS branch_key, ISNULL(ch.channel_sk, -1) AS channel_key,
            t.due_amt AS due_amount, t.paid_amt AS paid_amount,
            DATEDIFF(DAY, t.due_dt, t.paid_dt) AS days_late,
            CASE WHEN t.paid_dt IS NULL THEN 'UNPAID' WHEN DATEDIFF(DAY, t.due_dt, t.paid_dt) > 30 THEN 'LATE' ELSE 'PAID' END AS premium_status
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY premium_id ORDER BY (SELECT NULL)) AS rn FROM #t WHERE reject_reasons = '') AS t
    JOIN dw.policy AS p ON p.policy_no = t.policy_no
    LEFT JOIN dw.dim_policyholder AS ph ON ph.policyholder_id = p.policyholder_id AND t.due_dt >= ph.effective_from AND t.due_dt < ph.effective_to
    LEFT JOIN dw.dim_agent        AS ag ON ag.agent_id        = p.agent_id        AND t.due_dt >= ag.effective_from AND t.due_dt < ag.effective_to
    LEFT JOIN dw.dim_product      AS pr ON pr.product_code    = p.product_code
    LEFT JOIN dw.dim_branch       AS br ON br.branch_code     = ag.branch_code
    LEFT JOIN dw.dim_channel      AS ch ON ch.channel_code    = ag.channel_code
    WHERE t.rn = 1;

    BEGIN TRANSACTION;
    DELETE FROM dw.fact_premiums WHERE EXISTS (SELECT 1 FROM #v WHERE #v.premium_id = dw.fact_premiums.premium_id);
    INSERT INTO dw.fact_premiums SELECT * FROM #v;
    SET @inserted = @@ROWCOUNT;
    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(log_id), 0) + 1, @batch_id, 'usp_load_fact_premiums', 'dw.fact_premiums', @inserted, 0, @rejected, @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO

CREATE PROCEDURE etl.usp_load_fact_claims @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @rejected INT = 0, @inserted INT = 0;

    IF OBJECT_ID('tempdb..#t') IS NOT NULL DROP TABLE #t;
    CREATE TABLE #t WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  claim_id, policy_no, claim_dt, claim_type, claim_status, claimed_amt, approved_amt,
            CONCAT(CASE WHEN claim_id = ''  THEN 'MISSING_ID;' ELSE '' END,
                   CASE WHEN policy_no = '' THEN 'MISSING_POLICY;' ELSE '' END,
                   CASE WHEN policy_no <> '' AND NOT EXISTS (SELECT 1 FROM dw.policy p WHERE p.policy_no = x.policy_no) THEN 'ORPHAN_POLICY;' ELSE '' END,
                   CASE WHEN claim_dt IS NULL THEN 'INVALID_CLAIM_DATE;' ELSE '' END,
                   CASE WHEN claimed_amt IS NULL OR claimed_amt < 0 THEN 'INVALID_CLAIMED_AMOUNT;' ELSE '' END,
                   CASE WHEN approved_amt IS NULL OR approved_amt < 0 THEN 'INVALID_APPROVED_AMOUNT;' ELSE '' END,
                   CASE WHEN approved_amt > claimed_amt THEN 'APPROVED_GT_CLAIMED;' ELSE '' END,
                   CASE WHEN claim_type NOT IN ('DEATH', 'HEALTH', 'SURRENDER', 'MATURITY') THEN 'UNKNOWN_CLAIM_TYPE;' ELSE '' END,
                   CASE WHEN claim_status NOT IN ('APPROVED', 'REJECTED', 'PENDING') THEN 'UNKNOWN_CLAIM_STATUS;' ELSE '' END) AS reject_reasons
    FROM (
        SELECT LTRIM(RTRIM(ISNULL(claim_id, ''))) AS claim_id, LTRIM(RTRIM(ISNULL(policy_no, ''))) AS policy_no,
               TRY_CONVERT(DATE, claim_date, 23) AS claim_dt, LTRIM(RTRIM(ISNULL(claim_type, ''))) AS claim_type,
               LTRIM(RTRIM(ISNULL(claim_status, ''))) AS claim_status,
               TRY_CONVERT(DECIMAL(18,2), claimed_amount) AS claimed_amt, TRY_CONVERT(DECIMAL(18,2), approved_amount) AS approved_amt
        FROM stg.claims
    ) AS x;

    INSERT INTO dq.rejected_rows
    SELECT @batch_id, 'dw.fact_claims', claim_id, reject_reasons, SYSUTCDATETIME() FROM #t WHERE reject_reasons <> '';
    SET @rejected = @@ROWCOUNT;

    IF OBJECT_ID('tempdb..#v') IS NOT NULL DROP TABLE #v;
    CREATE TABLE #v WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  t.claim_id, t.policy_no, CAST(CONVERT(CHAR(8), t.claim_dt, 112) AS INT) AS date_key,
            ISNULL(ph.policyholder_sk, -1) AS policyholder_key, ISNULL(ag.agent_sk, -1) AS agent_key,
            ISNULL(pr.product_sk, -1) AS product_key, ISNULL(br.branch_sk, -1) AS branch_key, ISNULL(ch.channel_sk, -1) AS channel_key,
            t.claim_type, t.claim_status, t.claimed_amt AS claimed_amount, t.approved_amt AS approved_amount,
            CASE WHEN t.claim_status = 'APPROVED' THEN 1 ELSE 0 END AS is_approved
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY claim_id ORDER BY (SELECT NULL)) AS rn FROM #t WHERE reject_reasons = '') AS t
    JOIN dw.policy AS p ON p.policy_no = t.policy_no
    LEFT JOIN dw.dim_policyholder AS ph ON ph.policyholder_id = p.policyholder_id AND t.claim_dt >= ph.effective_from AND t.claim_dt < ph.effective_to
    LEFT JOIN dw.dim_agent        AS ag ON ag.agent_id        = p.agent_id        AND t.claim_dt >= ag.effective_from AND t.claim_dt < ag.effective_to
    LEFT JOIN dw.dim_product      AS pr ON pr.product_code    = p.product_code
    LEFT JOIN dw.dim_branch       AS br ON br.branch_code     = ag.branch_code
    LEFT JOIN dw.dim_channel      AS ch ON ch.channel_code    = ag.channel_code
    WHERE t.rn = 1;

    BEGIN TRANSACTION;
    DELETE FROM dw.fact_claims WHERE EXISTS (SELECT 1 FROM #v WHERE #v.claim_id = dw.fact_claims.claim_id);
    INSERT INTO dw.fact_claims SELECT * FROM #v;
    SET @inserted = @@ROWCOUNT;
    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(log_id), 0) + 1, @batch_id, 'usp_load_fact_claims', 'dw.fact_claims', @inserted, 0, @rejected, @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO

CREATE PROCEDURE etl.usp_load_fact_renewals @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @rejected INT = 0, @inserted INT = 0;

    IF OBJECT_ID('tempdb..#t') IS NOT NULL DROP TABLE #t;
    CREATE TABLE #t WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  renewal_id, policy_no, due_dt, renewed_dt, renewed_flag, renewal_yr, premium_amt,
            CONCAT(CASE WHEN renewal_id = ''  THEN 'MISSING_ID;' ELSE '' END,
                   CASE WHEN policy_no = ''   THEN 'MISSING_POLICY;' ELSE '' END,
                   CASE WHEN policy_no <> '' AND NOT EXISTS (SELECT 1 FROM dw.policy p WHERE p.policy_no = x.policy_no) THEN 'ORPHAN_POLICY;' ELSE '' END,
                   CASE WHEN due_dt IS NULL   THEN 'INVALID_RENEWAL_DUE_DATE;' ELSE '' END,
                   CASE WHEN renewed_flag NOT IN ('Y', 'N') THEN 'INVALID_RENEWED_FLAG;' ELSE '' END,
                   CASE WHEN renewed_flag = 'Y' AND renewed_dt IS NULL THEN 'RENEWED_WITHOUT_DATE;' ELSE '' END,
                   CASE WHEN premium_amt IS NULL OR premium_amt < 0 THEN 'INVALID_PREMIUM;' ELSE '' END,
                   CASE WHEN renewal_yr IS NULL THEN 'INVALID_RENEWAL_YEAR;' ELSE '' END) AS reject_reasons
    FROM (
        SELECT LTRIM(RTRIM(ISNULL(renewal_id, ''))) AS renewal_id, LTRIM(RTRIM(ISNULL(policy_no, ''))) AS policy_no,
               TRY_CONVERT(DATE, renewal_due_date, 23) AS due_dt, TRY_CONVERT(DATE, NULLIF(renewal_date, ''), 23) AS renewed_dt,
               LTRIM(RTRIM(ISNULL(renewed_flag, ''))) AS renewed_flag, TRY_CONVERT(TINYINT, renewal_year) AS renewal_yr,
               TRY_CONVERT(DECIMAL(18,2), renewal_premium) AS premium_amt
        FROM stg.renewals
    ) AS x;

    INSERT INTO dq.rejected_rows
    SELECT @batch_id, 'dw.fact_renewals', renewal_id, reject_reasons, SYSUTCDATETIME() FROM #t WHERE reject_reasons <> '';
    SET @rejected = @@ROWCOUNT;

    IF OBJECT_ID('tempdb..#v') IS NOT NULL DROP TABLE #v;
    CREATE TABLE #v WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  t.renewal_id, t.policy_no, CAST(CONVERT(CHAR(8), t.due_dt, 112) AS INT) AS date_key,
            ISNULL(CAST(CONVERT(CHAR(8), t.renewed_dt, 112) AS INT), -1) AS renewed_date_key,
            ISNULL(ph.policyholder_sk, -1) AS policyholder_key, ISNULL(ag.agent_sk, -1) AS agent_key,
            ISNULL(pr.product_sk, -1) AS product_key, ISNULL(br.branch_sk, -1) AS branch_key, ISNULL(ch.channel_sk, -1) AS channel_key,
            t.renewal_yr AS renewal_year, CASE WHEN t.renewed_flag = 'Y' THEN 1 ELSE 0 END AS renewed,
            t.premium_amt AS renewal_premium, DATEDIFF(DAY, t.due_dt, t.renewed_dt) AS days_to_renew
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY renewal_id ORDER BY (SELECT NULL)) AS rn FROM #t WHERE reject_reasons = '') AS t
    JOIN dw.policy AS p ON p.policy_no = t.policy_no
    LEFT JOIN dw.dim_policyholder AS ph ON ph.policyholder_id = p.policyholder_id AND t.due_dt >= ph.effective_from AND t.due_dt < ph.effective_to
    LEFT JOIN dw.dim_agent        AS ag ON ag.agent_id        = p.agent_id        AND t.due_dt >= ag.effective_from AND t.due_dt < ag.effective_to
    LEFT JOIN dw.dim_product      AS pr ON pr.product_code    = p.product_code
    LEFT JOIN dw.dim_branch       AS br ON br.branch_code     = ag.branch_code
    LEFT JOIN dw.dim_channel      AS ch ON ch.channel_code    = ag.channel_code
    WHERE t.rn = 1;

    BEGIN TRANSACTION;
    DELETE FROM dw.fact_renewals WHERE EXISTS (SELECT 1 FROM #v WHERE #v.renewal_id = dw.fact_renewals.renewal_id);
    INSERT INTO dw.fact_renewals SELECT * FROM #v;
    SET @inserted = @@ROWCOUNT;
    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(log_id), 0) + 1, @batch_id, 'usp_load_fact_renewals', 'dw.fact_renewals', @inserted, 0, @rejected, @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO

CREATE PROCEDURE etl.usp_load_fact_policy_transactions @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @started DATETIME2(0) = SYSUTCDATETIME(), @rejected INT = 0, @inserted INT = 0;

    IF OBJECT_ID('tempdb..#t') IS NOT NULL DROP TABLE #t;
    CREATE TABLE #t WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  txn_id, policy_no, txn_dt, txn_type, amt,
            CONCAT(CASE WHEN txn_id = ''    THEN 'MISSING_ID;' ELSE '' END,
                   CASE WHEN policy_no = '' THEN 'MISSING_POLICY;' ELSE '' END,
                   CASE WHEN policy_no <> '' AND NOT EXISTS (SELECT 1 FROM dw.policy p WHERE p.policy_no = x.policy_no) THEN 'ORPHAN_POLICY;' ELSE '' END,
                   CASE WHEN txn_dt IS NULL THEN 'INVALID_TXN_DATE;' ELSE '' END,
                   CASE WHEN txn_type NOT IN ('ISSUE', 'ENDORSEMENT', 'LAPSE', 'REVIVAL', 'SURRENDER') THEN 'UNKNOWN_TXN_TYPE;' ELSE '' END,
                   CASE WHEN amt IS NULL OR amt < 0 THEN 'INVALID_AMOUNT;' ELSE '' END) AS reject_reasons
    FROM (
        SELECT LTRIM(RTRIM(ISNULL(txn_id, ''))) AS txn_id, LTRIM(RTRIM(ISNULL(policy_no, ''))) AS policy_no,
               TRY_CONVERT(DATE, txn_date, 23) AS txn_dt, LTRIM(RTRIM(ISNULL(txn_type, ''))) AS txn_type,
               TRY_CONVERT(DECIMAL(18,2), amount) AS amt
        FROM stg.policy_transactions
    ) AS x;

    INSERT INTO dq.rejected_rows
    SELECT @batch_id, 'dw.fact_policy_transactions', txn_id, reject_reasons, SYSUTCDATETIME() FROM #t WHERE reject_reasons <> '';
    SET @rejected = @@ROWCOUNT;

    IF OBJECT_ID('tempdb..#v') IS NOT NULL DROP TABLE #v;
    CREATE TABLE #v WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT  t.txn_id, t.policy_no, CAST(CONVERT(CHAR(8), t.txn_dt, 112) AS INT) AS date_key,
            ISNULL(ph.policyholder_sk, -1) AS policyholder_key, ISNULL(ag.agent_sk, -1) AS agent_key,
            ISNULL(pr.product_sk, -1) AS product_key, ISNULL(br.branch_sk, -1) AS branch_key, ISNULL(ch.channel_sk, -1) AS channel_key,
            t.txn_type, t.amt AS amount
    FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY txn_id ORDER BY (SELECT NULL)) AS rn FROM #t WHERE reject_reasons = '') AS t
    JOIN dw.policy AS p ON p.policy_no = t.policy_no
    LEFT JOIN dw.dim_policyholder AS ph ON ph.policyholder_id = p.policyholder_id AND t.txn_dt >= ph.effective_from AND t.txn_dt < ph.effective_to
    LEFT JOIN dw.dim_agent        AS ag ON ag.agent_id        = p.agent_id        AND t.txn_dt >= ag.effective_from AND t.txn_dt < ag.effective_to
    LEFT JOIN dw.dim_product      AS pr ON pr.product_code    = p.product_code
    LEFT JOIN dw.dim_branch       AS br ON br.branch_code     = ag.branch_code
    LEFT JOIN dw.dim_channel      AS ch ON ch.channel_code    = ag.channel_code
    WHERE t.rn = 1;

    BEGIN TRANSACTION;
    DELETE FROM dw.fact_policy_transactions WHERE EXISTS (SELECT 1 FROM #v WHERE #v.txn_id = dw.fact_policy_transactions.txn_id);
    INSERT INTO dw.fact_policy_transactions SELECT * FROM #v;
    SET @inserted = @@ROWCOUNT;
    COMMIT TRANSACTION;

    INSERT INTO etl.load_log (log_id, batch_id, proc_name, target_table, rows_inserted, rows_updated, rows_rejected, started_at, finished_at)
    SELECT ISNULL(MAX(log_id), 0) + 1, @batch_id, 'usp_load_fact_policy_transactions', 'dw.fact_policy_transactions', @inserted, 0, @rejected,
           @started, SYSUTCDATETIME()
    FROM etl.load_log;
END;
GO

-- orchestration entry point used by ADF: dimensions first (facts need their keys), then facts, then checks
CREATE PROCEDURE etl.usp_run_daily_load @batch_id VARCHAR(40)
AS
BEGIN
    EXEC etl.usp_load_dim_type1                 @batch_id;
    EXEC etl.usp_load_dim_policyholder          @batch_id;
    EXEC etl.usp_load_dim_agent                 @batch_id;
    EXEC etl.usp_load_policy                    @batch_id;
    EXEC etl.usp_load_fact_policy_transactions  @batch_id;
    EXEC etl.usp_load_fact_premiums             @batch_id;
    EXEC etl.usp_load_fact_claims               @batch_id;
    EXEC etl.usp_load_fact_renewals             @batch_id;
    EXEC dq.usp_run_checks                      @batch_id;
END;
GO
