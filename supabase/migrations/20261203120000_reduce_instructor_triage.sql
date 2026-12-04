-- Fewer instructor_match_queue entries that a human can only rubber-stamp.
--
-- By December the queue held 1,159 open entries, and almost none of them were
-- decisions:
--
--   * 913 had no candidates at all: nobody in `instructors` shares the surname
--     and first initial. The only possible answer is "create", which a
--     moderator could not make any better informed than the resolver.
--     Handled outside this file: the grade backfill now creates by default
--     (scripts/backfill_instructor_ids.py). What this file adds is that a
--     record created from a historical registrar name starts inactive.
--
--   * Some were "ambiguous" only because step 3 of resolve_instructor()
--     matches on first initial alone: "Sudip Shrestha" was held against
--     "Snehesh Shrestha" and "Srijan Shrestha". Two spelled-out first names
--     that do not even share their first two letters are not one person.
--
-- The rest (duplicate records like "Brenda Harden" / "Brenda Jones Harden")
-- are fixed by merging them, scripts/merge_duplicate_instructors.py, not here.


/* ======================== first-name compatibility ====================== */

-- Could these two normalized first names belong to the same person?
--
-- Deliberately loose, because a false "no" now does more than queue: it can
-- let the resolver create a second record for someone who already has one.
-- So it only says no when both names are spelled out (three letters or more)
-- and they part ways within their first two letters. That keeps every pairing
-- the old initial match was actually right about:
--
--   'dave'  / 'david'     yes  (shared 'da')
--   'jeff'  / 'jeffrey'   yes
--   'j'     / 'jason'     yes  (an initial matches anything it abbreviates)
--   'pc'    / 'patrick'   yes  (two letters are treated as initials)
--   'sudip' / 'snehesh'   no
--   'ruoshi'/ 'rossina'   no
--
-- Nicknames that change the opening letters (bill / william, bob / robert)
-- never reached step 3 to begin with: it already required the same initial.
create or replace function first_names_compatible(a text, b text)
returns boolean
language sql
immutable
strict
parallel safe
as $$
    select length(a) <= 2
        or length(b) <= 2
        or left(a, 2) = left(b, 2)
$$;

comment on function first_names_compatible(text, text) is
    'True unless both first names are spelled out (3+ letters) and differ in '
    'their first two letters. Gates the first-initial step of '
    'resolve_instructor().';


/* ============================== resolver ================================ */

-- resolve_instructor() as 20260912200959 defined it, with step 3 also
-- requiring first_names_compatible(). Steps 1, 2 and 4 are unchanged.
create or replace function resolve_instructor(observed text)
returns table (instructor_id bigint, confidence real, method text, candidates bigint[])
language plpgsql
stable
set search_path = public, extensions, pg_catalog
as $$
declare
    norm     text := normalize_name(observed);
    surname  text;
    given    text;
    initial  text;
    matches  bigint[];
begin
    if norm is null or is_instructor_denylisted(observed) then
        return;
    end if;

    -- 1. Exact alias hit.
    select array_agg(a.instructor_id)
      into matches
      from instructor_aliases a
     where a.alias_norm = norm;

    if array_length(matches, 1) = 1 then
        return query select matches[1], 1.0::real, 'exact'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        -- Two instructors claiming the same spelling is a data error, not an
        -- ambiguity to resolve automatically.
        return query select null::bigint, null::real, 'ambiguous_alias'::text, matches;
        return;
    end if;

    surname := name_surname(norm);

    -- 2. First + last, middles dropped, within this surname.
    select array_agg(distinct id)
      into matches
      from (
          select i.id
            from instructors i
           where i.name_norm is not null
             and name_surname(i.name_norm) = surname
             and name_first_last(i.name_norm) = name_first_last(norm)
           union
          select a.instructor_id
            from instructor_aliases a
           where name_surname(a.alias_norm) = surname
             and name_first_last(a.alias_norm) = name_first_last(norm)
      ) s;

    if array_length(matches, 1) = 1 then
        return query select matches[1], 0.9::real, 'first_last'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        return query select null::bigint, null::real, 'ambiguous_first_last'::text, matches;
        return;
    end if;

    -- 3. First initial + last. "s walsh" matches "shane walsh" only if it is
    --    the only Walsh whose first name starts with s. A candidate whose
    --    spelled-out first name is plainly a different name ("snehesh" for
    --    "sudip") is not a candidate at all; see first_names_compatible().
    given   := name_first(norm);
    initial := left(given, 1);

    select array_agg(distinct id)
      into matches
      from (
          select i.id
            from instructors i
           where i.name_norm is not null
             and name_surname(i.name_norm) = surname
             and left(name_first(i.name_norm), 1) = initial
             and first_names_compatible(name_first(i.name_norm), given)
           union
          select a.instructor_id
            from instructor_aliases a
           where name_surname(a.alias_norm) = surname
             and left(name_first(a.alias_norm), 1) = initial
             and first_names_compatible(name_first(a.alias_norm), given)
      ) s;

    if array_length(matches, 1) = 1 then
        return query select matches[1], 0.7::real, 'first_initial'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        return query select null::bigint, null::real, 'ambiguous_initial'::text, matches;
        return;
    end if;

    -- 4. Trigram similarity, to catch typos and transliteration differences
    --    only. Still confined to an exact surname match, so this can correct
    --    "Steven" vs "Stephen" but never "Levin" vs "Levine".
    return query
    with scored as (
        select i.id,
               similarity(i.name_norm, norm) as sim
          from instructors i
         where i.name_norm is not null
           and name_surname(i.name_norm) = surname
           and similarity(i.name_norm, norm) >= 0.85
    )
    select s.id, s.sim::real, 'trigram'::text, array_agg(s.id) over ()
      from scored s
     order by s.sim desc
     limit 1;
