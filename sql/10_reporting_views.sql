-- Reporting views consumed by Power BI (Import or DirectQuery). Business logic stays here, not in the report.

CREATE VIEW dw.vw_premium_collection AS
SELECT d.fiscal_year, d.year_number, d.month_number, d.month_name, p.product_category, p.product_name,
       b.region, b.branch_name, c.channel_name,
       COUNT_BIG(*) AS invoices, SUM(f.due_amount) AS premium_due, SUM(f.paid_amount) AS premium_collected,
       SUM(CASE WHEN f.premium_status = 'UNPAID' THEN f.due_amount ELSE 0 END) AS premium_outstanding,
       SUM(CASE WHEN f.premium_status = 'LATE' THEN 1 ELSE 0 END) AS late_invoices
FROM dw.fact_premiums AS f
JOIN dw.dim_date    AS d ON d.date_key = f.date_key
JOIN dw.dim_product AS p ON p.product_sk = f.product_key
JOIN dw.dim_branch  AS b ON b.branch_sk = f.branch_key
JOIN dw.dim_channel AS c ON c.channel_sk = f.channel_key
GROUP BY d.fiscal_year, d.year_number, d.month_number, d.month_name, p.product_category, p.product_name, b.region, b.branch_name, c.channel_name;
GO

-- Persistency = share of renewals due that were actually renewed, by renewal year (1 = first renewal, i.e. 13th month)
CREATE VIEW dw.vw_persistency AS
SELECT d.fiscal_year, f.renewal_year, p.product_category, b.region,
       COUNT_BIG(*) AS renewals_due, SUM(CAST(f.renewed AS INT)) AS renewals_paid,
       CAST(SUM(CAST(f.renewed AS INT)) * 1.0 / NULLIF(COUNT_BIG(*), 0) AS DECIMAL(9,4)) AS persistency_rate,
       SUM(f.renewal_premium) AS premium_due
FROM dw.fact_renewals AS f
JOIN dw.dim_date    AS d ON d.date_key = f.date_key
JOIN dw.dim_product AS p ON p.product_sk = f.product_key
JOIN dw.dim_branch  AS b ON b.branch_sk = f.branch_key
GROUP BY d.fiscal_year, f.renewal_year, p.product_category, b.region;
GO

CREATE VIEW dw.vw_claims AS
SELECT d.fiscal_year, d.month_number, p.product_category, f.claim_type, f.claim_status, b.region,
       COUNT_BIG(*) AS claims, SUM(f.claimed_amount) AS claimed_amount, SUM(f.approved_amount) AS approved_amount
FROM dw.fact_claims AS f
JOIN dw.dim_date    AS d ON d.date_key = f.date_key
JOIN dw.dim_product AS p ON p.product_sk = f.product_key
JOIN dw.dim_branch  AS b ON b.branch_sk = f.branch_key
GROUP BY d.fiscal_year, d.month_number, p.product_category, f.claim_type, f.claim_status, b.region;
GO

-- Agent performance uses the agent attributes that were valid when each premium was due (SCD2 history preserved):
-- an agent who moved branch is credited to the old branch for old premiums and the new branch afterwards.
CREATE VIEW dw.vw_agent_performance AS
SELECT d.fiscal_year, a.agent_id, a.agent_name, a.agent_tier, b.branch_name, b.region,
       COUNT_BIG(*) AS invoices, SUM(f.paid_amount) AS premium_collected,
       SUM(CASE WHEN f.premium_status = 'PAID' THEN 1 ELSE 0 END) * 1.0 / NULLIF(COUNT_BIG(*), 0) AS on_time_rate
FROM dw.fact_premiums AS f
JOIN dw.dim_date   AS d ON d.date_key = f.date_key
JOIN dw.dim_agent  AS a ON a.agent_sk = f.agent_key
JOIN dw.dim_branch AS b ON b.branch_sk = f.branch_key
GROUP BY d.fiscal_year, a.agent_id, a.agent_name, a.agent_tier, b.branch_name, b.region;
GO

-- Policyholders as they are today
CREATE VIEW dw.vw_policyholder_current AS
SELECT policyholder_sk, policyholder_id, full_name, gender, date_of_birth, marital_status, city, state, risk_tier
FROM dw.dim_policyholder WHERE is_current = 1 AND policyholder_sk <> -1;
GO
