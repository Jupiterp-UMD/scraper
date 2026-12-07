#!/usr/bin/env python3
"""
Merge instructor records that are one person recorded twice, where that is
what keeps a name stuck in `instructor_match_queue`.

    python3 scripts/merge_duplicate_instructors.py            # list only
    python3 scripts/merge_duplicate_instructors.py --apply    # merge
    python3 scripts/merge_duplicate_instructors.py --all      # every record, not just the queue

The September seed left pairs like "Brenda Harden" / "Brenda Jones Harden":
two records, usually both empty, for the same person. Every spelling of that
person then resolves to both and is queued as ambiguous, and keeps being queued
until the pair is merged. A moderator cannot settle the entry by picking one,
because the next spelling queues again.

Only pairs that are very likely one person are merged. All of these must hold:

  * the entry has exactly two candidates whose first names fit the observed
    one (see first_names_compatible() in the migrations);
  * the two names have the same first and last word, and every word of the
    shorter is in the longer: "Brenda Harden" inside "Brenda Jones Harden",
    but never "Javier Padilla Garcia" with "Javier Catano Garcia";
  * the surname is rare: at most --max-surname records carry it. "Laura Curl"
    and "Laura Elizabeth Curl" are one person; "Paige Smith" and "Paige
    Elizabeth Smith" may well not be;
  * merge_instructors() itself does not object. It refuses, as
    `needs_confirmation`, two records PlanetTerp rated differently, and this
    script never forces it.

Everything else stays in the queue for a person. The listing prints both sets,
so the skipped pairs can be merged by hand from the admin screen.

`--all` looks for the same nested pairs among every instructor record,
not only those blocking a queue entry: once the queue is worked, the
duplicates are still there and nothing else lists them. Without a queue entry
there is no observed spelling to vouch for the pair, so departments do it
instead, from grade rows, current sections and PlanetTerp reviews:

  * both records teach in a department in common: merged when at most
    --max-surname-same-dept records share the surname;
  * one or both records have no course data at all: merged only under the
    stricter --max-surname, as above;
  * they teach in different departments: never merged ("Gregory Ball" in
    PSYC is not "Gregory Kendall-Ball" in JOUR);
  * a record in more than one such pair ("Ana Perez" nests in both "Ana Maria
    Perez" and "Ana Gutierrez-Perez") is never merged;
  * PlanetTerp rated them separately: held back, unless they share a
    department and --force-same-dept-pt is given. PlanetTerp had duplicate
    pages too, so this is often one person, but check the reviews: "Jose
    Calderon"'s were for CMSC, not José Naharro-Calderón's SPAN.

Merging does not close the queue entries; re-resolving them does, now that
they have one candidate. Afterwards run scripts/backfill_instructor_ids.py for
the registrar entries; the next Testudo scrape settles its own.
"""

from __future__ import annotations

import argparse
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

from dotenv import load_dotenv

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from names import normalize_name  # noqa: E402

# Recorded as `p_actor`. merge_instructors() reserves the automated actor names
# (backfill, scraper, auto) for the resolver, and wants every merge to say who
# made it.
ACTOR = "merge_duplicate_instructors.py"

# Records sharing a surname, above which two names nesting inside each other
# stops being evidence of one person.
DEFAULT_MAX_SURNAME = 4

# With --all, records sharing a surname above which two nested names that
# also share a department stop being evidence of one person.
DEFAULT_MAX_SURNAME_SAME_DEPT = 20

# PostgREST silently caps responses at the project's max_rows (500 hosted).
PAGE_SIZE = 500


def first_names_compatible(a: str, b: str) -> bool:
    """Mirror of the SQL function of the same name."""
    return len(a) <= 2 or len(b) <= 2 or a[:2] == b[:2]


@dataclass
class Plan:
    keep: dict
    merge: dict
    observed: list[str]
    # merge_instructors() refuses two differently rated PlanetTerp records
    # unless forced. Only --all with --force-same-dept-pt ever sets this.
    force: bool = False


