"""pytest plugin: skip engine tests that need MLX on machines without it."""

import importlib.util
import re

import pytest

MISSING = ("mlx", "mlx_lm", "torch", "transformers")
PATTERN = re.compile(r"No module named '(%s)[.'\"]" % "|".join(MISSING))
ACTIVE = importlib.util.find_spec("mlx") is None


def needs_mlx(error):
    return isinstance(error, ModuleNotFoundError) and (error.name or "").split(".")[0] in MISSING


@pytest.hookimpl(wrapper=True)
def pytest_make_collect_report(collector):
    report = yield
    if ACTIVE and report.failed and PATTERN.search(str(report.longrepr)):
        report.outcome = "skipped"
        report.longrepr = (str(collector.path), 0, "Skipped: needs MLX")
    return report


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item, call):
    report = yield
    if ACTIVE and report.failed and call.excinfo and needs_mlx(call.excinfo.value):
        report.outcome = "skipped"
        report.longrepr = (str(item.path), item.location[1] or 0, "Skipped: needs MLX")
    return report
