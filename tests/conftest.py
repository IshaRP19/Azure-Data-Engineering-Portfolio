import pytest

from scripts.run_local_warehouse import run


@pytest.fixture(scope="session")
def wh():
    return run("data/sample")
