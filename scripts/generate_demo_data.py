"""Synthetic life-insurance source data for the demo warehouse. ALL DATA IS FAKE.

Writes two daily drops (day1 = history up to 2025-06-30, day2 = changes + new events up to 2025-12-31):
  dims:  policyholders, agents, products, branches, channels
  facts: policies, policy_transactions, premiums, claims, renewals

Day 2 contains attribute changes for existing policyholders/agents (to exercise SCD Type 2) with
`updated_at` dates inside the day-2 window, plus new records. A few rows carry deliberate data-quality problems.

    python scripts/generate_demo_data.py                       # small default -> data/sample
    python scripts/generate_demo_data.py --policies 400000 --out /tmp/big   # millions of premium rows
"""
from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
import pandas as pd

D1_END = pd.Timestamp("2025-06-30")
D2_END = pd.Timestamp("2025-12-31")
START = pd.Timestamp("2022-01-01")

FIRST = ["Aarav", "Vivaan", "Aditya", "Sai", "Arjun", "Ishaan", "Rohan", "Kabir", "Anaya", "Diya", "Isha", "Meera",
         "Priya", "Riya", "Saanvi", "Tanvi", "Neha", "Kavya", "Rahul", "Amit", "Sneha", "Pooja", "Nikhil", "Varun"]
LAST = ["Sharma", "Patil", "Deshmukh", "Kulkarni", "Joshi", "Iyer", "Reddy", "Nair", "Gupta", "Singh", "Mehta", "Shah",
        "Khan", "Verma", "Bose", "Das", "Pillai", "Jadhav", "More", "Pawar"]
CITIES = [("Pune", "Maharashtra", "West"), ("Mumbai", "Maharashtra", "West"), ("Nagpur", "Maharashtra", "West"),
          ("Ahmedabad", "Gujarat", "West"), ("Bengaluru", "Karnataka", "South"), ("Chennai", "Tamil Nadu", "South"),
          ("Hyderabad", "Telangana", "South"), ("Delhi", "Delhi", "North"), ("Jaipur", "Rajasthan", "North"),
          ("Lucknow", "Uttar Pradesh", "North"), ("Kolkata", "West Bengal", "East"), ("Bhubaneswar", "Odisha", "East")]
MARITAL = ["SINGLE", "MARRIED", "DIVORCED", "WIDOWED"]
TIERS = ["LOW", "MEDIUM", "HIGH"]
PRODUCTS = [("TERM01", "Secure Term", "TERM", 20, 0.0012), ("TERM02", "Term Plus", "TERM", 30, 0.0016),
            ("END01", "Endowment Classic", "ENDOWMENT", 15, 0.06), ("ULIP01", "Wealth ULIP", "ULIP", 10, 0.09),
            ("HLTH01", "Health Shield", "HEALTH", 1, 0.012), ("ANN01", "Retire Annuity", "ANNUITY", 25, 0.07)]
CHANNELS = [("AGY", "Agency"), ("BNC", "Bancassurance"), ("ONL", "Online"), ("BRK", "Broker")]
FREQ = {"ANNUAL": 12, "SEMI": 6, "QUARTERLY": 3}


def _names(rng, n):
    return [f"{rng.choice(FIRST)} {rng.choice(LAST)}" for _ in range(n)]


def make_dims(rng, n_ph, n_agents):
    branches = pd.DataFrame([(f"BR{i+1:02d}", f"{c[0]} Branch", c[0], c[2]) for i, c in enumerate(CITIES)],
                            columns=["branch_code", "branch_name", "city", "region"])
    channels = pd.DataFrame(CHANNELS, columns=["channel_code", "channel_name"])
    products = pd.DataFrame([p[:4] for p in PRODUCTS],
                            columns=["product_code", "product_name", "product_category", "term_years"])
    ci = rng.integers(0, len(CITIES), n_ph)
    ph = pd.DataFrame({
        "policyholder_id": [f"PH{i+1:06d}" for i in range(n_ph)],
        "full_name": _names(rng, n_ph),
        "gender": rng.choice(["M", "F"], n_ph),
        "date_of_birth": (pd.Timestamp("1955-01-01") + pd.to_timedelta(rng.integers(0, 17000, n_ph), "D")).strftime("%Y-%m-%d"),
        "marital_status": rng.choice(MARITAL, n_ph, p=[.25, .6, .1, .05]),
        "city": [CITIES[i][0] for i in ci], "state": [CITIES[i][1] for i in ci],
        "risk_tier": rng.choice(TIERS, n_ph, p=[.5, .35, .15]),
        "updated_at": "2022-01-01",
    })
    ag = pd.DataFrame({
        "agent_id": [f"AG{i+1:05d}" for i in range(n_agents)],
        "agent_name": _names(rng, n_agents),
        "branch_code": rng.choice(branches.branch_code, n_agents),
        "channel_code": rng.choice(channels.channel_code, n_agents, p=[.55, .25, .05, .15]),
        "agent_tier": rng.choice(["BRONZE", "SILVER", "GOLD"], n_agents, p=[.5, .35, .15]),
        "updated_at": "2022-01-01",
    })
    return ph, ag, branches, channels, products


