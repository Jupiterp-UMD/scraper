"""
Tests for co-taught sections in the registrar exports.

The registrar writes a co-taught section as "Van der Weele, Corine; Sukharev,
Sergei I.". Splitting that cell on its first comma filed 2,070 grade rows under
names like "Corine; Sukharev, Sergei I. Van der Weele", which matched one
co-teacher at best and created a record named after the whole string at worst.
Every co-teacher after the first was credited nowhere.

    python3 -m pytest tests/test_coinstructors.py
"""

from __future__ import annotations

import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "grades"))

from grades.db import replace_coinstructors  # noqa: E402
from grades.ingest_term import apply_testudo_attribution, resolve_instructor_ids  # noqa: E402
from grades.parse import natural_name, natural_names, parse_file  # noqa: E402
from names import natural_name as names_natural_name  # noqa: E402

GRADE_COLUMNS = "A+,A,A-,B+,B,B-,C+,C,C-,D+,D,D-,F,W,OTHER"
GRADE_VALUES = "1,1,1,1,1,1,1,1,1,1,1,1,1,1,1"
ROW_TOTAL = "15"


def test_natural_names_splits_every_person() -> None:
    assert natural_names("Van der Weele, Corine; Sukharev, Sergei I.") == [
        "Corine Van der Weele", "Sergei I. Sukharev"
    ]
    assert natural_names("Moeller, Susan D.; Lee, Carole Caldwell; Koppel") == [
        "Susan D. Moeller", "Carole Caldwell Lee", "Koppel"
    ]
    assert natural_names("Walsh, Shane Bolles") == ["Shane Bolles Walsh"]
    assert natural_names("Walsh, Shane;") == ["Shane Walsh"]
    assert natural_names("") == []
    assert natural_names(None) == []


def test_both_natural_name_copies_take_the_first_person() -> None:
    cell = "Diaz-Mercado, Yancy; Hahn, Jin-Oh"
    assert natural_name(cell) == "Yancy Diaz-Mercado"
    assert names_natural_name(cell) == "Yancy Diaz-Mercado"


def write(text: str) -> Path:
    handle = tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False, encoding="utf-8")
    handle.write(text)
    handle.close()
    return Path(handle.name)


def test_parser_records_coinstructors_and_carries_them() -> None:
    path = write(
        f"TERM,COURSE,SECTION,INSTRUCTOR,TOTAL,{GRADE_COLUMNS}\n"
        f"202508,BSCI170,0101,\"Van der Weele, Corine; Sukharev, Sergei I.\",{ROW_TOTAL},{GRADE_VALUES}\n"
        f"202508,BSCI170,0102,,{ROW_TOTAL},{GRADE_VALUES}\n"
        f"202508,BSCI170,0201,\"Walsh, Shane\",{ROW_TOTAL},{GRADE_VALUES}\n"
    )
    try:
        records, _ = parse_file(path, term=202508)
    finally:
        path.unlink()

    lecture, discussion, other = records
    assert lecture["instructor_name"] == "Corine Van der Weele"
    assert lecture["coinstructors"] == ["Sergei I. Sukharev"]
    assert lecture["instructor"] == "Van der Weele, Corine; Sukharev, Sergei I."
    # The discussion of a co-taught lecture belongs to both teachers.
    assert discussion["instructor_name"] == "Corine Van der Weele"
    assert discussion["coinstructors"] == ["Sergei I. Sukharev"]
    assert other["instructor_name"] == "Shane Walsh"
    assert other["coinstructors"] == []


def test_testudo_attribution_keeps_every_real_instructor() -> None:
    records = [{"course_code": "CMSC132", "sec_code": "0102", "instructor": None,
                "instructor_name": None, "instructor_source": None}]
    apply_testudo_attribution(records, {("CMSC132", "0102"): ["TBA", "Erin O'Brien", "Jose Garcia"]})
    assert records[0]["instructor_name"] == "Erin O'Brien"
    assert records[0]["coinstructors"] == ["Jose Garcia"]


class FakeClient:
    def __init__(self) -> None:
        self.calls = []

    def rpc(self, name, params):
        self.calls.append((name, params))
        rows = params["p_rows"]

        class Result:
            def execute(self_inner):
                class Data:
                    data = len(rows)
                return Data()
        return Result()


def test_upload_replaces_each_terms_coinstructors_once() -> None:
    client = FakeClient()
    written = replace_coinstructors(client, [
        {"term": 202508, "course_code": "BSCI170", "sec_code": "0101",
         "coinstructors": ["Sergei I. Sukharev", "Kenneth Frauwirth"]},
        {"term": 202508, "course_code": "CMSC132", "sec_code": "0101", "coinstructors": []},
    ])
    assert written == 2
    assert len(client.calls) == 1
    name, params = client.calls[0]
    assert name == "replace_grade_coinstructors"
    assert params["p_term"] == 202508
    assert [(r["position"], r["instructor_name"]) for r in params["p_rows"]] == [
        (2, "Sergei I. Sukharev"), (3, "Kenneth Frauwirth")
    ]


def test_a_term_with_no_coinstructors_is_still_replaced() -> None:
    """A re-ingest whose file no longer lists a co-teacher must clear the old row."""
    client = FakeClient()
    replace_coinstructors(client, [{"term": 202508, "course_code": "CMSC132",
                                    "sec_code": "0101", "coinstructors": []}])
    assert client.calls == [("replace_grade_coinstructors", {"p_term": 202508, "p_rows": []})]


def test_natural_names_drops_parts_that_are_only_a_comma() -> None:
    assert natural_names("Smith, John; ,") == ["John Smith"]
    assert natural_names(", ; Doe, Jane") == ["Jane Doe"]


class _FakeRpc:
    def __init__(self, calls: list, name: str, params: dict):
        self.calls, self.name, self.params = calls, name, params

    def execute(self):
        self.calls.append((self.name, self.params))
        return type("R", (), {"data": 7})()


class _FakeClient:
    def __init__(self):
        self.calls: list = []

    def rpc(self, name: str, params: dict):
        return _FakeRpc(self.calls, name, params)


def test_ingest_resolves_every_coinstructor_once_and_skips_denylisted() -> None:
    client = _FakeClient()
    records = [
        {"course_code": "ZZQ101", "sec_code": "0101", "instructor_name": "Corine Weele",
         "instructor_source": "reported", "coinstructors": ["Sergei Sukharev", "TBA"]},
        {"course_code": "ZZQ101", "sec_code": "0102", "instructor_name": "Ana Zed",
         "instructor_source": "reported", "coinstructors": ["Corine Weele"]},
    ]
    resolve_instructor_ids(client, records, 202401)
    observed = [p["observed"] for name, p in client.calls if name == "link_instructor"]
    assert observed == ["Corine Weele", "Sergei Sukharev", "Ana Zed"]
    assert records[1]["instructor_id"] == 7
