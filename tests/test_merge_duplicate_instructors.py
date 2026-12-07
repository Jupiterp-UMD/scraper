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

from merge_duplicate_instructors import (  # noqa: E402
    first_names_compatible,
    plan_all_merges,
    plan_merges,
)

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


# --all: every record, with departments standing in for a queue entry. Real
# pairs from the December 2026 sweep.

def _rec(name: str, courses=(), grade_rows: int = 0, sections: int = 0,
         rating=None, reviews: int = 0, site_reviews: int = 0) -> dict:
    # A bare department ("PLCY") stands for some course in it nobody else taught.
    courses = {c if len(c) > 4 else f"{c}{next(_next_id)}" for c in courses}
    return {"id": next(_next_id), "name": name, "courses": courses,
            "depts": {c[:4] for c in courses}, "grade_rows": grade_rows, "sections": sections,
            "pt_average_rating": rating, "pt_review_count": reviews, "site_reviews": site_reviews}


def _plan_all(*recs: dict, surname_count: int = 2, **kwargs):
    surnames = Counter({r["name"].split()[-1].lower(): surname_count for r in recs})
    return plan_all_merges({r["id"]: r for r in recs}, surnames, **kwargs)


def test_all_merges_a_same_course_pair_with_a_moderately_common_surname():
    plans, skipped = _plan_all(_rec("Mark Graham", {"PLCY610"}, 3),
                               _rec("Mark Stephen Graham", {"PLCY610"}, 9), surname_count=14)
    assert len(plans) == 1 and not skipped
    assert plans[0].keep["name"] == "Mark Stephen Graham"


def test_all_same_department_alone_needs_a_rare_surname():
    plans, skipped = _plan_all(_rec("Mark Graham", {"PLCY"}, 3),
                               _rec("Mark Stephen Graham", {"PLCY"}, 9), surname_count=14)
    assert not plans and "common surname" in skipped[0][1]


def test_all_never_merges_different_departments():
    plans, skipped = _plan_all(_rec("Gregory Ball", {"PSYC"}), _rec("Gregory Kendall Ball", {"JOUR"}))
    assert not plans and skipped[0][1] == "different departments"


def test_all_never_merges_a_hyphenated_surname():
    plans, skipped = _plan_all(_rec("Nadya Barnes", {"AASP200"}), _rec("Nadya Ramel-Barnes", {"AASP200"}))
    assert not plans and skipped[0][1] == "hyphenated surname"


def test_all_never_merges_after_a_short_first_name():
    plans, skipped = _plan_all(_rec("Yi Guo", {"CMSC420"}), _rec("Yi Ming Guo", {"CMSC420"}))
    assert not plans and "short first name" in skipped[0][1]


def test_all_site_reviews_count_as_course_data():
    # Reviews alone put "Jose Calderon" in CMSC, away from a SPAN namesake.
    plans, skipped = _plan_all(_rec("Jose Calderon", {"CMSC131"}, site_reviews=5),
                               _rec("Jose Rafael Calderon", {"SPAN301"}))
    assert not plans and skipped[0][1] == "different departments"


def test_all_never_merges_two_records_with_site_reviews():
    plans, skipped = _plan_all(_rec("Lena Crain", {"ENES100"}, site_reviews=1),
                               _rec("Lena Kavaliauskas Crain", {"ENES100"}, site_reviews=2))
    assert not plans and "site reviews" in skipped[0][1]


def test_all_merges_an_empty_record_only_under_a_rare_surname():
    plans, _ = _plan_all(_rec("Gaurav Agrawal"), _rec("Gaurav Ajay Agrawal"), surname_count=3)
    assert len(plans) == 1
    plans, skipped = _plan_all(_rec("Brian King"), _rec("Brian Stephen King", {"EDUC"}), surname_count=21)
    assert not plans and "common surname" in skipped[0][1]


def test_all_holds_back_a_name_nested_in_two_others():
    plans, skipped = _plan_all(_rec("Ana Perez"), _rec("Ana Maria Perez", {"USLT"}),
                               _rec("Ana Gutierrez-Perez"), surname_count=3)
    assert not plans and len(skipped) == 2


def test_all_planetterp_conflict_needs_the_flag_and_a_shared_department():
    pair = (_rec("John Tobin", {"ENGL", "CMLT"}, rating=4.5, reviews=8),
            _rec("John Constantine Tobin", {"ENGL"}, 24, rating=5.0, reviews=10))
    plans, skipped = _plan_all(*pair, surname_count=4)
    assert not plans and "--force-pair" in skipped[0][1]
    keep, merge = pair[1]["id"], pair[0]["id"]
    plans, _ = _plan_all(*pair, surname_count=4, force_pairs=frozenset({(keep, merge)}))
    assert len(plans) == 1 and plans[0].force
    # Named the other way round, the pair is not the one a person checked.
    plans, _ = _plan_all(*pair, surname_count=4, force_pairs=frozenset({(merge, keep)}))
    assert not plans


def test_all_planetterp_conflict_across_departments_is_never_forced():
    # "Jose Calderon"'s PlanetTerp reviews were for CMSC; Naharro-Calderon teaches SPAN.
    a = _rec("Jose Calderon", {"CMSC"}, rating=4.62, reviews=63)
    b = _rec("Jose Naharro Calderon", {"SPAN"}, rating=4.0, reviews=3)
    plans, _ = _plan_all(a, b, surname_count=4,
                         force_pairs=frozenset({(a["id"], b["id"]), (b["id"], a["id"])}))
    assert not plans


def test_all_never_keeps_a_garbled_name():
    plans, _ = _plan_all(_rec("Wanda Hern\x1andez", {"AMST"}, 20),
                         _rec("Wanda Roselee Hern\x1andez", {"AMST"}, 1))
    assert len(plans) == 1
    plans, _ = _plan_all(_rec("Wanda Hernandez", {"AMST"}, 1),
                         _rec("Wanda Roselee Hernandez\x1a", {"AMST"}, 20))
    assert plans[0].keep["name"] == "Wanda Hernandez"
