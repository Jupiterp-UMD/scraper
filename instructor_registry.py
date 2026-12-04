"""
Instructor identity, from the scraper's side.

Jupiterp used to get its instructor list from PlanetTerp, wholesale, nightly.
It now owns that list: instructors originate from Testudo section scrapes and
from sixteen years of registrar grade exports, and every observed spelling of a
name becomes an alias pointing at one instructor record.

The matching itself is NOT implemented here. It lives in SQL
(`resolve_instructor` / `link_instructor`, supabase/migrations/) and is called
through PostgREST, so that the nightly section scrape and the one-off grade
backfill cannot possibly disagree about who a name refers to. A name resolved
one way by one and another way by the other produces a duplicate instructor
whose grade history is split across two professor pages, which is both the most
likely failure of this migration and the most tedious to undo.

What lives here is the surrounding workflow: deduplicating names before they
reach the database, keeping `section_instructors` in step with each scrape, and
reporting how much ended up in the human queue.
"""

from __future__ import annotations

import time
from typing import TYPE_CHECKING, Iterable

from names import is_denylisted, normalize_name

if TYPE_CHECKING:  # pragma: no cover
    from supabase import Client

# PostgREST rejects very large request bodies, and a smaller batch makes a
# failed request identifiable rather than "something in these 4000 rows".
CHUNK_SIZE = 500

# Names per link_instructors_bulk() call. The size the grade backfill runs at in
# production (scripts/backfill_instructor_ids.py), where it was chosen so a
# batch of mostly unfamiliar names finishes inside the API role's statement
# timeout. A scrape's names are nearly all exact alias hits, so it has headroom.
LINK_BATCH = 250

# A batch the gateway fails, rather than the database, is retried.
#
# A 504 does not prove the batch never ran: the gateway can give up while the
# database is still working. A retry that raced that attempt could miss a
# brand-new professor exactly as the first attempt did and create them a second
# time - the duplicate instructor this module exists to prevent. So the delay
# outlasts the API role's statement timeout (about 8s on this project), by which
# point the first attempt has committed or been cancelled, and a retry after a
# commit sees its aliases as exact hits.
LINK_ATTEMPTS = 3
LINK_RETRY_DELAY_SEC = 15

# PostgREST's own connection failures: cannot reach the database, lost the
# connection, cannot build the schema cache, or timed out waiting for a pooled
# connection. None of them means the request itself was at fault.
POSTGREST_CONNECTION_CODES = frozenset({"PGRST000", "PGRST001", "PGRST002", "PGRST003"})

# Source label recorded on aliases and queue entries. Constrained by a check
# constraint on `source`, so a typo here fails loudly rather than silently
# inserting an unfilterable row.
SOURCE_TESTUDO = "testudo"
SOURCE_REGISTRAR = "registrar"
SOURCE_PLANETTERP = "planetterp"


class ReconcileReport:
    """What one reconciliation run did, for logging and for CI thresholds."""

    def __init__(self) -> None:
        self.observed = 0
        self.denylisted = 0
        self.resolved = 0
        self.created = 0
        self.queued = 0
        self.section_links = 0

    def __str__(self) -> str:
        # Every figure except `section_links` counts distinct normalized names,
        # so they are comparable to each other and sum sensibly.
        return (
            f"{self.observed} distinct names: {self.resolved} resolved, "
            f"{self.created} created, {self.queued} queued, "
            f"{self.denylisted} distinct placeholders skipped; "
            f"{self.section_links} section links"
        )


def distinct_instructor_names(sections_data: Iterable[dict]) -> dict[str, str]:
    """
    Every real instructor name in a section scrape, keyed by normalized form.

    Deduplicating here rather than in the database matters more than it looks:
    a large lecture course lists the same professor on thirty sections, and a
    department scrape would otherwise issue thousands of identical resolution
    calls. The value kept for each key is the first raw spelling seen, which is
    what gets stored as `alias_raw` for the audit trail.
    """
    names: dict[str, str] = {}
    for section in sections_data:
        for raw in section.get("instructors") or []:
            if is_denylisted(raw):
                continue
            normalized = normalize_name(raw)
            if normalized is not None and normalized not in names:
                names[normalized] = raw.strip()
    return names


