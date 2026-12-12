"""Slowly Changing Dimension Type 2 (pandas reference for sql/05_sp_load_dim_scd2.sql).

Validity intervals are half-open: a version is valid for  effective_from <= date < effective_to.
First version of a business key starts at FIRST_FROM so that late-arriving facts still find a row.
Changes in *tracked* columns create a new version; changes in untracked columns overwrite the current version (Type 1).
"""
from __future__ import annotations

import hashlib

import pandas as pd

FIRST_FROM = pd.Timestamp("1900-01-01").as_unit("us")
OPEN_END = pd.Timestamp("9999-12-31").as_unit("us")


def row_hash(df: pd.DataFrame, cols: list[str]) -> pd.Series:
    def h(vals):
        return hashlib.sha256("|".join("" if pd.isna(v) else str(v).strip() for v in vals).encode()).hexdigest()
    return pd.Series([h(r) for r in df[cols].itertuples(index=False, name=None)], index=df.index)


def empty_dim(sk: str, bk: str, tracked: list[str], untracked: list[str]) -> pd.DataFrame:
    cols = [sk, bk, *untracked, *tracked, "row_hash", "effective_from", "effective_to", "is_current"]
    return pd.DataFrame({c: pd.Series(dtype="object") for c in cols}).astype(
        {"effective_from": "datetime64[us]", "effective_to": "datetime64[us]", "is_current": "bool"})


def apply_scd2(dim: pd.DataFrame, incoming: pd.DataFrame, *, sk: str, bk: str, tracked: list[str],
               untracked: list[str]) -> tuple[pd.DataFrame, dict]:
    """Return (new_dim, stats). `incoming` needs bk, tracked, untracked and `updated_at`."""
    dim = dim.copy()
    stats = {"inserted_new": 0, "new_versions": 0, "type1_updates": 0, "ignored_late": 0}
    inc = incoming.copy()
    inc[bk] = inc[bk].astype(str).str.strip()
    inc = inc[inc[bk] != ""]
    inc["_eff"] = pd.to_datetime(inc["updated_at"]).astype("datetime64[us]")
    inc["row_hash"] = row_hash(inc, tracked)
    inc = inc.sort_values([bk, "_eff"], kind="stable").drop_duplicates([bk, "_eff"], keep="last")

    cur = dim[dim.is_current].set_index(bk)
    prev = inc.groupby(bk)["row_hash"].shift()
    inc["_prev"] = prev.fillna(inc[bk].map(cur["row_hash"]) if len(cur) else pd.Series(None, index=inc.index, dtype="object"))
    changed = inc[inc["row_hash"] != inc["_prev"]].copy()

    # Type-1 overwrite of untracked columns on current rows when the tracked hash did not change
    last = inc.groupby(bk).tail(1).set_index(bk)
    same = last[last.index.isin(cur.index) & (last["row_hash"] == last.index.map(cur["row_hash"]))]
    for col in untracked:
        for key, val in same[col].items():
            m = (dim[bk] == key) & dim.is_current
            if (dim.loc[m, col] != val).any():
                dim.loc[m, col] = val
                stats["type1_updates"] += 1

    # drop changes dated before the current version started (late / out-of-order) -- cannot be placed
    cur_from = changed[bk].map(cur["effective_from"]) if len(cur) else pd.Series(pd.NaT, index=changed.index)
    late = cur_from.notna() & (changed["_eff"] <= cur_from)
    stats["ignored_late"] = int(late.sum())
    changed = changed[~late]
    if changed.empty:
        return dim, stats

    is_new_key = ~changed[bk].isin(cur.index) & ~changed[bk].isin(dim[bk])
    first_of_key = changed.groupby(bk).cumcount() == 0
    changed["effective_from"] = changed["_eff"]
    changed.loc[is_new_key & first_of_key, "effective_from"] = FIRST_FROM
    changed = changed.sort_values([bk, "effective_from"], kind="stable")
    changed["effective_to"] = changed.groupby(bk)["effective_from"].shift(-1).fillna(OPEN_END)
    changed["is_current"] = changed["effective_to"] == OPEN_END

    # close existing current rows that are superseded
    first_from = changed.groupby(bk)["effective_from"].min()
    sup = dim.is_current & dim[bk].isin(first_from.index)
    dim.loc[sup, "effective_to"] = dim.loc[sup, bk].map(first_from).values
    dim.loc[sup, "is_current"] = False

    start = int(pd.to_numeric(dim[sk], errors="coerce").max()) + 1 if len(dim) and dim[sk].notna().any() else 1
    changed[sk] = range(start, start + len(changed))
    stats["inserted_new"] = int(changed[bk].nunique() - len(set(changed[bk]) & set(cur.index)))
    stats["new_versions"] = int(len(changed))
    out_cols = [sk, bk, *untracked, *tracked, "row_hash", "effective_from", "effective_to", "is_current"]
    new_rows = changed[out_cols]
    dim = pd.concat([dim, new_rows], ignore_index=True) if len(dim) else new_rows.reset_index(drop=True)
    dim[sk] = dim[sk].astype(int)
    return dim.sort_values([bk, "effective_from"]).reset_index(drop=True), stats


def as_of_lookup(facts: pd.DataFrame, dim: pd.DataFrame, *, fact_bk: str, dim_bk: str, date_col: str, sk: str,
                 out: str) -> pd.DataFrame:
    """Attach the dimension surrogate key valid on `date_col` (point-in-time join). Missing -> -1 (unknown member)."""
    f = facts.copy()
    f["_d"] = pd.to_datetime(f[date_col], errors="coerce").astype("datetime64[us]")
    f["_row"] = range(len(f))
    d = dim[[dim_bk, sk, "effective_from"]].rename(columns={dim_bk: fact_bk, sk: "_sk"}).copy()
    d["effective_from"] = d["effective_from"].astype("datetime64[us]")
    d = d.sort_values("effective_from")
    valid = f["_d"].notna() & f[fact_bk].notna()
    m = pd.merge_asof(f[valid].sort_values("_d"), d, left_on="_d", right_on="effective_from", by=fact_bk,
                      direction="backward")
    f = f.merge(m[["_row", "_sk"]], on="_row", how="left").sort_values("_row")
    f[out] = f["_sk"].fillna(-1).astype(int)
    return f.drop(columns=["_d", "_row", "_sk"]).reset_index(drop=True)
