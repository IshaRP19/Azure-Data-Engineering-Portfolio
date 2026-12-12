-- Post-load validation. Every check counts violations; 0 = healthy. Results are stored per batch in dq.check_results so a
-- failed run is visible (ADF fails the pipeline when any violation is found -- see pl_load_insurance_dw).
-- Python twin: warehouse/validate.py (run on the sample data in CI).

CREATE PROCEDURE dq.usp_run_checks @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    IF OBJECT_ID('tempdb..#r') IS NOT NULL DROP TABLE #r;
    CREATE TABLE #r (check_name VARCHAR(200) NOT NULL, violations BIGINT NOT NULL) WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);

    -- ---- SCD2 integrity (policyholder, agent): exactly one current row, no gaps/overlaps, sane intervals
    INSERT INTO #r SELECT 'dim_policyholder.keys_with_multiple_current', COUNT(*) FROM (
        SELECT policyholder_id FROM dw.dim_policyholder WHERE is_current = 1 GROUP BY policyholder_id HAVING COUNT(*) > 1) x;
    INSERT INTO #r SELECT 'dim_policyholder.keys_without_current', COUNT(*) FROM (
        SELECT policyholder_id FROM dw.dim_policyholder GROUP BY policyholder_id HAVING SUM(CAST(is_current AS INT)) = 0) x;
    INSERT INTO #r SELECT 'dim_policyholder.overlap_or_gap', COUNT(*) FROM (
        SELECT effective_to, LEAD(effective_from) OVER (PARTITION BY policyholder_id ORDER BY effective_from) AS next_from
        FROM dw.dim_policyholder) x WHERE next_from IS NOT NULL AND next_from <> effective_to;
    INSERT INTO #r SELECT 'dim_policyholder.from_not_before_to', COUNT(*) FROM dw.dim_policyholder WHERE effective_from >= effective_to;
    INSERT INTO #r SELECT 'dim_policyholder.current_flag_mismatch', COUNT(*) FROM dw.dim_policyholder
        WHERE (is_current = 1 AND effective_to <> '9999-12-31') OR (is_current = 0 AND effective_to = '9999-12-31');

    INSERT INTO #r SELECT 'dim_agent.keys_with_multiple_current', COUNT(*) FROM (
        SELECT agent_id FROM dw.dim_agent WHERE is_current = 1 GROUP BY agent_id HAVING COUNT(*) > 1) x;
    INSERT INTO #r SELECT 'dim_agent.keys_without_current', COUNT(*) FROM (
        SELECT agent_id FROM dw.dim_agent GROUP BY agent_id HAVING SUM(CAST(is_current AS INT)) = 0) x;
    INSERT INTO #r SELECT 'dim_agent.overlap_or_gap', COUNT(*) FROM (
        SELECT effective_to, LEAD(effective_from) OVER (PARTITION BY agent_id ORDER BY effective_from) AS next_from
        FROM dw.dim_agent) x WHERE next_from IS NOT NULL AND next_from <> effective_to;
    INSERT INTO #r SELECT 'dim_agent.from_not_before_to', COUNT(*) FROM dw.dim_agent WHERE effective_from >= effective_to;

    -- ---- surrogate / natural key uniqueness (constraints are NOT ENFORCED in Synapse, so we test them)
    INSERT INTO #r SELECT 'dim_policyholder.duplicate_sk', COUNT(*) - COUNT(DISTINCT policyholder_sk) FROM dw.dim_policyholder;
    INSERT INTO #r SELECT 'dim_agent.duplicate_sk', COUNT(*) - COUNT(DISTINCT agent_sk) FROM dw.dim_agent;
    INSERT INTO #r SELECT 'dim_product.duplicate_code', COUNT(*) - COUNT(DISTINCT product_code) FROM dw.dim_product;
    INSERT INTO #r SELECT 'dim_branch.duplicate_code', COUNT(*) - COUNT(DISTINCT branch_code) FROM dw.dim_branch;
    INSERT INTO #r SELECT 'dim_channel.duplicate_code', COUNT(*) - COUNT(DISTINCT channel_code) FROM dw.dim_channel;
    INSERT INTO #r SELECT 'fact_premiums.duplicate_id', COUNT(*) - COUNT(DISTINCT premium_id) FROM dw.fact_premiums;
    INSERT INTO #r SELECT 'fact_claims.duplicate_id', COUNT(*) - COUNT(DISTINCT claim_id) FROM dw.fact_claims;
    INSERT INTO #r SELECT 'fact_renewals.duplicate_id', COUNT(*) - COUNT(DISTINCT renewal_id) FROM dw.fact_renewals;
    INSERT INTO #r SELECT 'fact_policy_transactions.duplicate_id', COUNT(*) - COUNT(DISTINCT txn_id) FROM dw.fact_policy_transactions;

    -- ---- referential integrity: every fact key must exist in its dimension (the Unknown member -1 counts as existing)
    INSERT INTO #r SELECT 'fact_premiums.policyholder_key.orphan', COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_policyholder d WHERE d.policyholder_sk = f.policyholder_key);
    INSERT INTO #r SELECT 'fact_premiums.agent_key.orphan',        COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_agent d        WHERE d.agent_sk = f.agent_key);
    INSERT INTO #r SELECT 'fact_premiums.product_key.orphan',      COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_product d      WHERE d.product_sk = f.product_key);
    INSERT INTO #r SELECT 'fact_premiums.branch_key.orphan',       COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_branch d       WHERE d.branch_sk = f.branch_key);
    INSERT INTO #r SELECT 'fact_premiums.channel_key.orphan',      COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_channel d      WHERE d.channel_sk = f.channel_key);
    INSERT INTO #r SELECT 'fact_premiums.date_key.orphan',         COUNT(*) FROM dw.fact_premiums f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date d         WHERE d.date_key = f.date_key);
    INSERT INTO #r SELECT 'fact_claims.policyholder_key.orphan',   COUNT(*) FROM dw.fact_claims f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_policyholder d WHERE d.policyholder_sk = f.policyholder_key);
    INSERT INTO #r SELECT 'fact_claims.agent_key.orphan',          COUNT(*) FROM dw.fact_claims f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_agent d        WHERE d.agent_sk = f.agent_key);
    INSERT INTO #r SELECT 'fact_claims.date_key.orphan',           COUNT(*) FROM dw.fact_claims f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date d         WHERE d.date_key = f.date_key);
    INSERT INTO #r SELECT 'fact_renewals.policyholder_key.orphan', COUNT(*) FROM dw.fact_renewals f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_policyholder d WHERE d.policyholder_sk = f.policyholder_key);
    INSERT INTO #r SELECT 'fact_renewals.agent_key.orphan',        COUNT(*) FROM dw.fact_renewals f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_agent d        WHERE d.agent_sk = f.agent_key);
    INSERT INTO #r SELECT 'fact_renewals.date_key.orphan',         COUNT(*) FROM dw.fact_renewals f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date d         WHERE d.date_key = f.date_key);
    INSERT INTO #r SELECT 'fact_policy_transactions.policyholder_key.orphan', COUNT(*) FROM dw.fact_policy_transactions f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_policyholder d WHERE d.policyholder_sk = f.policyholder_key);
    INSERT INTO #r SELECT 'fact_policy_transactions.date_key.orphan',         COUNT(*) FROM dw.fact_policy_transactions f WHERE NOT EXISTS (SELECT 1 FROM dw.dim_date d WHERE d.date_key = f.date_key);

    -- ---- facts that fell back to the Unknown member although the policy exists = a dimension problem
    INSERT INTO #r SELECT 'fact_premiums.policyholder_key.unknown_member', COUNT(*) FROM dw.fact_premiums WHERE policyholder_key = -1;
    INSERT INTO #r SELECT 'fact_premiums.agent_key.unknown_member',        COUNT(*) FROM dw.fact_premiums WHERE agent_key = -1;
    INSERT INTO #r SELECT 'fact_premiums.product_key.unknown_member',      COUNT(*) FROM dw.fact_premiums WHERE product_key = -1;
    INSERT INTO #r SELECT 'fact_claims.policyholder_key.unknown_member',   COUNT(*) FROM dw.fact_claims WHERE policyholder_key = -1;
    INSERT INTO #r SELECT 'fact_renewals.policyholder_key.unknown_member', COUNT(*) FROM dw.fact_renewals WHERE policyholder_key = -1;

    -- ---- point-in-time correctness: the policyholder version a premium points to must have been valid on its due date
    INSERT INTO #r SELECT 'fact_premiums.version_not_valid_on_event_date', COUNT(*)
    FROM dw.fact_premiums f
    JOIN dw.dim_policyholder d ON d.policyholder_sk = f.policyholder_key
    WHERE f.policyholder_key <> -1
      AND NOT (CONVERT(DATE, CONVERT(CHAR(8), f.date_key)) >= d.effective_from AND CONVERT(DATE, CONVERT(CHAR(8), f.date_key)) < d.effective_to);

    -- ---- business-rule sanity
    INSERT INTO #r SELECT 'fact_premiums.negative_amounts', COUNT(*) FROM dw.fact_premiums WHERE due_amount < 0 OR paid_amount < 0;
    INSERT INTO #r SELECT 'fact_premiums.unpaid_with_paid_amount', COUNT(*) FROM dw.fact_premiums WHERE premium_status = 'UNPAID' AND paid_amount <> 0;
    INSERT INTO #r SELECT 'fact_claims.approved_gt_claimed', COUNT(*) FROM dw.fact_claims WHERE approved_amount > claimed_amount;
    INSERT INTO #r SELECT 'fact_renewals.renewed_without_date', COUNT(*) FROM dw.fact_renewals WHERE renewed = 1 AND renewed_date_key = -1;

    -- (Row-count reconciliation staged = loaded + rejected + duplicates is asserted in the Python tests, where all three
    --  numbers are available; in Synapse the per-procedure counts are in etl.load_log and dq.rejected_rows.)

    INSERT INTO dq.check_results SELECT @batch_id, check_name, violations, SYSUTCDATETIME() FROM #r;

    -- fail the load (and the ADF pipeline) when any check finds a violation
    IF EXISTS (SELECT 1 FROM #r WHERE violations <> 0)
        THROW 51000, 'Data quality checks failed; see dq.check_results for the batch.', 1;
END;
GO
-- Review:  SELECT * FROM dq.check_results WHERE violations <> 0 ORDER BY checked_at DESC;
--          SELECT table_name, reject_reasons, COUNT(*) FROM dq.rejected_rows GROUP BY table_name, reject_reasons;
