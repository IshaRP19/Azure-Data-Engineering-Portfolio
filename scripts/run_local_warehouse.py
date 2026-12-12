"""Run the reference warehouse on the sample drops and (optionally) publish summary CSVs.

    python scripts/run_local_warehouse.py --publish docs/sample_output
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))   # run from any folder

from warehouse.build import Warehouse, read_day
from warehouse.validate import run_checks


def kpis(w: Warehouse) -> dict[str, pd.DataFrame]:
    d = w.dims()
    prod, br, ph = d["dim_product"], d["dim_branch"], d["dim_policyholder"]
    date = d["dim_date"][["date_key", "year", "fiscal_year"]]
    pr = w.facts["fact_premiums"].merge(date, on="date_key").merge(prod[["product_sk", "product_category"]], left_on="product_key", right_on="product_sk")
    collection = (pr.groupby(["fiscal_year", "product_category"])
                  .agg(premiums_due=("due_amount", "sum"), premiums_paid=("paid_amount", "sum"), invoices=("premium_id", "count"),
                       unpaid=("premium_status", lambda s: (s == "UNPAID").sum())).reset_index())
    collection["collection_rate"] = (collection.premiums_paid / collection.premiums_due).round(4)

    rn = w.facts["fact_renewals"].merge(date, on="date_key").merge(prod[["product_sk", "product_category"]], left_on="product_key", right_on="product_sk")
    renewal = (rn.groupby(["fiscal_year", "renewal_year"]).agg(due=("renewal_id", "count"), renewed=("renewed", "sum")).reset_index())
    renewal["persistency_rate"] = (renewal.renewed / renewal.due).round(4)

    cl = w.facts["fact_claims"].merge(date, on="date_key").merge(prod[["product_sk", "product_category"]], left_on="product_key", right_on="product_sk")
    claims = (cl.groupby(["fiscal_year", "product_category", "claim_type"])
              .agg(claims=("claim_id", "count"), claimed=("claimed_amount", "sum"), approved=("approved_amount", "sum"),
                   approved_claims=("is_approved", "sum")).reset_index())
    claims["approval_rate"] = (claims.approved_claims / claims.claims).round(4)

    ag = w.facts["fact_premiums"].merge(w.dim_agent[["agent_sk", "agent_id", "agent_tier"]], left_on="agent_key", right_on="agent_sk")
    agents = (ag.groupby(["agent_id"]).agg(premium_collected=("paid_amount", "sum"), invoices=("premium_id", "count")).reset_index()
              .sort_values("premium_collected", ascending=False).head(20))

    # point-in-time proof: premiums of one policyholder that moved city show both versions
    versions = w.dim_policyholder.groupby("policyholder_id").size()
    moved = versions[versions > 1].index
    scd = (w.dim_policyholder[w.dim_policyholder.policyholder_id.isin(moved)]
           [["policyholder_id", "city", "marital_status", "risk_tier", "effective_from", "effective_to", "is_current"]]
           .sort_values(["policyholder_id", "effective_from"]).head(40))
    return {"kpi_premium_collection": collection, "kpi_renewal_persistency": renewal, "kpi_claims": claims,
            "kpi_top_agents": agents, "sample_scd2_history": scd}


def run(data_root="data/sample") -> Warehouse:
    w = Warehouse()
    for day in ("day1", "day2"):
        w.load_day(read_day(data_root, day))
    return w


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default="data/sample")
    ap.add_argument("--publish", default=None, help="write summary CSVs to this folder")
    a = ap.parse_args(argv)
    w = run(a.data)
    print("row counts:", {k: len(v) for k, v in {**w.dims(), **w.facts}.items()})
    print("load stats:", {k: v for k, v in w.stats.items() if k.startswith("fact")})
    bad = {k: v for k, v in run_checks(w).items() if v}
    print("validation violations:", bad or "none")
    if a.publish:
        out = Path(a.publish)
        out.mkdir(parents=True, exist_ok=True)
        for name, df in kpis(w).items():
            df.to_csv(out / f"{name}.csv", index=False)
        for name, df in w.rejects.items():
            df.to_csv(out / f"rejected_{name}.csv", index=False)
        print(f"published to {out}/")


if __name__ == "__main__":
    main()
