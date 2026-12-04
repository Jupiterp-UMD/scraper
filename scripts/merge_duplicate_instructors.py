#!/usr/bin/env python3
"""
Merge instructor records that are one person recorded twice, where that is
what keeps a name stuck in `instructor_match_queue`.

    python3 scripts/merge_duplicate_instructors.py            # list only
    python3 scripts/merge_duplicate_instructors.py --apply    # merge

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
    # The record with PlanetTerp reviews keeps its slug and page; after that,
    # whichever carries more data; then the older record, whose URL may
    # already be indexed.
    return (-(c.get("pt_review_count") or 0), -(c["grade_rows"] + c["sections"]), c["id"])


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
    args = parser.parse_args()

    load_dotenv()
    from db import get_supabase_client

    client = get_supabase_client()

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

    if not args.apply:
        print("\nNothing merged. Re-run with --apply to merge the pairs above.")
        return

    merged = refused = 0
    for p in plans:
        result = client.rpc("merge_instructors", {
            "p_keep": p.keep["id"],
            "p_merge_ids": [p.merge["id"]],
            "p_actor": ACTOR,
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
