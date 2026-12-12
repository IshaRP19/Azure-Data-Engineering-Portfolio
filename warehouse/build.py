"""Load source drops into the dimensional model (pandas reference for the Synapse stored procedures)."""
from __future__ import annotations

from pathlib import Path

import numpy as np
import pandas as pd

from .scd2 import OPEN_END, FIRST_FROM, apply_scd2, as_of_lookup, empty_dim

PH = dict(sk="policyholder_sk", bk="policyholder_id", tracked=["marital_status", "city", "state", "risk_tier"],
          untracked=["full_name", "gender", "date_of_birth"])
AG = dict(sk="agent_sk", bk="agent_id", tracked=["branch_code", "channel_code", "agent_tier"], untracked=["agent_name"])
PRODUCT_TYPES = {"TERM01", "TERM02", "END01", "ULIP01", "HLTH01", "ANN01"}
TXN_TYPES = {"ISSUE", "ENDORSEMENT", "LAPSE", "REVIVAL", "SURRENDER"}
CLAIM_TYPES = {"DEATH", "HEALTH", "SURRENDER", "MATURITY"}
CLAIM_STATUS = {"APPROVED", "REJECTED", "PENDING"}
LATE_AFTER_DAYS = 30


def read_day(root: str | Path, day: str) -> dict[str, pd.DataFrame]:
    d = Path(root) / day
    return {p.stem: pd.read_csv(p, dtype=str, keep_default_na=False) for p in sorted(d.glob("*.csv"))}


def build_dim_date(start="2022-01-01", end="2026-12-31") -> pd.DataFrame:
    d = pd.DataFrame({"date": pd.date_range(start, end, freq="D")})
    d["date_key"] = d.date.dt.strftime("%Y%m%d").astype(int)
    d["year"], d["quarter"], d["month"] = d.date.dt.year, d.date.dt.quarter, d.date.dt.month
    d["month_name"], d["day"] = d.date.dt.month_name(), d.date.dt.day
    d["day_of_week"] = d.date.dt.dayofweek + 1
    d["is_weekend"] = d.day_of_week >= 6
    fy_start = np.where(d.month >= 4, d.year, d.year - 1)          # Indian financial year Apr-Mar
    d["fiscal_year"] = [f"FY{y}-{str(y + 1)[2:]}" for y in fy_start]
    d["fiscal_quarter"] = ((d.month - 4) % 12) // 3 + 1
    unknown = pd.DataFrame([{"date_key": -1, "date": pd.NaT, "year": 0, "quarter": 0, "month": 0, "month_name": "Unknown",
                             "day": 0, "day_of_week": 0, "is_weekend": False, "fiscal_year": "Unknown", "fiscal_quarter": 0}])
    return pd.concat([unknown, d], ignore_index=True)


def date_key(s: pd.Series) -> pd.Series:
    d = pd.to_datetime(s, errors="coerce")
    return d.dt.strftime("%Y%m%d").astype("Int64").where(d.notna(), -1).astype(int) if d.notna().any() else pd.Series(-1, index=s.index)


def upsert_type1(dim: pd.DataFrame | None, src: pd.DataFrame, sk: str, bk: str) -> pd.DataFrame:
    """SCD Type 1: overwrite attributes, keep the surrogate key stable."""
    src = src.drop_duplicates(bk, keep="last")
    if dim is None or dim.empty:
        out = src.copy()
        out.insert(0, sk, range(1, len(out) + 1))
        return out
    known = dim.set_index(bk)
    cols = [c for c in src.columns if c != bk]
    upd = src.set_index(bk)
    known.update(upd[cols].loc[upd.index.intersection(known.index)])
    new = src[~src[bk].isin(known.index)].copy()
    out = known.reset_index()
    if len(new):
        new.insert(0, sk, range(int(out[sk].max()) + 1, int(out[sk].max()) + 1 + len(new)))
        out = pd.concat([out, new], ignore_index=True)
    out[sk] = out[sk].astype(int)
    return out[[sk, bk, *cols]]