def day2_changes(rng, ph, ag, branches, n_new_ph):
    """Updated copies of ~8% of policyholders / ~10% of agents (dated inside the day-2 window) + new policyholders."""
    def dates(n):
        return (pd.Timestamp("2025-07-01") + pd.to_timedelta(rng.integers(0, 184, n), "D")).strftime("%Y-%m-%d")

    chg = ph.sample(frac=0.08, random_state=int(rng.integers(1e9))).copy()
    which = rng.choice(["city", "marital", "risk"], len(chg))
    for i, (idx, w) in enumerate(zip(chg.index, which)):
        if w == "city":
            c = CITIES[int(rng.integers(0, len(CITIES)))]
            chg.loc[idx, ["city", "state"]] = [c[0], c[1]]
        elif w == "marital":
            chg.loc[idx, "marital_status"] = rng.choice([m for m in MARITAL if m != chg.loc[idx, "marital_status"]])
        else:
            chg.loc[idx, "risk_tier"] = rng.choice([t for t in TIERS if t != chg.loc[idx, "risk_tier"]])
    chg["updated_at"] = dates(len(chg))
    # sub-field edits that are NOT tracked by SCD2 (full_name casing) must not create versions
    chg.iloc[::5, chg.columns.get_loc("full_name")] = chg.iloc[::5]["full_name"].str.upper()

    start = len(ph)
    ci = rng.integers(0, len(CITIES), n_new_ph)
    new = pd.DataFrame({
        "policyholder_id": [f"PH{start+i+1:06d}" for i in range(n_new_ph)],
        "full_name": _names(rng, n_new_ph), "gender": rng.choice(["M", "F"], n_new_ph),
        "date_of_birth": (pd.Timestamp("1960-01-01") + pd.to_timedelta(rng.integers(0, 14000, n_new_ph), "D")).strftime("%Y-%m-%d"),
        "marital_status": rng.choice(MARITAL, n_new_ph), "city": [CITIES[i][0] for i in ci],
        "state": [CITIES[i][1] for i in ci], "risk_tier": rng.choice(TIERS, n_new_ph),
        "updated_at": dates(n_new_ph)})
    ph2 = pd.concat([chg, new], ignore_index=True)

    ach = ag.sample(frac=0.10, random_state=int(rng.integers(1e9))).copy()
    ach["branch_code"] = rng.choice(branches.branch_code, len(ach))
    ach["agent_tier"] = rng.choice(["BRONZE", "SILVER", "GOLD"], len(ach))
    ach["updated_at"] = dates(len(ach))
    return ph2, ach


def make_policies(rng, ph_ids, agent_ids, n, first_no=1, start_lo=START, start_hi=D1_END - pd.Timedelta(days=60)):
    prod = np.array([p[0] for p in PRODUCTS])
    rate = {p[0]: p[4] for p in PRODUCTS}
    pc = rng.choice(prod, n, p=[.2, .1, .2, .2, .2, .1])
    sa = rng.choice([500000, 1000000, 2000000, 5000000, 10000000], n)
    prem = np.round(np.array([rate[c] for c in pc]) * sa * rng.uniform(.8, 1.3, n), 2)
    span = (start_hi - start_lo).days
    return pd.DataFrame({
        "policy_no": [f"POL{first_no+i:08d}" for i in range(n)],
        "policyholder_id": rng.choice(ph_ids, n), "agent_id": rng.choice(agent_ids, n),
        "product_code": pc, "sum_assured": sa, "annual_premium": prem,
        "premium_frequency": rng.choice(list(FREQ), n, p=[.6, .15, .25]),
        "issue_date": (start_lo + pd.to_timedelta(rng.integers(0, span, n), "D")).strftime("%Y-%m-%d"),
        "updated_at": "2025-06-30"})


