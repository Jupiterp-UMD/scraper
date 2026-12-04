#!/usr/bin/env python3
"""
Load `previous_term_courses` for a term the scheduled scrape never carried over.

    python3 scripts/backfill_previous_term_courses.py --term 202608 --dry-run
    python3 scripts/backfill_previous_term_courses.py --term 202608

`swap_section_instructors()` files the outgoing term into the table whenever
the cron moves forward, but only if the scraper that ran it passed its term.
The term in session when the table was introduced had already been replaced
by the next one, so it needs loading once, by this script.

Fall and Spring only. The review API's validTerm() rejects Summer and Winter,
so a summer course in the picker could only be filed under the wrong term;
`replace_previous_term_courses()` refuses them too.

Each term is scraped from Testudo afresh. Names are resolved read-only: first
against `instructor_aliases`, then, for a name with no alias in that spelling,
through `resolve_instructor()` -- the scraper's own resolver, without the part
that creates instructors or queues names. A name neither finds has no
professor page and is listed rather than created.

A term's rows are replaced in one transaction, so a failure leaves the term as
it was and re-running is harmless. The swap keeps only the two newest terms
before the live one, so a term older than both stored terms is trimmed at the
next scheduled run.

Run it after any batch of instructor merges, not before:
`merge_instructors()` copies rows to the survivor, but a merge between the
alias load here and the write makes the write fail on the deleted record. The
error is atomic; re-run.

The database refuses a term at or after the live one -- but only once the live
rows carry a term, which they do not until the first scheduled scrape after the
migration. The documented order runs this script in exactly that window, so
the check cannot catch a wrong --term then: pass only terms before the one the
workflows scrape.

After a write, the API may serve the old answer for a professor for up to its
cache TTL (15 minutes), and browsers for up to another 15.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from dotenv import load_dotenv

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from courses import get_depts, scrape_courses  # noqa: E402
from db import get_supabase_client  # noqa: E402
from names import is_denylisted, normalize_name  # noqa: E402
from sections import scrape_sections  # noqa: E402

# PostgREST truncates every response to the project's `max_rows` without saying
# so: 500 on the hosted project, 1000 in supabase/config.toml. Page at the
# smaller, and stop on an empty page rather than a short one.
PAGE = 500


def fall_or_spring(term: int) -> bool:
    return term % 100 in (1, 8)


def scrape_term(term: str) -> list[dict]:
    depts = [code for code, _ in get_depts(term)]
    course_codes = [course["course_code"] for course in scrape_courses(term, depts)]
    return scrape_sections(term, course_codes)


def load_aliases(client) -> dict[str, int]:
    aliases: dict[str, int] = {}
    offset = 0
    while True:
        page = (
            client.table("instructor_aliases")
            .select("alias_norm,instructor_id")
            .order("alias_norm")
            .range(offset, offset + PAGE - 1)
            .execute()
            .data
        )
        if not page:
            return aliases
        for row in page:
            aliases[row["alias_norm"]] = row["instructor_id"]
        offset += PAGE


def resolve_name(client, raw: str) -> int | None:
    """The scraper's resolver, read-only: no instructor is created, nothing queued."""
    rows = client.rpc("resolve_instructor", {"observed": raw}).execute().data or []
    for row in rows:
        if row.get("instructor_id") is not None:
            return row["instructor_id"]
    return None


def resolve(client, sections: list[dict], aliases: dict[str, int]) -> tuple[list[dict], set[str], int]:
    rows: dict[tuple[int, str], dict] = {}
    unresolved: set[str] = set()
    by_resolver = 0
    looked_up: dict[str, int | None] = {}
    for section in sections:
        for raw in section.get("instructors") or []:
            if not raw or is_denylisted(raw):
                continue
            normalized = normalize_name(raw)
            if not normalized:
                continue
            instructor_id = aliases.get(normalized)
            if instructor_id is None:
                if normalized not in looked_up:
                    looked_up[normalized] = resolve_name(client, raw)
                    by_resolver += looked_up[normalized] is not None
                instructor_id = looked_up[normalized]
            if instructor_id is None:
                unresolved.add(raw)
                continue
            rows[(instructor_id, section["course_code"])] = {
                "instructor_id": instructor_id,
                "course_code": section["course_code"],
            }
    return list(rows.values()), unresolved, by_resolver


def main() -> int:
    parser = argparse.ArgumentParser(description="Backfill previous_term_courses from Testudo")
    parser.add_argument("--term", action="append", required=True, type=int,
                        help="Six-digit Fall or Spring term code, e.g. 202608. Repeat for several.")
    parser.add_argument("--dry-run", action="store_true",
                        help="Scrape and resolve, print the counts, write nothing.")
    args = parser.parse_args()

    bad = [term for term in args.term if not fall_or_spring(term)]
    if bad:
        print(f"Refusing {bad}: only Fall (..08) and Spring (..01) terms can be reviewed.")
        return 2

    load_dotenv()
    client = get_supabase_client()
    aliases = load_aliases(client)
    print(f"{len(aliases)} aliases loaded.")

    failed = False
    for term in sorted(set(args.term), reverse=True):
        sections = scrape_term(str(term))
        if not sections:
            print(f"{term}: Testudo returned no sections; skipping.")
            continue
        rows, unresolved, by_resolver = resolve(client, sections, aliases)
        instructors = len({row["instructor_id"] for row in rows})
        print(f"{term}: {len(sections)} sections, {len(rows)} instructor-course rows "
              f"for {instructors} instructors ({by_resolver} names found only by the "
              f"resolver), {len(unresolved)} names unresolved.")
        for name in sorted(unresolved):
            print(f"    unresolved: {name}")
        if not rows:
            print(f"{term}: nothing resolved; leaving its rows alone.")
            continue
        if args.dry_run:
            continue
        try:
            written = client.rpc(
                "replace_previous_term_courses", {"p_term": term, "p_rows": rows}
            ).execute().data
        except Exception as error:  # noqa: BLE001 - reported; the write is atomic
            print(f"{term}: NOT written, the term is as it was: {error}")
            failed = True
            continue
        print(f"{term}: {written} rows written.")

    if args.dry_run:
        print("Dry run: nothing written.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
