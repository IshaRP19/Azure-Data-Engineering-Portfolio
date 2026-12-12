-- Dimensional model: 6 dimensions + 4 fact tables.
--
-- Physical design choices (Synapse dedicated SQL pool):
--   * dimensions   -> REPLICATE + clustered index: small, joined by every query, so every compute node keeps a full copy and
--                     joins need no data movement. (If dim_policyholder grows beyond a few million rows, test HASH distribution.)
--   * facts        -> HASH(policy_no) + clustered columnstore: the four facts share the distribution key, so fact-to-fact joins
--                     on policy_no are co-located; columnstore gives compression and segment elimination for scans.
--   * surrogate keys are assigned by the load procedures (ROW_NUMBER + MAX), not IDENTITY, so that -1 can be the "Unknown" member.
--   * PRIMARY KEY / UNIQUE constraints are NOT ENFORCED in Synapse; uniqueness is verified by sql/08_dq_checks.sql.
-- Half-open validity interval for SCD2 versions:  effective_from <= date < effective_to ; current row has 9999-12-31.

-- ------------------------------------------------------------------ dimensions
CREATE TABLE dw.dim_date
(
    date_key        INT          NOT NULL,   -- yyyymmdd, -1 = unknown
    full_date       DATE         NULL,
    year_number     SMALLINT     NOT NULL,
    quarter_number  TINYINT      NOT NULL,
    month_number    TINYINT      NOT NULL,
    month_name      VARCHAR(12)  NOT NULL,
    day_of_month    TINYINT      NOT NULL,
    day_of_week     TINYINT      NOT NULL,   -- 1 = Monday
    is_weekend      BIT          NOT NULL,
    fiscal_year     VARCHAR(10)  NOT NULL,   -- Indian financial year Apr-Mar, e.g. FY2025-26
    fiscal_quarter  TINYINT      NOT NULL
)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (date_key));

CREATE TABLE dw.dim_policyholder                                  -- SCD Type 2
(
    policyholder_sk  INT           NOT NULL,
    policyholder_id  VARCHAR(50)   NOT NULL,   -- business key
    full_name        VARCHAR(200)  NULL,       -- untracked (Type 1 overwrite)
    gender           VARCHAR(10)   NULL,       -- untracked
    date_of_birth    DATE          NULL,       -- untracked
    marital_status   VARCHAR(30)   NULL,       -- tracked
    city             VARCHAR(100)  NULL,       -- tracked
    state            VARCHAR(100)  NULL,       -- tracked
    risk_tier        VARCHAR(20)   NULL,       -- tracked
    row_hash         VARCHAR(64)   NOT NULL,   -- SHA-256 of the tracked columns
    effective_from   DATE          NOT NULL,
    effective_to     DATE          NOT NULL,
    is_current       BIT           NOT NULL
)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (policyholder_sk));

CREATE TABLE dw.dim_agent                                         -- SCD Type 2
(
    agent_sk        INT           NOT NULL,
    agent_id        VARCHAR(50)   NOT NULL,
    agent_name      VARCHAR(200)  NULL,        -- untracked
    branch_code     VARCHAR(20)   NULL,        -- tracked
    channel_code    VARCHAR(20)   NULL,        -- tracked
    agent_tier      VARCHAR(20)   NULL,        -- tracked
    row_hash        VARCHAR(64)   NOT NULL,
    effective_from  DATE          NOT NULL,
    effective_to    DATE          NOT NULL,
    is_current      BIT           NOT NULL
)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (agent_sk));

CREATE TABLE dw.dim_product (product_sk INT NOT NULL, product_code VARCHAR(20) NOT NULL, product_name VARCHAR(100) NULL,
    product_category VARCHAR(30) NULL, term_years SMALLINT NULL)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (product_sk));

CREATE TABLE dw.dim_branch (branch_sk INT NOT NULL, branch_code VARCHAR(20) NOT NULL, branch_name VARCHAR(100) NULL,
    city VARCHAR(100) NULL, region VARCHAR(30) NULL)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (branch_sk));

CREATE TABLE dw.dim_channel (channel_sk INT NOT NULL, channel_code VARCHAR(20) NOT NULL, channel_name VARCHAR(100) NULL)
WITH (DISTRIBUTION = REPLICATE, CLUSTERED INDEX (channel_sk));