def make_premiums(rng, pol, lo, hi):
    """One row per policy per premium due date inside (lo, hi]."""
    parts = []
    issue = pd.to_datetime(pol.issue_date).to_numpy()
    for f, months in FREQ.items():
        sub = pol[pol.premium_frequency == f]
        if sub.empty:
            continue
        iss = pd.to_datetime(sub.issue_date)
        k_max = int(((hi - START).days / 30.4) / months) + 2
        for k in range(k_max):
            due = iss + pd.to_timedelta(int(round(k * months * 30.4375)), "D")
            m = (due > lo) & (due <= hi)
            if not m.any():
                continue
            s = sub[m.values]
            parts.append(pd.DataFrame({"policy_no": s.policy_no.values, "due_date": due[m].values,
                                       "due_amount": np.round(s.annual_premium.values * months / 12, 2)}))
    p = pd.concat(parts, ignore_index=True) if parts else pd.DataFrame(columns=["policy_no", "due_date", "due_amount"])
    n = len(p)
    late = rng.random(n)
    delay = np.where(late < .78, rng.integers(-3, 5, n), np.where(late < .94, rng.integers(10, 45, n), -999))
    paid_date = pd.to_datetime(p.due_date) + pd.to_timedelta(np.where(delay == -999, 0, delay), "D")
    unpaid = (delay == -999) | (paid_date > hi)
    p["paid_date"] = np.where(unpaid, "", paid_date.dt.strftime("%Y-%m-%d"))
    p["paid_amount"] = np.where(unpaid, 0.0, p.due_amount)
    p["due_date"] = pd.to_datetime(p.due_date).dt.strftime("%Y-%m-%d")
    p.insert(0, "premium_id", [f"PRM{i:09d}" for i in range(n)])
    return p


def make_renewals(rng, pol, lo, hi):
    iss = pd.to_datetime(pol.issue_date)
    rows = []
    for yr in range(1, 5):
        due = iss + pd.DateOffset(years=yr)
        m = (due > lo) & (due <= hi)
        if m.any():
            s = pol[m.values]
            renewed = rng.random(len(s)) < np.where(yr == 1, .84, .9)
            lag = rng.integers(-5, 25, len(s))
            rd = pd.to_datetime(due[m].values) + pd.to_timedelta(lag, "D")
            rows.append(pd.DataFrame({"policy_no": s.policy_no.values,
                                      "renewal_due_date": pd.to_datetime(due[m].values).strftime("%Y-%m-%d"),
                                      "renewal_year": yr,
                                      "renewed_flag": np.where(renewed & (rd <= hi), "Y", "N"),
                                      "renewal_date": np.where(renewed & (rd <= hi), rd.strftime("%Y-%m-%d"), ""),
                                      "renewal_premium": s.annual_premium.values}))
    r = pd.concat(rows, ignore_index=True) if rows else pd.DataFrame()
    r.insert(0, "renewal_id", [f"REN{i:09d}" for i in range(len(r))])
    return r


def make_claims(rng, pol, lo, hi, freq):
    n = int(len(pol) * freq)
    s = pol.sample(n=n, random_state=int(rng.integers(1e9)))
    days = (hi - lo).days
    cd = pd.to_datetime(s.issue_date).clip(lower=lo) + pd.to_timedelta(rng.integers(30, max(31, days), n), "D")
    cd = cd.clip(upper=hi)
    ctype = rng.choice(["DEATH", "HEALTH", "SURRENDER", "MATURITY"], n, p=[.15, .55, .25, .05])
    claimed = np.round(np.where(ctype == "HEALTH", rng.uniform(5000, 300000, n), s.sum_assured.values * rng.uniform(.05, 1, n)), 2)
    status = rng.choice(["APPROVED", "REJECTED", "PENDING"], n, p=[.8, .12, .08])
    approved = np.where(status == "APPROVED", np.round(claimed * rng.uniform(.7, 1, n), 2), 0.0)
    return pd.DataFrame({"claim_id": [f"CLM{lo:%y%m}{i:07d}" for i in range(n)], "policy_no": s.policy_no.values,
                         "claim_date": cd.dt.strftime("%Y-%m-%d"), "claim_type": ctype, "claimed_amount": claimed,
                         "approved_amount": approved, "claim_status": status})


def make_transactions(rng, pol, lo, hi, with_issue):
    rows = []
    if with_issue:
        rows.append(pd.DataFrame({"policy_no": pol.policy_no, "txn_date": pol.issue_date, "txn_type": "ISSUE",
                                  "amount": pol.annual_premium}))
    n = max(1, int(len(pol) * .06))
    s = pol.sample(n=n, random_state=int(rng.integers(1e9)))
    d = pd.to_datetime(s.issue_date).clip(lower=lo) + pd.to_timedelta(rng.integers(30, max(31, (hi - lo).days), n), "D")
    rows.append(pd.DataFrame({"policy_no": s.policy_no.values, "txn_date": d.clip(upper=hi).dt.strftime("%Y-%m-%d"),
                              "txn_type": rng.choice(["ENDORSEMENT", "LAPSE", "REVIVAL", "SURRENDER"], n, p=[.4, .3, .2, .1]),
                              "amount": np.round(rng.uniform(0, 20000, n), 2)}))
    t = pd.concat(rows, ignore_index=True)
    t.insert(0, "txn_id", [f"TXN{lo:%y%m}{i:09d}" for i in range(len(t))])
    return t


