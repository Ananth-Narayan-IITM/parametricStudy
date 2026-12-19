"""@file helpers.py
@brief Small helpers shared by the integration tests."""

from __future__ import annotations

from pathlib import Path

from parametricStudy.config import Study
from parametricStudy.store import Store


def states(root: Path) -> dict[str, str]:
    """@brief Case name to state over all tags."""
    s = Study(root)
    out: dict[str, str] = {}
    for t in s.tags:
        out.update(Store(s, t).states())
    return out


def status(root: Path, tag: str, case: str) -> dict[str, str]:
    """@brief Status fields of one case."""
    s = Study(root)
    return Store(s, s.tag(tag)).status(case)


def matrix_names(root: Path, tag: str) -> list[str]:
    """@brief Case names of a tag in natural order."""
    s = Study(root)
    return Store(s, s.tag(tag)).matrix_names()
