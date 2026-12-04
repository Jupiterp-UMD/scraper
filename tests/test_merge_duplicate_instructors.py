"""
Which duplicate pairs scripts/merge_duplicate_instructors.py merges.

The cases are real pairs from the December 2026 queue. A wrong "merge" fuses
two professors' grades and reviews into one page and cannot be undone, so most
of these check that something is NOT merged.

    python3 -m pytest tests/
"""

from __future__ import annotations

import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

from merge_duplicate_instructors import first_names_compatible, plan_merges  # noqa: E402

_next_id = iter(range(1, 10_000))


def _cand(name: str, grade_rows: int = 0, sections: int = 0, **extra) -> dict:
    return {"id": next(_next_id), "name": name, "grade_rows": grade_rows,
            "sections": sections, **extra}


def _plan(observed: str, *cands: dict, surname_count: int = 2, ratings=None):
    ratings = ratings or {}
    instructors = {
        c["id"]: {"id": c["id"], "name": c["name"],
                  "pt_average_rating": ratings.get(c["name"], (None, 0))[0],
                  "pt_review_count": ratings.get(c["name"], (None, 0))[1]}
        for c in cands
    }
    surnames = Counter({c["name"].split()[-1].lower(): surname_count for c in cands})
    return plan_merges([{"observed": observed, "candidates": list(cands)}], instructors, surnames)


def test_first_names_compatible_mirrors_sql_cases():
    assert first_names_compatible("dave", "david")
    assert first_names_compatible("jeff", "jeffrey")
    assert first_names_compatible("j", "jason")
    assert first_names_compatible("pc", "patrick")
    assert not first_names_compatible("sudip", "snehesh")
    assert not first_names_compatible("ruoshi", "rossina")


def test_merges_a_nested_pair_with_a_rare_surname():
    plans, skipped = _plan("Brenda P. Jones Harden", _cand("Brenda Harden"), _cand("Brenda Jones Harden"))
    assert len(plans) == 1 and not skipped


def test_keeps_the_record_with_planetterp_reviews():
    short, long_ = _cand("Lauren Trakhman"), _cand("Lauren Melissa Singer Trakhman")
    plans, _ = _plan("Lauren Trakhman", long_, short, ratings={"Lauren Trakhman": (5.0, 7)})
    assert plans[0].keep["name"] == "Lauren Trakhman"


def test_one_merge_per_pair_however_many_spellings_queue_it():
    a, b = _cand("Brenda Harden"), _cand("Brenda Jones Harden")
    queue = [{"observed": "Brenda Jones Harden", "candidates": [a, b]},
             {"observed": "Brenda P. Jones Harden", "candidates": [a, b]}]
    instructors = {c["id"]: {"pt_average_rating": None, "pt_review_count": 0} for c in (a, b)}
    plans, _ = plan_merges(queue, instructors, Counter({"harden": 2}))
    assert len(plans) == 1 and len(plans[0].observed) == 2


def test_holds_back_a_common_surname():
    plans, skipped = _plan("Paige Smith", _cand("Paige Smith"), _cand("Paige Elizabeth Smith"),
                           surname_count=57)
    assert not plans and "common surname" in skipped[0][1]


def test_holds_back_different_middle_names():
    plans, skipped = _plan("Javier Garcia", _cand("Javier Padilla Garcia"), _cand("Javier Catano Garcia"))
    assert not plans and skipped[0][1] == "middle names differ"


def test_holds_back_two_records_with_the_same_name():
    # PlanetTerp has two William Martins (martin_william, martin_william_1).
    plans, skipped = _plan("William Martin", _cand("William Martin"), _cand("William Martin"))
    assert not plans and skipped


def test_holds_back_different_planetterp_ratings():
    plans, skipped = _plan(
        "John Tobin", _cand("John Tobin"), _cand("John Constantine Tobin"),
        ratings={"John Tobin": (4.5, 8), "John Constantine Tobin": (5.0, 10)},
    )
    assert not plans and "PlanetTerp" in skipped[0][1]


def test_holds_back_three_records():
    plans, skipped = _plan("Yu Chen", _cand("Yu Chen"), _cand("Yu Jen Chen"), _cand("Yu Min Chen"))
    assert not plans and skipped[0][1] == "3 records"


def test_ignores_candidates_whose_first_name_does_not_fit():
    # Two Levins, but neither is plausibly "Dahlia": not a duplicate question.
    plans, skipped = _plan("Dahlia Devorah Levin", _cand("Daniel Levin"), _cand("Dave Levin"))
    assert not plans and not skipped