def reconcile_instructors(
    sections_data: list[dict],
    term: int | None,
    print_output: bool,
    client: "Client | None" = None,
    *,
    record_term: bool = True,
) -> ReconcileReport:
    """
    Resolve every instructor named in a section scrape and rebuild
    `section_instructors`.

    New professors are created automatically here - a person teaching a section
    this term is real, and making a human confirm each one every August would
    make the scrape unusable. The grade backfill deliberately does the
    opposite; see `scripts/backfill_instructors.py`.

    `record_term=False` swaps without telling the database the term, so the
    run cannot move `previous_term_courses`. For partial scrapes (`main.py
    --department`): filed as a whole term, one department's sections would
    stand in for everyone's.
    """
    report = ReconcileReport()

    # Both counts are over DISTINCT normalized names, not over occurrences.
    #
    # `denylisted` used to count every occurrence across every section while
    # `observed` counted distinct names, and the summary line presented the two
    # as one series -- "12 distinct names: ... 340 skipped as placeholders".
    # A large lecture course lists the same "Instructor: TBA" on thirty
    # sections, so the placeholder figure was inflated by roughly the average
    # section count and was not comparable to anything next to it. The
    # docstring notes these feed CI thresholds, which is where a mismatched
    # denominator stops being cosmetic.
    names = distinct_instructor_names(sections_data)
    report.observed = len(names)

    distinct_placeholders = {
        normalized
        for s in sections_data
        for raw in (s.get("instructors") or [])
        if is_denylisted(raw)
        for normalized in (normalize_name(raw),)
        if normalized is not None
    }
    report.denylisted = len(distinct_placeholders)

    if print_output:
        print(f"Would reconcile {len(names)} distinct instructor names for term {term}")
        for normalized, raw in sorted(names.items()):
            print(f"  {normalized:<40} {raw}")
        return report

    if client is None:
        from db import get_supabase_client

        client = get_supabase_client()

    # Resolve every distinct name. `link_instructor` writes the alias on a
    # confident match, creates the instructor when nothing at all was similar,
    # and queues anything ambiguous. It returns null in that last case.
    #
    # Batched through `link_instructors_bulk`, which calls it once per name
    # server-side. This used to be one request per name: ~3,000 round trips a
    # run, where a single gateway 504 on any of them ended the run after
    # `sections` had already been replaced, so every professor rendered
    # unlinked until the next run succeeded. That happened on 2026-09-13,
    # minutes after an identical run went through.
    resolved: dict[str, int] = {}
    known_before = _instructor_count(client)

    context = {"term": term} if term is not None else None
    items = list(names.items())
    for start in range(0, len(items), LINK_BATCH):
        batch = [
            {"name_norm": normalized, "observed": raw, "context": context, "seen_term": term}
            for normalized, raw in items[start : start + LINK_BATCH]
        ]
        for entry in _link_batch(client, batch):
            if entry["instructor_id"] is None:
                report.queued += 1
            else:
                resolved[entry["name_norm"]] = entry["instructor_id"]
                report.resolved += 1

    report.created = max(0, _instructor_count(client) - known_before)
    report.resolved -= report.created

    _rebuild_section_instructors(client, sections_data, resolved, report, term if record_term else None)
    _mark_active(client, list(resolved.values()), term)

    # `sections.instructor_slugs` is what lets the site link a professor from a
    # section without matching on their name. It is derived from the aliases
    # this function just wrote, so it has to be recomputed here rather than by
    # whatever wrote `sections` -- at upload time the names have not been
    # resolved yet.
    #
    # Not fatal. A null slug array degrades to an unlinked professor name,
    # which is worth far more than failing a scrape that has already uploaded
    # everything else correctly.
    try:
        client.rpc("refresh_section_instructor_slugs", {}).execute()
    except Exception as error:  # noqa: BLE001 - reported, never raised
        print(f"WARNING: could not refresh section instructor slugs: {error}")
        print("Professors will render unlinked in the planner until this is re-run.")

    return report


