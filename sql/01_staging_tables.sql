-- Staging = exact text copy of the files. Typing and validation happen in the load procedures, so a bad value
-- can never fail the file load. Round-robin heap is the fastest target for COPY INTO.

CREATE TABLE stg.policyholders (policyholder_id VARCHAR(50), full_name VARCHAR(200), gender VARCHAR(10), date_of_birth VARCHAR(30),
    marital_status VARCHAR(30), city VARCHAR(100), state VARCHAR(100), risk_tier VARCHAR(20), updated_at VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.agents (agent_id VARCHAR(50), agent_name VARCHAR(200), branch_code VARCHAR(20), channel_code VARCHAR(20),
    agent_tier VARCHAR(20), updated_at VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.products (product_code VARCHAR(20), product_name VARCHAR(100), product_category VARCHAR(30), term_years VARCHAR(10))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.branches (branch_code VARCHAR(20), branch_name VARCHAR(100), city VARCHAR(100), region VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.channels (channel_code VARCHAR(20), channel_name VARCHAR(100))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.policies (policy_no VARCHAR(30), policyholder_id VARCHAR(50), agent_id VARCHAR(50), product_code VARCHAR(20),
    sum_assured VARCHAR(30), annual_premium VARCHAR(30), premium_frequency VARCHAR(20), issue_date VARCHAR(30), updated_at VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.policy_transactions (txn_id VARCHAR(30), policy_no VARCHAR(30), txn_date VARCHAR(30), txn_type VARCHAR(30), amount VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.premiums (premium_id VARCHAR(30), policy_no VARCHAR(30), due_date VARCHAR(30), due_amount VARCHAR(30),
    paid_date VARCHAR(30), paid_amount VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.claims (claim_id VARCHAR(30), policy_no VARCHAR(30), claim_date VARCHAR(30), claim_type VARCHAR(30),
    claimed_amount VARCHAR(30), approved_amount VARCHAR(30), claim_status VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
CREATE TABLE stg.renewals (renewal_id VARCHAR(30), policy_no VARCHAR(30), renewal_due_date VARCHAR(30), renewal_year VARCHAR(10),
    renewed_flag VARCHAR(5), renewal_date VARCHAR(30), renewal_premium VARCHAR(30))
WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);
GO
