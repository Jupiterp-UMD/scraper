"""
Tests for the per-department checks that keep a misread Testudo page from
deleting a department's courses.

On 2026-12-09 Testudo returned pages with no courses for CMSC and COMM. The
scrape filed both as empty and the catalog swap deleted 162 courses, while
CI's total-row floor passed.

    python3 -m pytest tests/test_catalog_guard.py
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest
from bs4 import BeautifulSoup

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import courses  # noqa: E402
from catalog_guard import (  # noqa: E402
    DepartmentDropError,
    check_department_counts,
    count_by_dept,
    find_department_drops,
)


def _codes(dept, n):
    return [f"{dept}{100 + i}" for i in range(n)]


def test_department_scraped_as_empty_is_refused():
    previous = _codes("CMSC", 80) + _codes("COMM", 80) + _codes("ENGL", 111)
    scraped = [{"course_code": c} for c in _codes("ENGL", 111)]
    with pytest.raises(DepartmentDropError) as error:
        check_department_counts(scraped, previous)
    assert "CMSC: 80 -> 0" in error.value.detail
    assert "COMM: 80 -> 0" in error.value.detail
    assert "ENGL" not in error.value.detail


def test_ordinary_churn_passes():
    previous = _codes("CMSC", 80) + _codes("ENGL", 111)
    scraped = [{"course_code": c} for c in _codes("CMSC", 78) + _codes("ENGL", 115)]
    check_department_counts(scraped, previous)


def test_halving_is_refused_and_small_departments_are_ignored():
    previous = count_by_dept(_codes("BMGT", 40) + _codes("ARTH", 9))
    scraped = count_by_dept(_codes("BMGT", 19))
    assert find_department_drops(previous, scraped) == ["BMGT: 40 -> 19 courses"]


def test_new_department_and_first_run_pass():
    check_department_counts([{"course_code": c} for c in _codes("NEWD", 20)], [])


_COURSE_PAGE = """
<div id="CMSC131">
  <div class="course-id">CMSC131</div>
  <span class="course-title">Object-Oriented Programming I</span>
  <span class="course-min-credits">4</span>
</div>
"""


def test_empty_department_page_is_fetched_again(monkeypatch):
    pages = iter(["<html><body></body></html>", _COURSE_PAGE])
    calls = []

    def fake_send(uri):
        calls.append(uri)
        return BeautifulSoup(next(pages), features="html.parser")

    monkeypatch.setattr(courses, "send_request", fake_send)
    monkeypatch.setattr(courses.time, "sleep", lambda _: None)

    result = courses.get_courses_for_dept("CMSC", "202701")
    assert [c["course_code"] for c in result] == ["CMSC131"]
    assert len(calls) == 2


def test_empty_department_page_gives_up_after_retries(monkeypatch):
    calls = []

    def fake_send(uri):
        calls.append(uri)
        return BeautifulSoup("<html></html>", features="html.parser")

    monkeypatch.setattr(courses, "send_request", fake_send)
    monkeypatch.setattr(courses.time, "sleep", lambda _: None)

    assert courses.get_courses_for_dept("EMPT", "202701") == []
    assert len(calls) == 1 + courses.EMPTY_PAGE_RETRIES