def _instructor_count(client: "Client") -> int:
    response = client.table("instructors").select("id", count="exact").limit(1).execute()
    return response.count or 0


def _link_batch(client: "Client", batch: list[dict]) -> list[dict]:
    """
    One `link_instructors_bulk` call, retried if it failed on the way to the
    database rather than in it.

    An error the database raised - a statement timeout, a constraint - would
    fail identically on a retry and is raised at once. Retrying is otherwise
    safe because a batch is one statement: it either committed, and every name
    in it now comes back as an exact alias hit, or it rolled back entirely. See
    LINK_RETRY_DELAY_SEC for why the wait is as long as it is.
    """
    attempt = 1
    while True:
        try:
            return (
                client.rpc(
                    "link_instructors_bulk",
                    {"batch": batch, "p_source": SOURCE_TESTUDO, "p_create_if_missing": True},
                )
                .execute()
                .data
                or []
            )
        except Exception as error:  # noqa: BLE001 - anything not transient is re-raised
            if attempt >= LINK_ATTEMPTS or not _is_transient(error):
                raise
            print(
                f"WARNING: link_instructors_bulk failed in transit (attempt {attempt} of "
                f"{LINK_ATTEMPTS}): {error}. Retrying in {LINK_RETRY_DELAY_SEC}s."
            )
            time.sleep(LINK_RETRY_DELAY_SEC)
            attempt += 1


def _is_transient(error: Exception) -> bool:
    """
    Whether `error` came from the path to the database rather than from it.

    A gateway failure has no PostgREST JSON body, so the client substitutes the
    HTTP status for the error code - the integer 504 in the run that prompted
    this. A database error always carries a string SQLSTATE such as '57014'.
    """
    import httpx
    from postgrest.exceptions import APIError

    if isinstance(error, httpx.TransportError):
        return True
    if isinstance(error, APIError):
        code = str(error.code)
        return code in {"502", "503", "504"} or code in POSTGREST_CONNECTION_CODES
    return False


def _rebuild_section_instructors(
    client: "Client",
    sections_data: list[dict],
    resolved: dict[str, int],
    report: ReconcileReport,
    term: int | None = None,
) -> None:
    """
    Replace `section_instructors` with what this scrape saw.

    `term` is passed to the swap so it can tell when the scrape has moved
    forward. When it has, the swap first files the outgoing rows in
    `previous_term_courses`, which keeps the two terms before the scraped one.
    The cron scrapes the coming term from registration onward, so without this,
    nothing records who is teaching the term still in session -- and the review
    form could not offer a student the course they are sitting in.

    Testudo data is a snapshot, so this table is a snapshot too - a professor
    who stopped teaching a section must disappear from it, which an upsert
    alone would not do. This is safe to replace wholesale precisely because
    nothing references it; `instructors` itself is never cleared, and `db.py`
    has a guard to keep it that way.

    The replacement goes through a staging table.

    This used to delete the live rows a chunk of course codes at a time and
    then insert the new ones a chunk at a time, over a dozen or more separate
    requests with no transaction around them. `active_instructors` was then a
    plain view over this table, so for the whole of that sequence it was
    missing everyone whose sections had been deleted and not yet re-inserted -
    and momentarily it was empty. The course planner reads that view through an
    endpoint cached for twelve hours by the API and twelve more by the browser,
    so a single cache miss inside the window could pin an empty professor list
    for a day, with nothing logging an error because the answer was accurate
    when it was read.

    The view now reads `instructors.is_active` instead, so this table no longer
    backs it. The swap stays atomic anyway: `instructor_match_queue_detail`
    reads these rows, the foreign key to `instructors` lives here, and CI
    checks the two against each other.

    Rows still upload in chunks - PostgREST rejects very large bodies, and a
    failed chunk should be identifiable - but into a table nothing reads. The
    visible switch is one statement in `swap_section_instructors`.
    """
    rows = []
    for section in sections_data:
        for raw in section.get("instructors") or []:
            normalized = normalize_name(raw)
            instructor_id = resolved.get(normalized) if normalized else None
            if instructor_id is None:
                continue
            rows.append(
                {
                    "course_code": section["course_code"],
                    "sec_code": section["sec_code"],
                    "instructor_id": instructor_id,
                }
            )

    # Deduplicate: a section listing the same professor twice (which Testudo
    # does) would otherwise violate the primary key mid-batch.
    unique = list({(r["course_code"], r["sec_code"], r["instructor_id"]): r for r in rows}.values())
    report.section_links = len(unique)

    if not unique:
        # The swap refuses an empty set, and it is right to. Say so here rather
        # than letting the RPC raise, since this is the point where the reason
        # is known: the scrape resolved no instructor to any section.
        print(
            "WARNING: no section-instructor links resolved; leaving the previous "
            "scrape's links in place."
        )
        return

    # Clear anything a previous interrupted run left behind, then upload.
    client.table("section_instructors_staging").delete().neq("course_code", "").execute()
    for chunk in _chunked(unique):
        client.table("section_instructors_staging").insert(chunk).execute()

    applied = _swap(client, term)
    if applied is not None and int(applied) != len(unique):
        print(
            f"WARNING: staged {len(unique)} section links but the swap applied "
            f"{applied}."
        )


