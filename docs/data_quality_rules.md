# Data quality

Two layers: **row-level rules** while loading facts (bad rows are quarantined with a reason, not dropped) and
**warehouse checks** after the load (any violation fails the pipeline).

## Row-level rules (`etl.usp_load_fact_*`, `warehouse/build.py`)

| Fact | Rejected when |
|---|---|
| all | `MISSING_ID`, `MISSING_POLICY`, `ORPHAN_POLICY` (policy not in `dw.policy`), invalid date |
| premiums | `INVALID_DUE_AMOUNT` / `INVALID_PAID_AMOUNT` (non-numeric or negative), `INVALID_PAID_DATE` |
| claims | `INVALID_CLAIMED_AMOUNT`, `INVALID_APPROVED_AMOUNT`, `APPROVED_GT_CLAIMED`, `UNKNOWN_CLAIM_TYPE`, `UNKNOWN_CLAIM_STATUS` |
| renewals | `INVALID_RENEWED_FLAG`, `RENEWED_WITHOUT_DATE`, `INVALID_PREMIUM`, `INVALID_RENEWAL_YEAR` |
| transactions | `UNKNOWN_TXN_TYPE`, `INVALID_AMOUNT` |

Exact or key duplicates inside a batch are collapsed to one row. Rejects are stored in `dq.rejected_rows`
(`batch_id`, table, business key, reasons) and published for the sample data in `docs/sample_output/rejected_*.csv`.

## Warehouse checks (`dq.usp_run_checks`, Python twin `warehouse/validate.py`)

* SCD2: one current version per key, no gaps/overlaps, `effective_from < effective_to`, current flag consistent with `9999-12-31`
* Uniqueness of surrogate keys, business codes and fact ids (Synapse does not enforce constraints)
* Referential integrity: every fact key exists in its dimension (Unknown member counts as existing)
* No fact resolved to the Unknown member when the policy exists
* Point-in-time: the dimension version behind a fact was valid on the event date
* Business sanity: no negative amounts, unpaid premiums have zero paid amount, approved ≤ claimed, renewed rows have a renewal date

## Planted problems in the synthetic data

`scripts/generate_demo_data.py` injects an orphan policy, a negative amount, an impossible date (2025-02-30), a missing key, an exact
duplicate, approved > claimed, an unknown claim type and an unknown transaction type. `tests/test_warehouse.py` asserts that each one is
caught with the right reason.

## Honest note on "98% data accuracy"

The README's 98% figure refers to production work and cannot be reproduced from synthetic data. What this repository demonstrates is the
*mechanism* (rules, quarantine, post-load checks, run failure on violation). To quote an accuracy figure, define it (for example
"share of source rows that pass all rules") and compute it from `dq.rejected_rows` and `etl.load_log` on real runs.