def poison(rng, d):
    """Deterministic data-quality problems in a few rows (only for small samples)."""
    pr, cl, pt = d["premiums"], d["claims"], d["policy_transactions"]
    pr.loc[pr.index[0], "policy_no"] = "POL99999999"            # orphan policy
    pr.loc[pr.index[1], "due_amount"] = -100.0                  # negative amount
    pr.loc[pr.index[2], "due_date"] = "2025-02-30"              # impossible date
    pr.loc[pr.index[3], "policy_no"] = ""                       # missing key
    pr.loc[len(pr)] = pr.iloc[10]                               # exact duplicate
    cl.loc[cl.index[0], "approved_amount"] = cl.loc[cl.index[0], "claimed_amount"] * 2   # approved > claimed
    cl.loc[cl.index[1], "claim_type"] = "UNKNOWN"
    pt.loc[pt.index[0], "txn_type"] = "BOGUS"
    return d


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="data/sample")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--policyholders", type=int, default=800)
    ap.add_argument("--agents", type=int, default=60)
    ap.add_argument("--policies", type=int, default=1200)
    ap.add_argument("--claim-rate", type=float, default=0.06)
    a = ap.parse_args(argv)
    rng = np.random.default_rng(a.seed)
    out = Path(a.out)

    ph, ag, br, ch, pr = make_dims(rng, a.policyholders, a.agents)
    pol1 = make_policies(rng, ph.policyholder_id.values, ag.agent_id.values, a.policies)
    d1 = {"policyholders": ph, "agents": ag, "branches": br, "channels": ch, "products": pr, "policies": pol1,
          "policy_transactions": make_transactions(rng, pol1, START, D1_END, True),
          "premiums": make_premiums(rng, pol1, START - pd.Timedelta(days=1), D1_END),
          "claims": make_claims(rng, pol1, START, D1_END, a.claim_rate),
          "renewals": make_renewals(rng, pol1, START, D1_END)}
    if a.policies < 5000:
        poison(rng, d1)

    ph2, ag2 = day2_changes(rng, ph, ag, br, max(5, a.policyholders // 20))
    all_ph = np.concatenate([ph.policyholder_id.values, ph2[ph2.policyholder_id.isin(set(ph2.policyholder_id) - set(ph.policyholder_id))].policyholder_id.values])
    n_new = max(5, a.policies // 10)
    pol2 = make_policies(rng, all_ph, ag.agent_id.values, n_new, first_no=a.policies + 1,
                         start_lo=pd.Timestamp("2025-07-01"), start_hi=D2_END - pd.Timedelta(days=30))
    pol_all = pd.concat([pol1, pol2], ignore_index=True)
    lo2 = D1_END
    d2 = {"policyholders": ph2, "agents": ag2, "policies": pol2,
          "policy_transactions": make_transactions(rng, pol_all, lo2, D2_END, False),
          "premiums": make_premiums(rng, pol_all, lo2, D2_END),
          "claims": make_claims(rng, pol_all, pd.Timestamp("2025-07-01"), D2_END, a.claim_rate),
          "renewals": make_renewals(rng, pol_all, lo2, D2_END)}
    # day-2 ids must not collide with day-1 ids
    d2["premiums"]["premium_id"] = d2["premiums"]["premium_id"].str.replace("PRM", "PRX", regex=False)
    d2["policy_transactions"]["txn_id"] = d2["policy_transactions"]["txn_id"].str.replace("TXN", "TXX", regex=False)
    d2["claims"]["claim_id"] = d2["claims"]["claim_id"].str.replace("CLM", "CLX", regex=False)
    d2["renewals"]["renewal_id"] = d2["renewals"]["renewal_id"].str.replace("REN", "REX", regex=False)

    for day, d in (("day1", d1), ("day2", d2)):
        (out / day).mkdir(parents=True, exist_ok=True)
        for name, df in d.items():
            df.to_csv(out / day / f"{name}.csv", index=False)
    print({day: {k: len(v) for k, v in d.items()} for day, d in (("day1", d1), ("day2", d2))})


if __name__ == "__main__":
    main()
