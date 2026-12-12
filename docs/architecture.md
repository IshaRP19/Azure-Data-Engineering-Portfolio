# Architecture

```mermaid
flowchart LR
  subgraph Sources[Source systems - synthetic CSV drops]
    PA[Policy admin<br/>policyholders, agents, policies, transactions, renewals]
    FIN[Finance<br/>premiums]
    CLM[Claims]
    REF[Reference<br/>products, branches, channels]
  end
  PA & FIN & CLM & REF --> LZ[(ADLS Gen2<br/>landing)]
  subgraph ADF[Azure Data Factory - pl_load_insurance_dw]
    LK[Lookup<br/>etl.feed_control] --> FE[ForEach feed<br/>Copy activity: COPY INTO]
  end
  LZ --> FE
  FE --> STG[(stg.* <br/>text copy)]
  subgraph SYN[Synapse dedicated SQL pool]
    STG --> P1[etl.usp_load_dim_*<br/>SCD2 + Type 1]
    P1 --> DIM[(dw.dim_*)]
    STG --> P2[etl.usp_load_fact_*<br/>validate, point-in-time keys]
    DIM --> P2
    P2 --> FCT[(dw.fact_*)]
    P2 -. rejected rows .-> REJ[(dq.rejected_rows)]
    FCT --> CHK[dq.usp_run_checks]
    DIM --> CHK
    CHK --> RES[(dq.check_results)]
    FCT --> VW[dw.vw_* views<br/>+ materialized view]
  end
  VW --> PBI[Power BI]
  CHK -- violations > 0 --> FAIL{{pipeline fails}}
```

## Load sequence (`etl.usp_run_daily_load`)

1. `usp_load_dim_type1`: product, branch, channel + the Unknown (-1) member of every dimension
2. `usp_load_dim_policyholder`, `usp_load_dim_agent`: SCD Type 2
3. `usp_load_policy`: policy master (policy → policyholder, agent, product)
4. `usp_load_fact_*`: validate → quarantine → point-in-time key lookup → idempotent delete/insert
5. `dq.usp_run_checks`: integrity checks; any violation throws and fails the ADF run

Dimensions load before facts because facts need the surrogate keys. Staging is truncated and reloaded each run; the fact loads are
idempotent (matching ids are replaced), so a failed run can simply be re-run.

## Design decisions

| Decision | Why |
|---|---|
| Staging holds text only | A malformed value can never fail the file copy; typing and validation happen in SQL where bad rows can be quarantined with a reason |
| Facts hash-distributed on `policy_no`, dims replicated | Fact-to-fact joins stay local; dimension joins need no data movement. Trade-off documented in `sql/03_dimensions_and_facts.sql` |
| Clustered columnstore on facts | Compression and segment elimination for scans / aggregations |
| Surrogate key = `ROW_NUMBER() + MAX`, not `IDENTITY` | Lets `-1` be the Unknown member; fine for a single sequential loader |
| `UPDATE` + `INSERT` for SCD2, no `MERGE` | `MERGE` is discouraged for this pattern on dedicated pools; explicit steps are easier to test and reason about |
| Half-open validity `[effective_from, effective_to)` | No overlaps or gaps by construction; a date maps to exactly one version |
| Facts store the dimension version valid at event time | Historical reports show attributes as they were (e.g. an agent's branch at the time of the sale) |
| Non-enforced PK/FK in Synapse → explicit checks | Integrity is tested after every load (`sql/08_dq_checks.sql`) and the run fails loudly |

## What runs where

| Part | Verified in this repo | Needs Azure to run |
|---|---|---|
| Synthetic data, SCD2 logic, fact keys, validation rules | `pytest` against the pandas reference implementation | no |
| T-SQL in `sql/` | parsed as T-SQL (sqlglot) in CI | Synapse dedicated pool |
| ADF JSON | valid JSON, references existing procedures | Data Factory, ADLS, Key Vault |
| Power BI measures | not executed | Power BI + Synapse |
