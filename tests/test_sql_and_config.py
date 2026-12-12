"""Static checks for the T-SQL and ADF files (they cannot be executed without an Azure Synapse pool)."""
import glob
import json
import re

import pytest
import sqlglot

SQL = sorted(glob.glob("sql/*.sql"))


SKIP = re.compile(r"(CREATE\s+(MATERIALIZED\s+VIEW|STATISTICS)|UPDATE\s+STATISTICS|COPY\s+INTO|EXEC\b|DBCC|ALTER\s+(INDEX|DATABASE)|"
                  r"CREATE\s+TABLE\s+\S+\s+WITH\s*\(\s*DISTRIBUTION[^)]*\)?[\s\S]*PARTITION)", re.I)


def go_batches(text):
    text = re.sub(r"--[^\n]*", "", text)
    return [b.strip().rstrip(";").strip() for b in re.split(r"^\s*GO\s*$", text, flags=re.M | re.I) if b.strip()]


def split_statements(text):
    return [s.strip() for s in re.split(r";\s*(?:\n|$)", text) if s.strip()]


def proc_statements(batch):
    """Statements inside CREATE PROCEDURE ... AS BEGIN ... END (the outer BEGIN/END is removed)."""
    m = re.match(r"CREATE\s+PROCEDURE\s+[\w.]+(?:\s+@\w+\s+\w+(?:\(\d+\))?,?)*\s+AS\s+BEGIN\s(.*)\bEND$", batch, re.S | re.I)
    assert m, "unexpected procedure layout: " + batch[:80]
    return split_statements(m.group(1))


def strip_dw_options(stmt):
    """Remove Synapse-only table options that sqlglot does not know: WITH (DISTRIBUTION = ..., HEAP|CLUSTERED ...) [AS]."""
    return re.sub(r"\bWITH\s*\(\s*DISTRIBUTION\s*=.*?(?:HEAP|COLUMNSTORE\s+INDEX|INDEX\s*\([^)]*\))\s*\)", "", stmt,
                  flags=re.S | re.I)


def all_statements(text):
    out = []
    for b in go_batches(text):
        out += proc_statements(b) if re.match(r"CREATE\s+PROCEDURE", b, re.I) else split_statements(b)
    return out


def test_sql_files_exist_in_load_order():
    assert [p.split("/")[-1][:2] for p in SQL] == [f"{i:02d}" for i in range(11)]


@pytest.mark.parametrize("path", SQL)
def test_sql_parses_as_tsql(path):
    text = open(path).read()
    assert "password" not in re.sub(r"<[^>]*password[^>]*>", "", text, flags=re.I).lower()   # no credentials in files
    n = 0
    for stmt in all_statements(text):
        if SKIP.match(stmt):
            continue
        if "THROW" in stmt.upper() or stmt.upper().startswith(("BEGIN TRANSACTION", "COMMIT TRANSACTION")):
            continue
        sqlglot.parse_one(strip_dw_options(stmt), read="tsql")
        n += 1
    assert n > 0


@pytest.mark.parametrize("path", sorted(glob.glob("adf/**/*.json", recursive=True)))
def test_adf_json_is_valid_and_has_no_secrets(path):
    text = open(path).read()
    doc = json.loads(text)
    assert doc.get("name")
    assert not re.search(r"(AccountKey|SharedAccessSignature|Password\s*=)", text, re.I)


def test_pipeline_references_existing_stored_procedures():
    pipe = open("adf/pipeline/pl_load_insurance_dw.json").read()
    sql = "".join(open(p).read() for p in SQL)
    for proc in set(re.findall(r"etl\.usp_\w+", pipe)):
        assert f"CREATE PROCEDURE {proc}" in sql
