-- SCD Type 1 dimensions (overwrite) and the policy master, plus the "Unknown" member (-1) for every dimension.

CREATE PROCEDURE etl.usp_load_dim_type1 @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;

    -- Unknown members (idempotent)
    IF NOT EXISTS (SELECT 1 FROM dw.dim_product      WHERE product_sk = -1)      INSERT INTO dw.dim_product      VALUES (-1, 'UNKNOWN', 'Unknown', 'Unknown', NULL);
    IF NOT EXISTS (SELECT 1 FROM dw.dim_branch       WHERE branch_sk = -1)       INSERT INTO dw.dim_branch       VALUES (-1, 'UNKNOWN', 'Unknown', 'Unknown', 'Unknown');
    IF NOT EXISTS (SELECT 1 FROM dw.dim_channel      WHERE channel_sk = -1)      INSERT INTO dw.dim_channel      VALUES (-1, 'UNKNOWN', 'Unknown');
    IF NOT EXISTS (SELECT 1 FROM dw.dim_policyholder WHERE policyholder_sk = -1) INSERT INTO dw.dim_policyholder VALUES (-1, 'UNKNOWN', 'Unknown', NULL, NULL, 'Unknown', 'Unknown', 'Unknown', 'Unknown', REPLICATE('0', 64), '1900-01-01', '9999-12-31', 1);
    IF NOT EXISTS (SELECT 1 FROM dw.dim_agent        WHERE agent_sk = -1)        INSERT INTO dw.dim_agent        VALUES (-1, 'UNKNOWN', 'Unknown', 'Unknown', 'Unknown', 'Unknown', REPLICATE('0', 64), '1900-01-01', '9999-12-31', 1);

    -- product
    UPDATE dw.dim_product
       SET product_name = LTRIM(RTRIM(s.product_name)), product_category = LTRIM(RTRIM(s.product_category)),
           term_years = TRY_CONVERT(SMALLINT, s.term_years)
      FROM stg.products AS s
     WHERE dw.dim_product.product_code = LTRIM(RTRIM(s.product_code));
    INSERT INTO dw.dim_product (product_sk, product_code, product_name, product_category, term_years)
    SELECT (SELECT ISNULL(MAX(CASE WHEN product_sk > 0 THEN product_sk END), 0) FROM dw.dim_product) + ROW_NUMBER() OVER (ORDER BY LTRIM(RTRIM(s.product_code))),
           LTRIM(RTRIM(s.product_code)), LTRIM(RTRIM(s.product_name)), LTRIM(RTRIM(s.product_category)), TRY_CONVERT(SMALLINT, s.term_years)
    FROM stg.products AS s
    WHERE LTRIM(RTRIM(s.product_code)) <> '' AND NOT EXISTS (SELECT 1 FROM dw.dim_product d WHERE d.product_code = LTRIM(RTRIM(s.product_code)));

    -- branch
    UPDATE dw.dim_branch
       SET branch_name = LTRIM(RTRIM(s.branch_name)), city = LTRIM(RTRIM(s.city)), region = LTRIM(RTRIM(s.region))
      FROM stg.branches AS s
     WHERE dw.dim_branch.branch_code = LTRIM(RTRIM(s.branch_code));
    INSERT INTO dw.dim_branch (branch_sk, branch_code, branch_name, city, region)
    SELECT (SELECT ISNULL(MAX(CASE WHEN branch_sk > 0 THEN branch_sk END), 0) FROM dw.dim_branch) + ROW_NUMBER() OVER (ORDER BY LTRIM(RTRIM(s.branch_code))),
           LTRIM(RTRIM(s.branch_code)), LTRIM(RTRIM(s.branch_name)), LTRIM(RTRIM(s.city)), LTRIM(RTRIM(s.region))
    FROM stg.branches AS s
    WHERE LTRIM(RTRIM(s.branch_code)) <> '' AND NOT EXISTS (SELECT 1 FROM dw.dim_branch d WHERE d.branch_code = LTRIM(RTRIM(s.branch_code)));

    -- channel
    UPDATE dw.dim_channel
       SET channel_name = LTRIM(RTRIM(s.channel_name))
      FROM stg.channels AS s
     WHERE dw.dim_channel.channel_code = LTRIM(RTRIM(s.channel_code));
    INSERT INTO dw.dim_channel (channel_sk, channel_code, channel_name)
    SELECT (SELECT ISNULL(MAX(CASE WHEN channel_sk > 0 THEN channel_sk END), 0) FROM dw.dim_channel) + ROW_NUMBER() OVER (ORDER BY LTRIM(RTRIM(s.channel_code))),
           LTRIM(RTRIM(s.channel_code)), LTRIM(RTRIM(s.channel_name))
    FROM stg.channels AS s
    WHERE LTRIM(RTRIM(s.channel_code)) <> '' AND NOT EXISTS (SELECT 1 FROM dw.dim_channel d WHERE d.channel_code = LTRIM(RTRIM(s.channel_code)));
END;
GO

-- policy master: latest row per policy_no wins (updated_at)
CREATE PROCEDURE etl.usp_load_policy @batch_id VARCHAR(40)
AS
BEGIN
    SET NOCOUNT ON;
    IF OBJECT_ID('tempdb..#p') IS NOT NULL DROP TABLE #p;
    CREATE TABLE #p WITH (DISTRIBUTION = HASH(policy_no), HEAP) AS
    SELECT policy_no, policyholder_id, agent_id, product_code, sum_assured, annual_premium, premium_frequency, issue_date
    FROM (
        SELECT LTRIM(RTRIM(policy_no)) AS policy_no, LTRIM(RTRIM(policyholder_id)) AS policyholder_id,
               LTRIM(RTRIM(agent_id)) AS agent_id, LTRIM(RTRIM(product_code)) AS product_code,
               TRY_CONVERT(DECIMAL(18,2), sum_assured) AS sum_assured, TRY_CONVERT(DECIMAL(18,2), annual_premium) AS annual_premium,
               LTRIM(RTRIM(premium_frequency)) AS premium_frequency, TRY_CONVERT(DATE, issue_date, 23) AS issue_date,
               ROW_NUMBER() OVER (PARTITION BY LTRIM(RTRIM(policy_no)) ORDER BY updated_at DESC) AS r
        FROM stg.policies
        WHERE LTRIM(RTRIM(ISNULL(policy_no, ''))) <> '' AND TRY_CONVERT(DATE, issue_date, 23) IS NOT NULL
    ) AS x
    WHERE r = 1;

    DELETE FROM dw.policy WHERE EXISTS (SELECT 1 FROM #p WHERE #p.policy_no = dw.policy.policy_no);
    INSERT INTO dw.policy SELECT * FROM #p;
END;
GO
