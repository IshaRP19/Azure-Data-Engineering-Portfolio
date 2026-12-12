"""Post-load validation checks (pandas twin of sql/08_dq_checks.sql). Each check returns a list of violations."""
from __future__ import annotations

import pandas as pd

from .build import Warehouse
from .scd2 import OPEN_END

FACT_KEYS = {"policyholder_key": "dim_policyholder.policyholder_sk", "agent_key": "dim_agent.agent_sk",
             "product_key": "dim_product.product_sk", "branch_key": "dim_branch.branch_sk",
             "channel_key": "dim_channel.channel_sk", "date_key": "dim_date.date_key"}
FACT_IDS = {"fact_premiums": "premium_id", "fact_claims": "claim_id", "fact_renewals": "renewal_id",
            "fact_policy_transactions": "txn_id"}


def scd2_violations(dim: pd.DataFrame, bk: str) -> dict[str, int]:
    d = dim.sort_values([bk, "effective_from"])
    cur = d[d.is_current].groupby(bk).size()
    nxt = d.groupby(bk)["effective_from"].shift(-1)
    gaps = d[nxt.notna() & (d.effective_to != nxt)]
    return {"keys_without_current": int(d[bk].nunique() - len(cur)),
            "keys_with_multiple_current": int((cur > 1).sum()),
            "overlap_or_gap": len(gaps),
            "from_not_before_to": int((d.effective_from >= d.effective_to).sum()),
            "current_not_open_ended": int((d.is_current & (d.effective_to != OPEN_END)).sum()),
            "open_ended_not_current": int((~d.is_current & (d.effective_to == OPEN_END)).sum())}


def run_checks(w: Warehouse) -> dict[str, int]:
    """Return {check_name: number_of_violations}; all zeros = healthy."""
    out: dict[str, int] = {}
    for name, dim, bk in (("dim_policyholder", w.dim_policyholder, "policyholder_id"), ("dim_agent", w.dim_agent, "agent_id")):
        for k, v in scd2_violations(dim, bk).items():
            out[f"{name}.{k}"] = v
    dims = w.dims()
    for name, df in dims.items():
        sk = {"dim_date": "date_key"}.get(name, name.replace("dim_", "") + "_sk")
        out[f"{name}.duplicate_surrogate_key"] = int(df[sk].duplicated().sum())
    for fname, f in w.facts.items():
        out[f"{fname}.duplicate_id"] = int(f[FACT_IDS[fname]].duplicated().sum())
        for col, target in FACT_KEYS.items():
            if col not in f.columns:
                continue
            tbl, key = target.split(".")
            out[f"{fname}.{col}.orphan"] = int((~f[col].isin(dims[tbl][key])).sum())
        for col in ("policyholder_key", "agent_key", "product_key"):
            out[f"{fname}.{col}.unknown_member"] = int((f[col] == -1).sum())
        st = w.stats[fname]
        out[f"{fname}.reconciliation_gap"] = st["source_rows"] - st["loaded"] - st["rejected"] - st["duplicates_dropped"]
    return out
