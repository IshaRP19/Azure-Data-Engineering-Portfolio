# Performance results

> **Status: template.** The README mentions a 20% query-speed improvement on 5M+ row tables; that came from production work and is
> not reproduced here. Fill this table with numbers measured on **your own Synapse pool** using the synthetic data at the size below.
> Do not publish figures you have not measured.

## 1. Build a large dataset

```bash
python scripts/generate_demo_data.py --policies 1000000 --policyholders 400000 --agents 5000 --out /tmp/big   # ~5 premium rows per policy => about 5M premium rows
# upload /tmp/big/day1 and day2 to ADLS and run pl_load_insurance_dw
```

## 2. Measure (see `sql/09_performance_tuning.sql`)

Run each query 3 times, keep the median `total_elapsed_time` from `sys.dm_pdw_exec_requests` (label queries with `OPTION (LABEL = ...)`).
Change **one** thing at a time. Same DWU level before and after.

| # | Technique | Query | Before (ms) | After (ms) | Change |
|---|---|---|---:|---:|---:|
| 1 | Statistics created / updated | collection by product and fiscal year | | | |
| 2 | Hash distribution on `policy_no` vs round-robin | premiums join claims on `policy_no` | | | |
| 3 | Replicated dimension vs round-robin dimension | premiums by region (join dim_branch) | | | |
| 4 | Columnstore REORGANIZE after trickle loads | full scan aggregate | | | |
| 5 | Sargable date filter (`date_key` range vs `YEAR(...)`) | premiums for one fiscal year | | | |
| 6 | Materialized view | monthly premium by product | | | |
| 7 | Result-set caching | repeated dashboard query | | | |

## 3. Environment

| | |
|---|---|
| Pool size (DWU) | |
| Rows per fact table | |
| Date measured | |

Attach screenshots (query plan / DMV output) under `docs/images/`.