-- policy master (needed to resolve policy -> policyholder / agent / product while loading facts)
CREATE TABLE dw.policy
(
    policy_no          VARCHAR(30)   NOT NULL,
    policyholder_id    VARCHAR(50)   NOT NULL,
    agent_id           VARCHAR(50)   NOT NULL,
    product_code       VARCHAR(20)   NOT NULL,
    sum_assured        DECIMAL(18,2) NULL,
    annual_premium     DECIMAL(18,2) NULL,
    premium_frequency  VARCHAR(20)   NULL,
    issue_date         DATE          NOT NULL
)
WITH (DISTRIBUTION = HASH(policy_no), CLUSTERED COLUMNSTORE INDEX);

-- ------------------------------------------------------------------ facts (all keys default to -1 = Unknown member)
CREATE TABLE dw.fact_policy_transactions                        -- grain: one row per policy transaction
(
    txn_id            VARCHAR(30)   NOT NULL,
    policy_no         VARCHAR(30)   NOT NULL,
    date_key          INT           NOT NULL,
    policyholder_key  INT           NOT NULL,
    agent_key         INT           NOT NULL,
    product_key       INT           NOT NULL,
    branch_key        INT           NOT NULL,
    channel_key       INT           NOT NULL,
    txn_type          VARCHAR(30)   NOT NULL,
    amount            DECIMAL(18,2) NOT NULL
)
WITH (DISTRIBUTION = HASH(policy_no), CLUSTERED COLUMNSTORE INDEX);

CREATE TABLE dw.fact_premiums                                   -- grain: one row per premium due
(
    premium_id        VARCHAR(30)   NOT NULL,
    policy_no         VARCHAR(30)   NOT NULL,
    date_key          INT           NOT NULL,                   -- due date
    paid_date_key     INT           NOT NULL,                   -- -1 when unpaid
    policyholder_key  INT           NOT NULL,
    agent_key         INT           NOT NULL,
    product_key       INT           NOT NULL,
    branch_key        INT           NOT NULL,
    channel_key       INT           NOT NULL,
    due_amount        DECIMAL(18,2) NOT NULL,
    paid_amount       DECIMAL(18,2) NOT NULL,
    days_late         INT           NULL,
    premium_status    VARCHAR(10)   NOT NULL                    -- PAID / LATE (> 30 days) / UNPAID
)
WITH (DISTRIBUTION = HASH(policy_no), CLUSTERED COLUMNSTORE INDEX);

CREATE TABLE dw.fact_claims                                     -- grain: one row per claim
(
    claim_id          VARCHAR(30)   NOT NULL,
    policy_no         VARCHAR(30)   NOT NULL,
    date_key          INT           NOT NULL,
    policyholder_key  INT           NOT NULL,
    agent_key         INT           NOT NULL,
    product_key       INT           NOT NULL,
    branch_key        INT           NOT NULL,
    channel_key       INT           NOT NULL,
    claim_type        VARCHAR(30)   NOT NULL,
    claim_status      VARCHAR(30)   NOT NULL,
    claimed_amount    DECIMAL(18,2) NOT NULL,
    approved_amount   DECIMAL(18,2) NOT NULL,
    is_approved       BIT           NOT NULL
)
WITH (DISTRIBUTION = HASH(policy_no), CLUSTERED COLUMNSTORE INDEX);

CREATE TABLE dw.fact_renewals                                   -- grain: one row per policy per renewal due
(
    renewal_id        VARCHAR(30)   NOT NULL,
    policy_no         VARCHAR(30)   NOT NULL,
    date_key          INT           NOT NULL,                   -- renewal due date
    renewed_date_key  INT           NOT NULL,                   -- -1 when not renewed
    policyholder_key  INT           NOT NULL,
    agent_key         INT           NOT NULL,
    product_key       INT           NOT NULL,
    branch_key        INT           NOT NULL,
    channel_key       INT           NOT NULL,
    renewal_year      TINYINT       NOT NULL,
    renewed           BIT           NOT NULL,
    renewal_premium   DECIMAL(18,2) NOT NULL,
    days_to_renew     INT           NULL
)
WITH (DISTRIBUTION = HASH(policy_no), CLUSTERED COLUMNSTORE INDEX);
GO
