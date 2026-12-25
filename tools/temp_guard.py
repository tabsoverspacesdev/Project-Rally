"""TASK-260: a test run refuses unless its temp folder is inside the repo's own test temp folder.

Every test file in this folder imports this module. It finds the repo's own tools/run_tests.py (in this
folder or its parent, which must be named tools/ and sit in a git work tree) and calls its
require_test_temp(): unless TMPDIR, TEMP and TMP all point inside run_tests.TEST_TMP (one constant, chosen
there), the process stops with exit code 2 before any test runs and names `python tools/run_tests.py <dir>`.
The same file sits in each test folder (byte for byte; tools/test_run_tests.py checks); the check itself
lives only in run_tests.py. With no runner to find (a copy that ships without run_tests.py, a snapshot
outside a git work tree) it does nothing.
"""
from __future__ import annotations

import importlib.util
from pathlib import Path


def runner() -> Path | None:
    """The repo's tools/run_tests.py for this folder, or None when there is none."""
    here = Path(__file__).resolve().parent
    for tools in (here, here.parent):
        if tools.name == "tools" and (tools / "run_tests.py").is_file() and (tools.parent / ".git").exists():
            return tools / "run_tests.py"
    return None


def guard() -> None:
    """Load the runner by its path and let it check this process's temp folder."""
    path = runner()
    if path is None:
        return
    spec = importlib.util.spec_from_file_location("run_tests_guard", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.require_test_temp()


guard()