def _words(name: str | None) -> list[str]:
    return (normalize_name(name) or "").split()


def _nested(a: list[str], b: list[str]) -> bool:
    """Same first and last word, and the shorter's words all in the longer."""
    short, long_ = sorted((a, b), key=len)
    return (
        len(short) >= 2
        and short[0] == long_[0]
        and short[-1] == long_[-1]
        and set(short) < set(long_)
    )


def _keeper_order(c: dict) -> tuple:
    # A name with a control character in it ("Hern\x1andez", from a mangled
    # export) never survives: the survivor's name is the one shown. Then the
    # record with PlanetTerp reviews keeps its slug and page; after that,
    # whichever carries more data; then the older record, whose URL may
    # already be indexed.
    garbled = any(not ch.isprintable() for ch in c["name"])
    return (garbled, -(c.get("pt_review_count") or 0),
            -(c["grade_rows"] + c["sections"]), c["id"])


def plan_merges(
    queue: list[dict],
    instructors: dict[int, dict],
    surname_counts: Counter,
    max_surname: int = DEFAULT_MAX_SURNAME,
) -> tuple[list[Plan], list[tuple[list[dict], str]]]:
    """
    Decide which duplicate pairs to merge.

    `queue` is rows of `instructor_match_queue_detail`. Returns the merges and
    the pairs that looked like duplicates but were held back, with the reason.
    """
    plans: dict[tuple[int, int], Plan] = {}
    skipped: dict[tuple[int, ...], tuple[list[dict], str]] = {}

    for entry in queue:
        observed = _words(entry["observed"])
        if not observed:
            continue

        compatible = [
            c for c in entry["candidates"]
            if _words(c["name"]) and first_names_compatible(_words(c["name"])[0], observed[0])
        ]
        if len(compatible) < 2:
            continue

        key = tuple(sorted(c["id"] for c in compatible))
        if key in plans:
            plans[key].observed.append(entry["observed"])
            continue

        if len(compatible) > 2:
            # Only worth reporting if they at least share first and last name.
            if len({(_words(c["name"])[0], _words(c["name"])[-1]) for c in compatible}) == 1:
                skipped[key] = (compatible, f"{len(compatible)} records")
            continue

        a, b = compatible
        wa, wb = _words(a["name"]), _words(b["name"])
        if (wa[0], wa[-1]) != (wb[0], wb[-1]):
            continue  # two different people who were never claimed to be one
        if not _nested(wa, wb):
            skipped[key] = (compatible, "middle names differ")
            continue
        if surname_counts[wa[-1]] > max_surname:
            skipped[key] = (compatible, f"common surname ({surname_counts[wa[-1]]} records)")
            continue

        ra, rb = (instructors.get(c["id"], {}) for c in (a, b))
        ratings = {r.get("pt_average_rating") for r in (ra, rb)} - {None}
        if len(ratings) > 1:
            skipped[key] = (compatible, "PlanetTerp rated them separately")
            continue

        enriched = [{**c, "pt_review_count": instructors.get(c["id"], {}).get("pt_review_count")}
                    for c in compatible]
        keep, merge = sorted(enriched, key=_keeper_order)
        plans[key] = Plan(keep=keep, merge=merge, observed=[entry["observed"]])

    return list(plans.values()), list(skipped.values())