end;
$$;


/* ============================ link_instructor =========================== */

-- link_instructor() as 20260912200959 defined it, with one change: a record it
-- creates is active only when Testudo is the source. A registrar name comes
-- from a grade file for a past term, so the person is not known to be teaching
-- now; marking them active put a 2010 lecturer on the active list until the
-- next scrape corrected it, and that gap is what ACTIVE_DRIFT_CEILING in ci.py
-- had to absorb.
create or replace function link_instructor(
    observed          text,
    source            text,
    context           jsonb   default null,
    create_if_missing boolean default false,
    seen_term         int     default null
)
returns bigint
language plpgsql
set search_path = public, extensions, pg_catalog
as $$
#variable_conflict use_column
declare
    norm       text := normalize_name(link_instructor.observed);
    r          record;
    new_id     bigint;
    auto_actor text := case link_instructor.source
                           when 'registrar' then 'backfill'
                           when 'testudo'   then 'scraper'
                           else 'auto'
                       end;
begin
    if norm is null or is_instructor_denylisted(link_instructor.observed) then
        return null;
    end if;

    select * into r from resolve_instructor(link_instructor.observed);

    if r.instructor_id is not null then
        insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
        values (norm, link_instructor.observed, r.instructor_id,
                link_instructor.source, r.confidence)
        on conflict (alias_norm) do nothing;

        if link_instructor.seen_term is not null then
            update instructors
               set first_seen_term = least(coalesce(first_seen_term, link_instructor.seen_term),
                                           link_instructor.seen_term),
                   last_seen_term  = greatest(coalesce(last_seen_term, link_instructor.seen_term),
                                              link_instructor.seen_term)
             where id = r.instructor_id;
        end if;

        -- This spelling was queued on an earlier pass and has now been
        -- settled. Only ever closes a row this call actually resolved.
        update instructor_match_queue q
           set resolved_to = r.instructor_id,
               resolved_at = now(),
               resolved_by = auto_actor
         where q.observed_norm = norm
           and q.source        = link_instructor.source
           and q.resolved_at is null;

        return r.instructor_id;
    end if;

    if link_instructor.create_if_missing and r.method is null then
        insert into instructors (name, slug, first_seen_term, last_seen_term, is_active)
        values (link_instructor.observed,
                next_instructor_slug(link_instructor.observed),
                link_instructor.seen_term, link_instructor.seen_term,
                link_instructor.source = 'testudo')
        returning id into new_id;

        insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
        values (norm, link_instructor.observed, new_id, link_instructor.source, 1.0)
        on conflict (alias_norm) do nothing;

        update instructor_match_queue q
           set resolved_to = new_id,
               resolved_at = now(),
               resolved_by = auto_actor
         where q.observed_norm = norm
           and q.source        = link_instructor.source
           and q.resolved_at is null;

        return new_id;
    end if;

    insert into instructor_match_queue (observed, source, context, candidates)
    values (link_instructor.observed, link_instructor.source,
            link_instructor.context, r.candidates)
    on conflict (observed_norm, source) where resolved_at is null
    do update set context = coalesce(instructor_match_queue.context, excluded.context);

    return null;
end;
$$;

comment on function link_instructor(text, text, jsonb, boolean, int) is
    'Single entry point for instructor resolution. Called by the Testudo '
    'scrape and the grade backfill and ingest, all with create_if_missing => '
    'true. Creates only when nothing similar exists; a record created from a '
    'registrar name starts inactive. Returns null when the name was queued.';


/* ===================== auto-resolution review surface =================== */

-- `outcome` used to infer "created" from an empty candidate list. Entries the
-- tightened step 3 settles were queued WITH candidates, the ones it now
-- rejects, so they would have been labelled `matched` and dropped out of the
-- set this view exists to put in front of a reviewer. Judge by whether the
-- instructor record is newer than the queue entry instead.
create or replace view instructor_match_auto_resolved as
select q.id,
       q.observed,
       q.observed_norm,
       q.source,
       q.resolved_by,
       q.resolved_at,
       q.resolved_to        as instructor_id,
       i.name               as instructor_name,
       i.slug               as instructor_slug,
       coalesce(array_length(q.candidates, 1), 0) as candidate_count,
       case when i.created_at >= q.created_at
            then 'created'  else 'matched' end     as outcome,
       (select count(*) from grades g where g.instructor_id = q.resolved_to) as grade_rows
from instructor_match_queue q
join instructors i on i.id = q.resolved_to
where q.resolved_by in ('backfill', 'scraper', 'auto');
