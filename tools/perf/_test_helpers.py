"""Shared test helpers for tools/perf/ unit tests."""
from __future__ import annotations

import importlib.util
import pathlib

PERF_DIR = pathlib.Path(__file__).resolve().parent


def load_perf_module(name: str, filename: str | None = None):
    """Load a Python script from tools/perf/ without mutating package state."""
    path = PERF_DIR / (filename or f"{name}.py")
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {name!r} from {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
