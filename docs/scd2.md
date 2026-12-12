# Slowly Changing Dimensions (Type 2) - how it works here

Implemented twice: tested pandas reference (`warehouse/scd2.py`) and the Synapse procedures
(`sql/05_sp_load_dim_scd2.sql`: `usp_load_dim_policyholder`, `usp_load_dim_agent`).

## Rules

* **Tracked** columns create history (policyholder: marital status, city, state, risk tier; agent: branch, channel, tier).
  A SHA-256 hash of the tracked values detects a change.
* **Untracked** columns (name, gender, date of birth, agent name) are overwritten in place (Type 1) and never create a version.
* Validity is half-open: `effective_from <= date < effective_to`; the current version ends at `9999-12-31`.
* A brand-new key starts at `1900-01-01` so facts that arrive before the dimension row still find a version.
* Several changes to one key inside one batch are chained in order; a repeated value is not a change.
* A change dated before the current version's start is ignored (cannot be placed in history).
* Re-running the same batch changes nothing (idempotent).

## Worked example (from the generated sample data)

`PH000011` changed marital status on 2025-11-16. Both versions exist in `dim_policyholder`:

| policyholder_sk | marital_status | effective_from | effective_to | is_current |
|---:|---|---|---|---|
| 11  | SINGLE  | 1900-01-01 | 2025-11-16 | 0 |
| 801 | MARRIED | 2025-11-16 | 9999-12-31 | 1 |

The same policy's premiums link to the version valid when each premium was due:

| premium due (`date_key`) | `policyholder_key` | version |
|---|---:|---|
| 20250823 | 11  | SINGLE |
| 20251122 | 801 | MARRIED (due after the change) |

So a report by marital status shows each premium under the status the policyholder had at that time, while
`vw_policyholder_current` gives today's view.

## Point-in-time fact join

```sql
LEFT JOIN dw.dim_policyholder AS ph
       ON ph.policyholder_id = p.policyholder_id
      AND t.due_dt >= ph.effective_from AND t.due_dt < ph.effective_to
```

## How it is verified (tests/)

* `test_scd2.py`: initial load, tracked vs untracked change, multi-change batch, late change, new late key, idempotency, as-of lookup.
* `test_warehouse.py`: number of versions equals 1 + tracked changes for **every** policyholder; no gaps or overlaps; a brute-force
  check that the version behind 400 sampled premium facts really was valid on the due date.
* `dq.usp_run_checks` repeats the interval and key checks inside the warehouse after each load.
