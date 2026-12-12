# Data model

Star schema: **4 fact tables** and **6 dimensions** (plus the `dw.policy` lookup used only while loading facts).
All data is synthetic.

```mermaid
erDiagram
  dim_date ||--o{ fact_premiums : date_key
  dim_date ||--o{ fact_claims : date_key
  dim_date ||--o{ fact_renewals : date_key
  dim_date ||--o{ fact_policy_transactions : date_key
  dim_policyholder ||--o{ fact_premiums : policyholder_key
  dim_policyholder ||--o{ fact_claims : policyholder_key
  dim_policyholder ||--o{ fact_renewals : policyholder_key
  dim_policyholder ||--o{ fact_policy_transactions : policyholder_key
  dim_agent ||--o{ fact_premiums : agent_key
  dim_agent ||--o{ fact_claims : agent_key
  dim_agent ||--o{ fact_renewals : agent_key
  dim_agent ||--o{ fact_policy_transactions : agent_key
  dim_product ||--o{ fact_premiums : product_key
  dim_branch ||--o{ fact_premiums : branch_key
  dim_channel ||--o{ fact_premiums : channel_key
  dim_policyholder { int policyholder_sk PK
    string policyholder_id "business key"
    string city "tracked"
    string marital_status "tracked"
    string risk_tier "tracked"
    date effective_from
    date effective_to
    bit is_current }
  dim_agent { int agent_sk PK
    string agent_id "business key"
    string branch_code "tracked"
    string agent_tier "tracked"
    date effective_from
    date effective_to
    bit is_current }
  fact_premiums { string premium_id "grain: one premium due"
    int date_key
    int paid_date_key
    decimal due_amount
    decimal paid_amount
    string premium_status }
  fact_claims { string claim_id "grain: one claim"
    decimal claimed_amount
    decimal approved_amount
    bit is_approved }
  fact_renewals { string renewal_id "grain: one renewal due"
    tinyint renewal_year
    bit renewed
    int days_to_renew }
  fact_policy_transactions { string txn_id "grain: one transaction"
    string txn_type
    decimal amount }
```
(`fact_claims`, `fact_renewals` and `fact_policy_transactions` carry the same five dimension keys as `fact_premiums`; the diagram only draws them once to stay readable.)

| Table | Type | Grain / history | Distribution |
|---|---|---|---|
| `dim_date` | calendar | one row per day, fiscal year Apr–Mar | replicate |
| `dim_policyholder` | **SCD2** | tracked: marital status, city, state, risk tier | replicate |
| `dim_agent` | **SCD2** | tracked: branch, channel, tier | replicate |
| `dim_product`, `dim_branch`, `dim_channel` | SCD1 | overwrite | replicate |
| `fact_premiums` | transaction | one premium due (paid / late / unpaid) | hash(`policy_no`) + CCI |
| `fact_claims` | transaction | one claim | hash(`policy_no`) + CCI |
| `fact_renewals` | transaction | one renewal due, flag renewed or not | hash(`policy_no`) + CCI |
| `fact_policy_transactions` | transaction | issue, endorsement, lapse, revival, surrender | hash(`policy_no`) + CCI |

Every dimension has an **Unknown member** (`-1`) so a fact never loses a row because a key could not be resolved.
`premium_status`: `UNPAID` (no payment), `LATE` (paid more than 30 days after due), `PAID`.
