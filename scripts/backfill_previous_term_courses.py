#!/usr/bin/env python3
"""
Load `previous_term_courses` for terms the scheduled scrape never carried over.

    python3 scripts/backfill_previous_term_courses.py --term 202608 --term 202605 --dry-run
    python3 scripts/backfill_previous_term_courses.py --term 202608 --term 202605

`swap_section_instructors()` files the outgoing term into the table whenever
the cron moves to a new one. That only covers terms the cron scraped with a
version of the scraper that passes its term. Two cases need this script:

  * The term in session when the table was introduced, since its rows had
    already been replaced by the next term's.
  * A term the cron skips entirely. It goes straight from spring to fall, so
    summer is only ever here if it is loaded by hand.

Each term is scraped from Testudo afresh and every instructor name is resolved
against `instructor_aliases`, read-only. Nothing here creates an instructor or
queues a name: the scheduled scrape already did that when the term was live,
and a name that resolves to nobody has no professor page to review on anyway.
Unresolved names are counted and listed.

A term's rows are replaced as a whole, so re-running is harmless. The swap
keeps the two newest terms before the live one, so loading a third has no
lasting effect.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from dotenv import load_dotenv

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from courses import get_depts, scrape_courses  # noqa: E402
from names import is_denylisted, normalize_name  # noqa: E402
from sections import scrape_sections  # noqa: E402

# PostgREST truncates every response to the project's `max_rows` without saying
# so: 500 on the hosted project, 1000 in supabase/config.toml. Page at the
# smaller, and stop on an empty page rather than a short one.
PAGE = 500
CHUNK = 1000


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


def live_term(client) -> int | None:
    from postgrest.exceptions import APIError

    try:
        rows = (
            client.table("section_instructors")
            .select("term")
            .not_.is_("term", "null")
            .order("term", desc=True)
            .limit(1)
            .execute()
            .data
        )
    except APIError as error:
        # 42703: no `term` column, i.e. the migration is not applied yet. A dry
        # run is still useful then; a real run would fail at the first write.
        if error.code == "42703":
            print("section_instructors has no term column: migration "
                  "20261203130000_previous_term_courses is not applied.")
            return None
        raise
    return rows[0]["term"] if rows else None


def resolve(sections: list[dict], term: int, aliases: dict[str, int]) -> tuple[list[dict], set[str]]:
    rows: dict[tuple[int, str], dict] = {}
    unresolved: set[str] = set()
    for section in sections:
        for raw in section.get("instructors") or []:
            if not raw or is_denylisted(raw):
                continue
            normalized = normalize_name(raw)
            instructor_id = aliases.get(normalized) if normalized else None
            if instructor_id is None:
                unresolved.add(raw)
                continue
            key = (instructor_id, section["course_code"])
            rows[key] = {"term": term, "instructor_id": instructor_id, "course_code": section["course_code"]}
    return list(rows.values()), unresolved


def replace_term(client, term: int, rows: list[dict]) -> None:
    client.table("previous_term_courses").delete().eq("term", term).execute()
    for start in range(0, len(rows), CHUNK):
        client.table("previous_term_courses").insert(rows[start:start + CHUNK]).execute()


def main() -> int:
    parser = argparse.ArgumentParser(description="Backfill previous_term_courses from Testudo")
    parser.add_argument("--term", action="append", required=True,
                        help="Six-digit term code, e.g. 202608. Repeat for several.")
    parser.add_argument("--dry-run", action="store_true",
                        help="Scrape and resolve, print the counts, write nothing.")
    args = parser.parse_args()

    load_dotenv()
    from grades.db import get_supabase_client  # needs DATABASE_URL and the service key

    client = get_supabase_client()
    current = live_term(client)
    terms = sorted({int(term) for term in args.term}, reverse=True)

    if current is not None:
        too_new = [term for term in terms if term >= current]
        if too_new:
            print(f"Refusing {too_new}: section_instructors already holds {current}, "
                  "and only earlier terms belong in previous_term_courses.")
            return 2
    else:
        print("section_instructors has no term recorded yet (no scrape since the "
              "migration); not checking the terms against it.")

    aliases = load_aliases(client)
    print(f"{len(aliases)} aliases loaded.")

    for term in terms:
        sections = scrape_term(str(term))
        if not sections:
            print(f"{term}: Testudo returned no sections; skipping.")
            continue
        rows, unresolved = resolve(sections, term, aliases)
        instructors = len({row["instructor_id"] for row in rows})
        print(f"{term}: {len(sections)} sections, {len(rows)} instructor-course rows "
              f"for {instructors} instructors, {len(unresolved)} names unresolved.")
        for name in sorted(unresolved):
            print(f"    unresolved: {name}")
        if not rows:
            print(f"{term}: nothing resolved; leaving its rows alone.")
            continue
        if not args.dry_run:
            replace_term(client, term, rows)
            print(f"{term}: written.")

    if args.dry_run:
        print("Dry run: nothing written.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
