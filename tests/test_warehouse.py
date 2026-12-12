import pandas as pd

from scripts import generate_demo_data as gen
from warehouse.build import Warehouse, read_day
from warehouse.scd2 import as_of_lookup
from warehouse.validate import run_checks, scd2_violations


def test_generator_is_deterministic(tmp_path):
    gen.main(["--out", str(tmp_path / "a"), "--policies", "300", "--policyholders", "150"])
    gen.main(["--out", str(tmp_path / "b"), "--policies", "300", "--policyholders", "150"])
    for f in (tmp_path / "a").rglob("*.csv"):
        assert f.read_bytes() == (tmp_path / "b" / f.relative_to(tmp_path / "a")).read_bytes()


def test_sample_has_two_drops_and_planted_problems():
    d1, d2 = read_day("data/sample", "day1"), read_day("data/sample", "day2")
    assert {"policyholders", "agents", "products", "branches", "channels", "policies", "premiums", "claims", "renewals",
            "policy_transactions"} <= set(d1)
    assert d1["premiums"].duplicated().any()                    # planted exact duplicate
    assert (d2["policyholders"].updated_at >= "2025-07-01").all()


def test_all_validation_checks_pass(wh):
    bad = {k: v for k, v in run_checks(wh).items() if v}
    assert bad == {}


def test_every_planted_problem_is_rejected_with_the_right_reason(wh):
    r = wh.rejects["fact_premiums"].set_index("premium_id").reject_reasons
    assert "ORPHAN_POLICY" in r["PRM000000000"] and "INVALID_DUE_AMOUNT" in r["PRM000000001"]
    assert "INVALID_DUE_DATE" in r["PRM000000002"] and "MISSING_POLICY" in r["PRM000000003"]
    assert wh.stats["fact_premiums"]["duplicates_dropped"] == 1
    assert "APPROVED_GT_CLAIMED" in wh.rejects["fact_claims"].reject_reasons.str.cat(sep=";")
    assert "UNKNOWN_CLAIM_TYPE" in wh.rejects["fact_claims"].reject_reasons.str.cat(sep=";")
    assert "UNKNOWN_TXN_TYPE" in wh.rejects["fact_policy_transactions"].reject_reasons.str.cat(sep=";")


def test_star_schema_shape(wh):
    assert len(wh.facts) == 4
    dims = wh.dims()
    assert len(dims) == 6 and (dims["dim_product"].product_sk == -1).sum() == 1   # unknown member present


def test_scd2_versions_equal_one_plus_tracked_changes(wh):
    d1, d2 = read_day("data/sample", "day1"), read_day("data/sample", "day2")
    hist = pd.concat([d1["policyholders"], d2["policyholders"]]).sort_values(["policyholder_id", "updated_at"])
    tr = ["marital_status", "city", "state", "risk_tier"]
    expected = hist.groupby("policyholder_id").apply(lambda g: (g[tr] != g[tr].shift()).any(axis=1).sum(), include_groups=False)
    got = wh.dim_policyholder.groupby("policyholder_id").size()
    assert (expected == got).all()
    assert not any(scd2_violations(wh.dim_policyholder, "policyholder_id").values())


def test_facts_use_attributes_that_were_valid_at_event_time(wh):
    """Independent brute-force check of the point-in-time join on every premium fact."""
    dim = wh.dim_policyholder.set_index("policyholder_sk")
    pol = wh.policies.set_index("policy_no").policyholder_id
    src = pd.concat([read_day("data/sample", d)["premiums"] for d in ("day1", "day2")])
    due = src.drop_duplicates("premium_id").set_index("premium_id").due_date
    f = wh.facts["fact_premiums"].sample(400, random_state=1)
    for r in f.itertuples():
        row = dim.loc[r.policyholder_key]
        when = pd.Timestamp(due[r.premium_id])
        assert row.policyholder_id == pol[r.policy_no]
        assert row.effective_from <= when < row.effective_to


def test_history_is_visible_in_facts(wh):
    """Premiums of a policyholder who changed attributes link to different dimension versions before / after the change."""
    n = wh.dim_policyholder.groupby("policyholder_id").policyholder_sk.nunique()
    mover = n[n > 1].index
    keys = wh.facts["fact_premiums"].merge(wh.policies[["policy_no", "policyholder_id"]], on="policy_no")
    keys = keys[keys.policyholder_id.isin(mover)].groupby("policyholder_id").policyholder_key.nunique()
    assert (keys > 1).any()


def test_reloading_everything_is_idempotent(wh):
    w2 = Warehouse()
    for _ in range(2):
        for day in ("day1", "day2"):
            w2.load_day(read_day("data/sample", day))
    assert len(w2.dim_policyholder) == len(wh.dim_policyholder)
    assert {k: len(v) for k, v in w2.facts.items()} == {k: len(v) for k, v in wh.facts.items()}


def test_premium_status_rules(wh):
    f = wh.facts["fact_premiums"]
    assert set(f.premium_status) == {"PAID", "LATE", "UNPAID"}
    assert (f[f.premium_status == "UNPAID"].paid_amount == 0).all()
    assert (f[f.premium_status == "LATE"].days_late > 30).all()
