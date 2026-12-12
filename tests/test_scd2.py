import pandas as pd
import pytest

from warehouse.scd2 import FIRST_FROM, OPEN_END, apply_scd2, as_of_lookup, empty_dim

KW = dict(sk="sk", bk="id", tracked=["city"], untracked=["name"])


def load(dim, rows):
    return apply_scd2(dim, pd.DataFrame(rows, columns=["id", "name", "city", "updated_at"]), **KW)


@pytest.fixture
def base():
    d, _ = load(empty_dim("sk", "id", ["city"], ["name"]), [("a", "Ann", "Pune", "2022-01-01"), ("b", "Bob", "Delhi", "2022-01-01")])
    return d


def test_initial_load_one_open_current_version_per_key(base):
    assert len(base) == 2 and base.is_current.all()
    assert (base.effective_from == FIRST_FROM).all() and (base.effective_to == OPEN_END).all()


def test_tracked_change_closes_old_and_opens_new_version(base):
    d, st = load(base, [("a", "Ann", "Mumbai", "2025-07-10")])
    a = d[d.id == "a"].sort_values("effective_from")
    assert st["new_versions"] == 1 and len(a) == 2
    assert a.iloc[0].effective_to == pd.Timestamp("2025-07-10") and not a.iloc[0].is_current
    assert a.iloc[1].effective_from == pd.Timestamp("2025-07-10") and a.iloc[1].is_current and a.iloc[1].city == "Mumbai"


def test_untracked_change_overwrites_without_new_version(base):
    d, st = load(base, [("a", "ANN P", "Pune", "2025-07-10")])
    assert st["new_versions"] == 0 and st["type1_updates"] == 1
    assert len(d[d.id == "a"]) == 1 and d[d.id == "a"].name.iloc[0] == "ANN P"


def test_reloading_same_batch_is_idempotent(base):
    batch = [("a", "Ann", "Mumbai", "2025-07-10"), ("c", "Cy", "Jaipur", "2025-07-11")]
    once, _ = load(base, batch)
    twice, st = load(once, batch)
    assert st["new_versions"] == 0 and len(twice) == len(once)


def test_several_changes_for_one_key_in_one_batch_chain_correctly(base):
    d, _ = load(base, [("a", "Ann", "Mumbai", "2025-07-10"), ("a", "Ann", "Nagpur", "2025-09-01"), ("a", "Ann", "Nagpur", "2025-10-01")])
    a = d[d.id == "a"].sort_values("effective_from")
    assert list(a.city) == ["Pune", "Mumbai", "Nagpur"]            # repeated Nagpur is not a change
    assert list(a.effective_to[:2]) == list(a.effective_from[1:])   # contiguous
    assert a.is_current.tolist() == [False, False, True]


def test_change_older_than_current_version_is_ignored(base):
    once, _ = load(base, [("a", "Ann", "Mumbai", "2025-07-10")])
    d, st = load(once, [("a", "Ann", "Goa", "2025-06-01")])
    assert st["ignored_late"] == 1 and (d[d.id == "a"].city == "Goa").sum() == 0


def test_new_key_arriving_late_gets_open_history(base):
    d, _ = load(base, [("z", "Zed", "Pune", "2025-11-30")])
    assert d[d.id == "z"].effective_from.iloc[0] == FIRST_FROM


def test_as_of_lookup_picks_version_valid_on_event_date(base):
    d, _ = load(base, [("a", "Ann", "Mumbai", "2025-07-10")])
    sk_old = int(d[(d.id == "a") & ~d.is_current].sk.iloc[0]); sk_new = int(d[(d.id == "a") & d.is_current].sk.iloc[0])
    f = pd.DataFrame({"id": ["a", "a", "a", "b", "nope"], "dt": ["2025-07-09", "2025-07-10", "2026-01-01", "2024-01-01", "2024-01-01"]})
    out = as_of_lookup(f, d, fact_bk="id", dim_bk="id", date_col="dt", sk="sk", out="k")
    assert out.k.tolist() == [sk_old, sk_new, sk_new, int(d[d.id == "b"].sk.iloc[0]), -1]