def _swap(client: "Client", term: int | None):
    """
    Call `swap_section_instructors`, with the term when the database takes one.

    PGRST202 means PostgREST knows no function of that name taking `p_term`:
    migration 20261203130000 is not applied yet, or its schema reload has not
    happened. Failing here would come after `sections` was already replaced and
    before `is_active` and the planner's slugs are refreshed, so every scheduled
    run would leave those stale. Swap the old way instead, and say so.
    """
    from postgrest.exceptions import APIError

    if term is None:
        return client.rpc("swap_section_instructors", {}).execute().data
    try:
        return client.rpc("swap_section_instructors", {"p_term": term}).execute().data
    except APIError as error:
        if error.code != "PGRST202":
            raise
        print(
            "WARNING: swap_section_instructors takes no term here (migration "
            "20261203130000 not applied, or the schema cache not reloaded); "
            "swapping without one, so nothing is carried into previous_term_courses."
        )
        return client.rpc("swap_section_instructors", {}).execute().data


def _mark_active(client: "Client", instructor_ids: list[int], term: int | None) -> None:
    """
    Flag everyone seen this scrape as active, and everyone else as not.

    `is_active` is a stored column rather than a view because the professor
    directory filters and sorts on it, and a correlated subquery against
    `section_instructors` on every directory query is exactly the kind of thing
    that looks fine at 2,000 instructors and stops working at 20,000. It is
    not merely the fast path but the definition: `active_instructors`
    selects on it, so this call is what publishes the scrape's answer, and the
    ordering below it matters.

    One RPC, not a clear-then-set.

    This used to unset the flag for everyone in one request and then set it
    again in chunks of 500 across six or more further requests, with nothing
    holding a transaction over them. Between the first and the last, every
    instructor read as inactive - and the professor directory, which filters on
    exactly this column, would have shown nothing to anyone who loaded it then.
    `set_active_instructors` does the whole swap in one statement, so there is
    no moment at which the answer is neither the old set nor the new one.
    """
    if not instructor_ids:
        # The SQL refuses this too. Returning here keeps the reason legible:
        # a scrape that resolved nobody should leave the previous answer alone,
        # not mark all 15,000 instructors inactive.
        return

    client.rpc(
        "set_active_instructors",
        {"p_ids": instructor_ids, "p_seen_term": term},
    ).execute()


def unresolved_queue_size(client: "Client") -> int:
    """
    Open entries in `instructor_match_queue`.

    `ci.py` asserts on this. A Testudo format change that breaks name parsing
    shows up here as a spike long before it shows up as professor pages with no
    grade data, which is the failure this whole design exists to make loud.
    """
    response = (
        client.table("instructor_match_queue")
        .select("id", count="exact")
        .is_("resolved_at", "null")
        .limit(1)
        .execute()
    )
    return response.count or 0


def _chunked(items: list, size: int = CHUNK_SIZE):
    for start in range(0, len(items), size):
        yield items[start : start + size]