def with_unknown(dim: pd.DataFrame, sk: str, bk: str) -> pd.DataFrame:
    row = {c: "Unknown" for c in dim.columns if dim[c].dtype == object}
    row.update({sk: -1, bk: "UNKNOWN"})
    for c in dim.columns:
        if c not in row:
            row[c] = {"effective_from": FIRST_FROM, "effective_to": OPEN_END, "is_current": True}.get(c, pd.NA)
    return pd.concat([pd.DataFrame([row]), dim], ignore_index=True)


class Warehouse:
    def __init__(self):
        self.dim_policyholder = empty_dim(PH["sk"], PH["bk"], PH["tracked"], PH["untracked"])
        self.dim_agent = empty_dim(AG["sk"], AG["bk"], AG["tracked"], AG["untracked"])
        self.dim_product = self.dim_branch = self.dim_channel = None
        self.policies = pd.DataFrame()
        self.dim_date = build_dim_date()
        self.facts: dict[str, pd.DataFrame] = {}
        self.rejects: dict[str, pd.DataFrame] = {}
        self.stats: dict[str, dict] = {}

    # ---- dimensions -------------------------------------------------------------------------------------------
    def load_dimensions(self, src: dict[str, pd.DataFrame]):
        if "policyholders" in src:
            self.dim_policyholder, self.stats["dim_policyholder"] = apply_scd2(self.dim_policyholder, src["policyholders"], **PH)
        if "agents" in src:
            self.dim_agent, self.stats["dim_agent"] = apply_scd2(self.dim_agent, src["agents"], **AG)
        if "products" in src:
            self.dim_product = upsert_type1(self.dim_product, src["products"], "product_sk", "product_code")
        if "branches" in src:
            self.dim_branch = upsert_type1(self.dim_branch, src["branches"], "branch_sk", "branch_code")
        if "channels" in src:
            self.dim_channel = upsert_type1(self.dim_channel, src["channels"], "channel_sk", "channel_code")
        if "policies" in src:
            p = pd.concat([self.policies, src["policies"]], ignore_index=True) if len(self.policies) else src["policies"].copy()
            self.policies = p.drop_duplicates("policy_no", keep="last").reset_index(drop=True)

    # ---- facts ------------------------------------------------------------------------------------------------
    def _keys(self, f: pd.DataFrame, date_col: str) -> pd.DataFrame:
        """Policy -> policyholder / agent / product, then as-of SCD2 surrogate keys on the event date."""
        pol = self.policies[["policy_no", "policyholder_id", "agent_id", "product_code"]]
        f = f.merge(pol, on="policy_no", how="left")
        f = as_of_lookup(f, self.dim_policyholder, fact_bk="policyholder_id", dim_bk="policyholder_id", date_col=date_col,
                         sk="policyholder_sk", out="policyholder_key")
        f = as_of_lookup(f, self.dim_agent, fact_bk="agent_id", dim_bk="agent_id", date_col=date_col, sk="agent_sk",
                         out="agent_key")
        ag = self.dim_agent[["agent_sk", "branch_code", "channel_code"]].rename(columns={"agent_sk": "agent_key"})
        f = f.merge(ag, on="agent_key", how="left")
        f["branch_key"] = f.branch_code.map(self.dim_branch.set_index("branch_code").branch_sk).fillna(-1).astype(int)
        f["channel_key"] = f.channel_code.map(self.dim_channel.set_index("channel_code").channel_sk).fillna(-1).astype(int)
        f["product_key"] = f.product_code.map(self.dim_product.set_index("product_code").product_sk).fillna(-1).astype(int)
        return f.drop(columns=["policyholder_id", "agent_id", "branch_code", "channel_code", "product_code"])

    def _split(self, name: str, df: pd.DataFrame, rules: dict[str, pd.Series], id_col: str, existing: pd.DataFrame | None):
        """rules: reason -> boolean mask of failing rows. Returns (valid, rejected) and records rejects."""
        reasons = pd.DataFrame({k: v for k, v in rules.items()}, index=df.index)
        bad = reasons.any(axis=1)
        rej = df[bad].copy()
        rej["reject_reasons"] = [";".join(reasons.columns[list(m)]) for m in reasons[bad].to_numpy()] if len(rej) else pd.Series(dtype=str)
        ok = df[~bad]
        dup = ok.duplicated(id_col, keep="last")
        ok = ok[~dup]
        self.rejects[name] = pd.concat([self.rejects.get(name, pd.DataFrame()), rej], ignore_index=True)
        st = self.stats.setdefault(name, {"source_rows": 0, "rejected": 0, "duplicates_dropped": 0, "loaded": 0})
        st["source_rows"] += len(df)
        st["rejected"] += len(rej)
        st["duplicates_dropped"] += int(dup.sum())
        st["loaded"] += len(ok)
        return ok

    def _append(self, name: str, new: pd.DataFrame, id_col: str):
        old = self.facts.get(name)
        out = new if old is None else pd.concat([old, new], ignore_index=True)
        self.facts[name] = out.drop_duplicates(id_col, keep="last").reset_index(drop=True)   # idempotent re-load

    def _num(self, s):
        return pd.to_numeric(s, errors="coerce")

    def _base_rules(self, df, id_col, date_cols):
        r = {"MISSING_ID": df[id_col].str.strip() == "",
             "MISSING_POLICY": df.policy_no.str.strip() == "",
             "ORPHAN_POLICY": (df.policy_no.str.strip() != "") & ~df.policy_no.isin(self.policies.policy_no)}
        for c in date_cols:
            r[f"INVALID_{c.upper()}"] = pd.to_datetime(df[c], errors="coerce").isna()
        return r

    def load_premiums(self, df: pd.DataFrame):
        df = df.copy()
        due, paid = self._num(df.due_amount), self._num(df.paid_amount)
        r = self._base_rules(df, "premium_id", ["due_date"])
        r.update({"INVALID_DUE_AMOUNT": due.isna() | (due < 0), "INVALID_PAID_AMOUNT": paid.isna() | (paid < 0),
                  "INVALID_PAID_DATE": (df.paid_date != "") & pd.to_datetime(df.paid_date, errors="coerce").isna()})
        ok = self._split("fact_premiums", df, r, "premium_id", self.facts.get("fact_premiums")).copy()
        ok["due_amount"], ok["paid_amount"] = self._num(ok.due_amount), self._num(ok.paid_amount)
        ok["due_dt"], ok["paid_dt"] = pd.to_datetime(ok.due_date), pd.to_datetime(ok.paid_date.replace("", pd.NA), errors="coerce")
        ok = self._keys(ok, "due_date")
        ok["date_key"], ok["paid_date_key"] = date_key(ok.due_dt), date_key(ok.paid_dt)
        ok["days_late"] = (ok.paid_dt - ok.due_dt).dt.days
        ok["premium_status"] = np.where(ok.paid_dt.isna(), "UNPAID", np.where(ok.days_late > LATE_AFTER_DAYS, "LATE", "PAID"))
        cols = ["premium_id", "policy_no", "date_key", "paid_date_key", "policyholder_key", "agent_key", "product_key",
                "branch_key", "channel_key", "due_amount", "paid_amount", "days_late", "premium_status"]
        self._append("fact_premiums", ok[cols], "premium_id")

    def load_claims(self, df: pd.DataFrame):
        df = df.copy()
        cl, ap = self._num(df.claimed_amount), self._num(df.approved_amount)
        r = self._base_rules(df, "claim_id", ["claim_date"])
        r.update({"INVALID_CLAIMED_AMOUNT": cl.isna() | (cl < 0), "INVALID_APPROVED_AMOUNT": ap.isna() | (ap < 0),
                  "APPROVED_GT_CLAIMED": ap > cl, "UNKNOWN_CLAIM_TYPE": ~df.claim_type.isin(CLAIM_TYPES),
                  "UNKNOWN_CLAIM_STATUS": ~df.claim_status.isin(CLAIM_STATUS)})
        ok = self._split("fact_claims", df, r, "claim_id", None).copy()
        ok["claimed_amount"], ok["approved_amount"] = self._num(ok.claimed_amount), self._num(ok.approved_amount)
        ok = self._keys(ok, "claim_date")
        ok["date_key"] = date_key(pd.to_datetime(ok.claim_date))
        ok["is_approved"] = ok.claim_status == "APPROVED"
        cols = ["claim_id", "policy_no", "date_key", "policyholder_key", "agent_key", "product_key", "branch_key",
                "channel_key", "claim_type", "claim_status", "claimed_amount", "approved_amount", "is_approved"]
        self._append("fact_claims", ok[cols], "claim_id")

    def load_renewals(self, df: pd.DataFrame):
        df = df.copy()
        r = self._base_rules(df, "renewal_id", ["renewal_due_date"])
        r.update({"INVALID_RENEWED_FLAG": ~df.renewed_flag.isin(["Y", "N"]),
                  "RENEWED_WITHOUT_DATE": (df.renewed_flag == "Y") & (df.renewal_date == ""),
                  "INVALID_PREMIUM": self._num(df.renewal_premium).isna() | (self._num(df.renewal_premium) < 0)})
        ok = self._split("fact_renewals", df, r, "renewal_id", None).copy()
        ok["renewal_premium"] = self._num(ok.renewal_premium)
        due, rd = pd.to_datetime(ok.renewal_due_date), pd.to_datetime(ok.renewal_date.replace("", pd.NA), errors="coerce")
        ok = self._keys(ok, "renewal_due_date")
        ok["date_key"], ok["renewed_date_key"] = date_key(due), date_key(rd)
        ok["renewed"] = ok.renewed_flag == "Y"
        ok["days_to_renew"] = (rd - due).dt.days
        ok["renewal_year"] = ok.renewal_year.astype(int)
        cols = ["renewal_id", "policy_no", "date_key", "renewed_date_key", "policyholder_key", "agent_key", "product_key",
                "branch_key", "channel_key", "renewal_year", "renewed", "renewal_premium", "days_to_renew"]
        self._append("fact_renewals", ok[cols], "renewal_id")

    def load_transactions(self, df: pd.DataFrame):
        df = df.copy()
        r = self._base_rules(df, "txn_id", ["txn_date"])
        r.update({"UNKNOWN_TXN_TYPE": ~df.txn_type.isin(TXN_TYPES),
                  "INVALID_AMOUNT": self._num(df.amount).isna() | (self._num(df.amount) < 0)})
        ok = self._split("fact_policy_transactions", df, r, "txn_id", None).copy()
        ok["amount"] = self._num(ok.amount)
        ok = self._keys(ok, "txn_date")
        ok["date_key"] = date_key(pd.to_datetime(ok.txn_date))
        cols = ["txn_id", "policy_no", "date_key", "policyholder_key", "agent_key", "product_key", "branch_key",
                "channel_key", "txn_type", "amount"]
        self._append("fact_policy_transactions", ok[cols], "txn_id")

    def load_facts(self, src: dict[str, pd.DataFrame]):
        if "premiums" in src: self.load_premiums(src["premiums"])
        if "claims" in src: self.load_claims(src["claims"])
        if "renewals" in src: self.load_renewals(src["renewals"])
        if "policy_transactions" in src: self.load_transactions(src["policy_transactions"])

    def load_day(self, src):
        self.load_dimensions(src)
        self.load_facts(src)

    # ---- serving ----------------------------------------------------------------------------------------------
    def dims(self) -> dict[str, pd.DataFrame]:
        return {"dim_date": self.dim_date,
                "dim_policyholder": with_unknown(self.dim_policyholder, "policyholder_sk", "policyholder_id"),
                "dim_agent": with_unknown(self.dim_agent, "agent_sk", "agent_id"),
                "dim_product": with_unknown(self.dim_product, "product_sk", "product_code"),
                "dim_branch": with_unknown(self.dim_branch, "branch_sk", "branch_code"),
                "dim_channel": with_unknown(self.dim_channel, "channel_sk", "channel_code")}