def plan_all_merges(
    instructors: dict[int, dict],
    surname_counts: Counter,
    max_surname: int = DEFAULT_MAX_SURNAME,
    max_surname_same_dept: int = DEFAULT_MAX_SURNAME_SAME_DEPT,
    force_same_dept_pt: bool = False,
) -> tuple[list[Plan], list[tuple[list[dict], str]]]:
    """
    Decide which nested-name pairs among ALL records to merge (`--all`).

    `instructors` maps id to a record with name, pt_average_rating,
    pt_review_count, grade_rows, sections and `depts`, the set of four-letter
    department prefixes it has taught or been reviewed in.
    """
    groups: dict[tuple[str, str], list[dict]] = {}
    for rec in instructors.values():
        words = _words(rec["name"])
        if len(words) >= 2:
            groups.setdefault((words[0], words[-1]), []).append(rec)

    pairs: list[tuple[dict, dict]] = []
    for recs in groups.values():
        for i, a in enumerate(recs):
            for b in recs[i + 1:]:
                if _nested(_words(a["name"]), _words(b["name"])):
                    pairs.append((a, b))

    in_pairs = Counter(r["id"] for pair in pairs for r in pair)
    plans: list[Plan] = []
    skipped: list[tuple[list[dict], str]] = []

    for a, b in pairs:
        group = [a, b]
        if in_pairs[a["id"]] > 1 or in_pairs[b["id"]] > 1:
            skipped.append((group, "a record nests in more than one other name"))
            continue

        surname = _words(a["name"])[-1]
        count = surname_counts[surname]
        da, db = a.get("depts") or set(), b.get("depts") or set()
        same_dept = bool(da & db)
        if da and db and not same_dept:
            skipped.append((group, "different departments"))
            continue

        ratings = {a.get("pt_average_rating"), b.get("pt_average_rating")} - {None}
        force = False
        if len(ratings) > 1:
            if not (same_dept and count <= max_surname_same_dept):
                skipped.append((group, "PlanetTerp rated them separately"))
                continue
            if not force_same_dept_pt:
                skipped.append((group, "PlanetTerp rated them separately (same department; "
                                       "--force-same-dept-pt merges)"))
                continue
            force = True

        if same_dept:
            if count > max_surname_same_dept:
                skipped.append((group, f"common surname ({count} records)"))
                continue
        elif count > max_surname:
            skipped.append((group, f"no shared department and a common surname ({count} records)"))
            continue

        keep, merge = sorted(group, key=_keeper_order)
        plans.append(Plan(keep=keep, merge=merge, observed=[], force=force))

    return plans, skipped


def _load_all(client) -> dict[int, dict]:
    """Every instructor, with the departments it has taught or been reviewed in."""
    rows = _fetch_all(lambda: client.table("instructors")
                      .select("id,name,pt_slug,pt_average_rating,pt_review_count").order("id"))
    recs = {r["id"]: {**r, "grade_rows": 0, "sections": 0, "depts": set()} for r in rows}

    # The materialized view, not course_instructor_grades_all: that one is a
    # plain view re-aggregating every grade row per page, and times out.
    graded = _fetch_all(lambda: client.table("course_instructor_grades")
                        .select("instructor_id,course_code,section_count")
                        .order("instructor_id").order("course_code"))
    for g in graded:
        rec = recs.get(g["instructor_id"])
        if rec:
            rec["grade_rows"] += g["section_count"] or 0
            rec["depts"].add(g["course_code"][:4])

    teaching = _fetch_all(lambda: client.table("section_instructors")
                          .select("instructor_id,course_code,sec_code")
                          .order("course_code").order("sec_code").order("instructor_id"))
    for t in teaching:
        rec = recs.get(t["instructor_id"])
        if rec:
            rec["sections"] += 1
            rec["depts"].add(t["course_code"][:4])

    by_slug = {r["pt_slug"]: r for r in recs.values() if r.get("pt_slug")}
    reviews = _fetch_all(lambda: client.table("planetterp_reviews")
                         .select("pt_slug,course_code").order("id"))
    for rv in reviews:
        rec = by_slug.get(rv["pt_slug"])
        if rec and rv.get("course_code"):
            rec["depts"].add(rv["course_code"][:4])

    return recs


