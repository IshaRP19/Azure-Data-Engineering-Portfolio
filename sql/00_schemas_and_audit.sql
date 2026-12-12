-- Azure Synapse Analytics (dedicated SQL pool). Run in the pool database, in numeric file order.
-- Demo project: all names and data are synthetic.

CREATE SCHEMA stg;   -- raw landing copies of the source files (everything VARCHAR)
GO
CREATE SCHEMA dw;    -- dimensional model served to BI
GO
CREATE SCHEMA etl;   -- load procedures and audit
GO
CREATE SCHEMA dq;    -- rejected rows and validation results
GO

-- one row per procedure execution
CREATE TABLE etl.load_log
(
    log_id        INT           NOT NULL,
    batch_id      VARCHAR(40)   NOT NULL,
    proc_name     VARCHAR(128)  NOT NULL,
    target_table  VARCHAR(128)  NOT NULL,
    rows_inserted INT           NULL,
    rows_updated  INT           NULL,
    rows_rejected INT           NULL,
    started_at    DATETIME2(0)  NOT NULL,
    finished_at   DATETIME2(0)  NULL
)
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
GO

-- metadata that drives the ADF copy loop (see adf/pipeline/pl_load_insurance_dw.json)
CREATE TABLE etl.feed_control
(
    feed_name        VARCHAR(60)  NOT NULL,
    source_folder    VARCHAR(200) NOT NULL,
    file_name        VARCHAR(100) NOT NULL,
    target_table     VARCHAR(128) NOT NULL,
    is_active        BIT          NOT NULL
)
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
GO

INSERT INTO etl.feed_control VALUES ('policyholders',       'landing/policy_admin', 'policyholders.csv',       'stg.policyholders',       1);
INSERT INTO etl.feed_control VALUES ('agents',              'landing/policy_admin', 'agents.csv',              'stg.agents',              1);
INSERT INTO etl.feed_control VALUES ('products',            'landing/reference',    'products.csv',            'stg.products',            1);
INSERT INTO etl.feed_control VALUES ('branches',            'landing/reference',    'branches.csv',            'stg.branches',            1);
INSERT INTO etl.feed_control VALUES ('channels',            'landing/reference',    'channels.csv',            'stg.channels',            1);
INSERT INTO etl.feed_control VALUES ('policies',            'landing/policy_admin', 'policies.csv',            'stg.policies',            1);
INSERT INTO etl.feed_control VALUES ('policy_transactions', 'landing/policy_admin', 'policy_transactions.csv', 'stg.policy_transactions', 1);
INSERT INTO etl.feed_control VALUES ('premiums',            'landing/finance',      'premiums.csv',            'stg.premiums',            1);
INSERT INTO etl.feed_control VALUES ('claims',              'landing/claims',       'claims.csv',              'stg.claims',              1);
INSERT INTO etl.feed_control VALUES ('renewals',            'landing/policy_admin', 'renewals.csv',            'stg.renewals',            1);
GO

-- rows that failed validation: kept (not silently dropped) so they can be fixed at source and replayed
CREATE TABLE dq.rejected_rows
(
    batch_id       VARCHAR(40)   NOT NULL,
    table_name     VARCHAR(128)  NOT NULL,
    business_key   VARCHAR(100)  NULL,
    reject_reasons VARCHAR(500)  NOT NULL,
    rejected_at    DATETIME2(0)  NOT NULL
)
WITH (DISTRIBUTION = ROUND_ROBIN, CLUSTERED COLUMNSTORE INDEX);
GO

CREATE TABLE dq.check_results
(
    batch_id    VARCHAR(40)   NOT NULL,
    check_name  VARCHAR(200)  NOT NULL,
    violations  BIGINT        NOT NULL,
    checked_at  DATETIME2(0)  NOT NULL
)
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
GO