def _fetch_all(query) -> list[dict]:
    rows: list[dict] = []
    while True:
        page = query().range(len(rows), len(rows) + PAGE_SIZE - 1).execute().data
        if not page:
            return rows
        rows.extend(page)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0].strip())
    parser.add_argument("--apply", action="store_true", help="Merge; without it, only list")
    parser.add_argument(
        "--max-surname", type=int, default=DEFAULT_MAX_SURNAME,
        help=f"Most records that may share the surname (default {DEFAULT_MAX_SURNAME})",
    )
    parser.add_argument("--all", action="store_true",
                        help="Look for nested-name pairs among every record, not just the queue")
    parser.add_argument(
        "--max-surname-same-dept", type=int, default=DEFAULT_MAX_SURNAME_SAME_DEPT,
        help="With --all: most records that may share the surname of a same-department pair "
             f"(default {DEFAULT_MAX_SURNAME_SAME_DEPT})",
    )
    parser.add_argument("--force-same-dept-pt", action="store_true",
                        help="With --all: also merge same-department pairs PlanetTerp rated separately")
    args = parser.parse_args()

    load_dotenv()
    from db import get_supabase_client

    client = get_supabase_client()

    if args.all:
        recs = _load_all(client)
        surnames = Counter(w[-1] for w in (_words(r["name"]) for r in recs.values()) if w)
        plans, skipped = plan_all_merges(recs, surnames, args.max_surname,
                                         args.max_surname_same_dept, args.force_same_dept_pt)
        print(f"{len(recs)} instructors; {len(plans)} duplicate pairs to merge, "
              f"{len(skipped)} held back.\n")
        for p in plans:
            print(f"  keep {p.keep['name']!r} (#{p.keep['id']}) <- {p.merge['name']!r} (#{p.merge['id']})"
                  f"   [{' '.join(sorted(p.keep['depts'] | p.merge['depts'])) or 'no course data'}]"
                  f"{'  (forced)' if p.force else ''}")
        if skipped:
            print("\nHeld back:")
            for group, reason in skipped:
                print(f"  {' / '.join(c['name'] for c in group)}  -- {reason}")
        _apply(client, plans, args.apply)
        return

    queue = _fetch_all(lambda: client.table("instructor_match_queue_detail").select("*").order("id"))
    rows = _fetch_all(lambda: client.table("instructors")
                      .select("id,name,pt_average_rating,pt_review_count").order("id"))
    instructors = {r["id"]: r for r in rows}
    surnames = Counter(w[-1] for w in (_words(r["name"]) for r in rows) if w)

    plans, skipped = plan_merges(queue, instructors, surnames, args.max_surname)

    print(f"{len(queue)} open queue entries; {len(plans)} duplicate pairs to merge, "
          f"{len(skipped)} held back for a person.\n")
    for p in plans:
        print(f"  keep {p.keep['name']!r} (#{p.keep['id']}) <- {p.merge['name']!r} (#{p.merge['id']})"
              f"   [{len(p.observed)} queue entr{'y' if len(p.observed) == 1 else 'ies'}]")
    if skipped:
        print("\nHeld back:")
        for group, reason in skipped:
            print(f"  {' / '.join(c['name'] for c in group)}  -- {reason}")

    _apply(client, plans, args.apply)


def _apply(client, plans: list[Plan], apply: bool) -> None:
    if not apply:
        print("\nNothing merged. Re-run with --apply to merge the pairs above.")
        return

    merged = refused = 0
    for p in plans:
        result = client.rpc("merge_instructors", {
            "p_keep": p.keep["id"],
            "p_merge_ids": [p.merge["id"]],
            "p_actor": ACTOR,
            "p_force": p.force,
        }).execute().data
        if result and result.get("status") == "merged":
            merged += 1
        else:
            refused += 1
            print(f"  not merged: {p.keep['name']!r} / {p.merge['name']!r}: {result}")

    if merged:
        print("Refreshing grade matviews...")
        client.rpc("refresh_grade_matviews", {}).execute()

    print(f"\n{merged} merged, {refused} refused.")
    print("Run scripts/backfill_instructor_ids.py to close the registrar queue entries "
          "these pairs were blocking; Testudo's close on the next scrape.")


if __name__ == "__main__":
    main()
