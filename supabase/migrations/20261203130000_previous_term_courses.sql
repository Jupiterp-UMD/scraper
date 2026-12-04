-- Keep what each professor taught in the two terms before the scraped one.
--
-- The scrape follows registration, not the calendar: from October the cron
-- scrapes the coming spring, and every run replaces `section_instructors`
-- wholesale. So for the rest of the fall semester nothing in the database says
-- who is teaching the term still in session. The review form builds its course
-- picker from grade history plus that table, so a student could not review the
-- course they were sitting in: a professor new this fall had an empty picker
-- and could not be reviewed at all. Counted on 2026-12-03, that was 169
-- professors with an empty picker and 1,243 with at least one current course
-- missing from it.
--
-- Grade data closes the gap, but only once the registrar releases a term's
-- grades, months after it ends. Two terms cover that delay: the term in session
-- while the next is being registered for, and the one before it while its
-- grades are still outstanding. Rows are plain (term, instructor, course) and
-- are carried over by the same swap that replaces the live table, in the same
-- transaction, whenever the scraped term moves forward.
--
-- Only terms the cron scrapes are carried over. A term it never scrapes can be
-- loaded with `scripts/backfill_previous_term_courses.py`, which accepts Fall
-- and Spring only: the review API's validTerm() rejects Summer and Winter, so a
-- summer course in the picker could only be filed under the wrong term.
--
-- Covered by db/tests/previous_term_courses.sql.


/* ============================ live table's term ========================== */

-- Which term the live rows describe, so the swap can tell when the scrape has
-- moved on. NULL on rows written before this migration and by any caller that
-- passes no term (a --department run, or a scraper predating this migration);
-- those are never carried over, because a row whose term is unknown cannot be
-- filed under one.
alter table section_instructors add column if not exists term int;

comment on column section_instructors.term is
    'Term these rows were scraped for. Set by swap_section_instructors(p_term); '
    'NULL when the caller passed none.';


/* ========================== previous_term_courses ======================== */

create table if not exists previous_term_courses (
    term          int    not null,
    -- Cascades with the instructor. merge_instructors(), re-issued below,
    -- copies a merged-away record's rows to the survivor before its delete.
    instructor_id bigint not null references instructors (id) on delete cascade,
    course_code   text   not null,
    primary key (term, instructor_id, course_code)
);

create index if not exists previous_term_courses_instructor_idx
    on previous_term_courses (instructor_id);

comment on table previous_term_courses is
    'Courses each instructor taught in the two most recent terms before the one '
    'in section_instructors. Carried over and trimmed by '
    'swap_section_instructors(p_term); loaded with '
    'replace_previous_term_courses() for terms the cron never carried over. '
    'Read through instructor_recent_courses.';

-- Readable by anon. That goes further than section_instructors, which has a
-- public RLS policy but no anon grant -- and instructor_recent_courses below
-- exposes the live rows too. Nothing new is disclosed: the same pairs are
-- public through sections_with_instructors, as Testudo publishes them.
alter table previous_term_courses enable row level security;

drop policy if exists previous_term_courses_public_read on previous_term_courses;
create policy previous_term_courses_public_read on previous_term_courses
    for select using (true);

revoke all on previous_term_courses from anon, authenticated, service_role;
grant select on previous_term_courses to anon, authenticated;
grant select, insert, update, delete on previous_term_courses to service_role;


/* ========================= swap_section_instructors ====================== */

-- Replaces the zero-argument version. `p_term` defaults to NULL so a scraper
-- deployed before this migration, which calls the RPC with `{}`, keeps working
-- exactly as before: no term recorded, nothing carried over.
drop function if exists swap_section_instructors();

create function swap_section_instructors(p_term int default null)
returns int
language plpgsql
security definer
set search_path = public, pg_catalog
as $$
declare
    staged    int;
    applied   int;
    live_term int;
begin
    select count(*) into staged from section_instructors_staging;

    -- An empty staging table means the scrape resolved nothing. Replacing the
    -- live table with that would throw away a correct answer for an empty one.
    if staged = 0 then
        raise exception 'swap_section_instructors called with an empty staging table; '
            'refusing to deactivate every instructor on the strength of a scrape '
            'that resolved nothing';
    end if;

    if p_term is not null then
        select max(term) into live_term from section_instructors;

        if live_term is not null and p_term < live_term then
            -- A hand-run of an older term. Neither carry the live term over nor
            -- trim: trimming relative to an older p_term would delete every
            -- stored term after it -- including the one in session, which only
            -- a backfill could restore. The next scheduled run moves forward
            -- again and carries this term's rows back over from the live table.
            raise notice 'swap_section_instructors: % is older than the live term %; '
                'previous_term_courses left as it is', p_term, live_term;
        else
            if live_term is null then
                -- Live rows written without a term (before this migration, by
                -- a --department run, or by an older scraper). Whatever term
                -- they describe cannot be filed, so it is not.
                raise notice 'swap_section_instructors: the live rows carry no term, '
                    'so nothing is carried into previous_term_courses';
            elsif live_term <> p_term then
                -- The scrape has moved forward: file the outgoing live rows
                -- under the term they were scraped for.
                insert into previous_term_courses (term, instructor_id, course_code)
                select distinct si.term, si.instructor_id, si.course_code
                  from section_instructors si
                 where si.term is not null
                on conflict do nothing;
            end if;

            -- Keep the two newest terms before the live one. A term at or after
            -- p_term is described by the live table instead.
            --
            -- The WHERE clause is required anyway: PostgREST sessions load
            -- pg_safeupdate. See 20260913020439.
            delete from previous_term_courses
             where term >= p_term
                or term not in (select distinct p.term
                                  from previous_term_courses p
                                 where p.term < p_term
                                 order by p.term desc
                                 limit 2);
        end if;
    end if;

    -- One transaction, so no reader observes the gap.
    delete from section_instructors where true;

    insert into section_instructors (course_code, sec_code, instructor_id, term)
    select s.course_code, s.sec_code, s.instructor_id, p_term
      from section_instructors_staging s;

    get diagnostics applied = row_count;

    truncate section_instructors_staging;

    return applied;
end;
$$;

comment on function swap_section_instructors(int) is
    'Replace section_instructors with the staging table in one transaction. '
    'When the scraped term moves forward, first carries the outgoing rows into '
    'previous_term_courses, keeping the two newest terms there. An older term '
    'leaves previous_term_courses untouched.';

revoke all on function swap_section_instructors(int) from public, anon, authenticated;
grant execute on function swap_section_instructors(int) to service_role;


/* ====================== replace_previous_term_courses ==================== */

-- The backfill's write, in one transaction: a delete and a chunked insert over
-- several requests could fail halfway and leave a term partly loaded, which the
-- API would then cache.
create function replace_previous_term_courses(p_term int, p_rows jsonb)
returns int
language plpgsql
security definer
set search_path = public, pg_catalog
as $$
declare
    live_term int;
    written   int;
begin
    -- Fall and Spring only, as the review API's validTerm() accepts. A summer
    -- course here would be offered in the picker and could only be filed under
    -- a different term.
    if p_term is null or p_term % 100 not in (1, 8) then
        raise exception 'replace_previous_term_courses: % is not a Fall or Spring term', p_term;
    end if;

    select max(term) into live_term from section_instructors;
    if live_term is not null and p_term >= live_term then
        raise exception 'replace_previous_term_courses: % is not before the live term %',
            p_term, live_term;
    end if;

    if p_rows is null or jsonb_array_length(p_rows) = 0 then
        raise exception 'replace_previous_term_courses: no rows for %; refusing to empty it', p_term;
    end if;

    delete from previous_term_courses where term = p_term;

    insert into previous_term_courses (term, instructor_id, course_code)
    select distinct p_term, r.instructor_id, r.course_code
      from jsonb_to_recordset(p_rows) as r(instructor_id bigint, course_code text)
    on conflict do nothing;

    get diagnostics written = row_count;
    return written;
end;
$$;

comment on function replace_previous_term_courses(int, jsonb) is
    'Replace one term of previous_term_courses with p_rows '
    '([{instructor_id, course_code}]) in one transaction. Fall and Spring '
    'terms before the live one only. Used by '
    'scripts/backfill_previous_term_courses.py.';

revoke all on function replace_previous_term_courses(int, jsonb) from public, anon, authenticated;
grant execute on function replace_previous_term_courses(int, jsonb) to service_role;


/* ========================= instructor_recent_courses ====================== */

-- What the review form's course picker offers beyond grade history: the courses
-- a professor teaches in the scraped term and taught in the two before it.
-- `term` is NULL for live rows written by a scrape that passed no term.
create or replace view instructor_recent_courses as
select i.slug as instructor_slug, c.course_code, c.term
  from (select si.instructor_id, si.course_code, si.term
          from section_instructors si
        union
        select p.instructor_id, p.course_code, p.term
          from previous_term_courses p) c
  join instructors i on i.id = c.instructor_id;

comment on view instructor_recent_courses is
    'Courses each instructor teaches in the scraped term or taught in the two '
    'terms before it, by slug. Feeds /v1/instructors/courses.';

revoke all on instructor_recent_courses from anon, authenticated, service_role;
grant select on instructor_recent_courses to anon, authenticated, service_role;


/* ============================ merge_instructors ========================== */

-- merge_instructors() as 20260927120000 defined it, plus one step: a
-- merged-away record's previous_term_courses rows are copied to the survivor
-- before the delete would cascade them away. `create or replace` keeps the
-- function's owner and grants.
create or replace function merge_instructors(
    p_keep      bigint,
    p_merge_ids bigint[],
    p_actor     text,
    p_force     boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
    keeper   instructors%rowtype;
    ids      bigint[];
    conflict jsonb;
    donor    instructors%rowtype;
    moved_grades   bigint := 0;
    moved_reviews  bigint := 0;
    moved_aliases  bigint := 0;
    moved_sections bigint := 0;
    moved_pt_reviews bigint := 0;
    moved_previous bigint := 0;
    dropped_links  bigint := 0;
begin
    if p_actor is null or btrim(p_actor) = '' then
        raise exception 'p_actor is required: a merge has to name who made it';
    end if;
    if p_actor in ('backfill', 'scraper', 'auto') then
        raise exception 'p_actor % is reserved for automated resolution', p_actor;
    end if;

    select * into keeper from instructors where id = p_keep;
    if not found then
        raise exception 'no instructor with id % to keep', p_keep;
    end if;

    -- Distinct, and never the keeper: a caller that sends the survivor in both
    -- lists is asking for it to be deleted at the end.
    select coalesce(array_agg(distinct x), '{}')
      into ids
      from unnest(coalesce(p_merge_ids, '{}')) t(x)
     where x <> p_keep;

    if cardinality(ids) = 0 then
        raise exception 'merge_instructors needs at least one record to merge into %', p_keep;
    end if;

    if exists (select 1 from unnest(ids) t(x)
                where not exists (select 1 from instructors where id = t.x)) then
        raise exception 'one or more ids in % do not exist', ids;
    end if;

    /* ------------------------- the one hard stop ------------------------- */
    --
    -- 0023's reasoning, enforced instead of written down: two records with two
    -- DIFFERENT PlanetTerp ratings are evidence of two different people, not of
    -- one person recorded twice. PlanetTerp rated them separately, which means
    -- students distinguished them. Merging fuses two professors' reputations
    -- into one page and is not reversible from the merged state.
    --
    -- Returned rather than raised. The admin API flattens a SQL exception into
    -- a generic 500 (`sendInternalError`), so raising here would tell the
    -- moderator only that something went wrong -- and the whole point is to
    -- show them the two ratings and let them decide. This mirrors how
    -- `resolve_instructor_match` returns `already_resolved`.
    if not p_force then
        select jsonb_agg(jsonb_build_object(
                   'id', i.id, 'name', i.name, 'slug', i.slug,
                   'pt_average_rating', i.pt_average_rating,
                   'pt_review_count', i.pt_review_count))
          into conflict
          from instructors i
         where i.id = any(ids)
           and i.pt_average_rating is not null
           and keeper.pt_average_rating is not null
           and i.pt_average_rating <> keeper.pt_average_rating;

        if conflict is not null then
            return jsonb_build_object(
                'status', 'needs_confirmation',
                'reason', 'planetterp_ratings_differ',
                'detail', 'These records carry different PlanetTerp ratings, '
                       || 'which usually means they are two different people who '
                       || 'share a name rather than one person recorded twice. '
                       || 'Merging fuses both reputations into one page and '
                       || 'cannot be undone.',
                'keep', jsonb_build_object(
                    'id', keeper.id, 'name', keeper.name, 'slug', keeper.slug,
                    'pt_average_rating', keeper.pt_average_rating,
                    'pt_review_count', keeper.pt_review_count),
                'conflicts', conflict);
        end if;
    end if;

    /* ------------------------ reassign everything ------------------------ */

    -- Reviews first, because this is the one that cannot be reconstructed.
    -- A grade row can be re-derived from the term's file and an alias from the
    -- next scrape; a student's review exists once.
    update reviews set instructor_id = p_keep where instructor_id = any(ids);
    get diagnostics moved_reviews = row_count;

    update grades set instructor_id = p_keep where instructor_id = any(ids);
    get diagnostics moved_grades = row_count;

    update instructor_aliases set instructor_id = p_keep where instructor_id = any(ids);
    get diagnostics moved_aliases = row_count;

    -- `section_instructors` is keyed (course_code, sec_code, instructor_id), so
    -- a section that listed both records -- exactly what a co-taught duplicate
    -- looks like -- would collide on the update. Drop the losing side first.
    delete from section_instructors si
     where si.instructor_id = any(ids)
       and exists (select 1 from section_instructors k
                    where k.course_code = si.course_code
                      and k.sec_code    = si.sec_code
                      and k.instructor_id = p_keep);
    get diagnostics dropped_links = row_count;

    update section_instructors set instructor_id = p_keep where instructor_id = any(ids);
    get diagnostics moved_sections = row_count;

    -- Courses taught in the terms before the live one (20261203130000). Copied
    -- to the survivor, skipping any it already has, and the originals go with
    -- the cascade when the merged-away records are deleted below. Without this
    -- a merge would take a duplicate's in-session courses out of the review
    -- picker -- and the duplicates are disproportionately professors new this
    -- term, the ones the table exists for.
    insert into previous_term_courses (term, instructor_id, course_code)
    select p.term, p_keep, p.course_code
      from previous_term_courses p
     where p.instructor_id = any(ids)
    on conflict do nothing;
    get diagnostics moved_previous = row_count;

    -- Earlier decisions that resolved to a record being merged away. The
    -- foreign key is NO ACTION, so leaving these would make the delete below
    -- fail; and the answer they record is still correct, just under a different
    -- id now.
    update instructor_match_queue set resolved_to = p_keep where resolved_to = any(ids);

    -- Candidate arrays are a bare bigint[] with no foreign key, so a merged-away
    -- id simply rots there: 0028's detail view joins candidates to `instructors`
    -- and drops the ones that no longer resolve, which is how two open entries
    -- ended up showing fewer options than they were queued with. Rewrite them
    -- to the survivor instead.
    update instructor_match_queue q
       set candidates = sub.rewritten
      from (
        select q2.id,
               (select array_agg(distinct case when x = any(ids) then p_keep else x end)
                  from unnest(q2.candidates) t(x)) as rewritten
          from instructor_match_queue q2
         where q2.candidates && ids
      ) sub
     where q.id = sub.id;

    /* ------------------- carry the survivor's facts over ------------------ */

    -- The donor with the most PlanetTerp reviews is the one worth inheriting
    -- from when the keeper has no PlanetTerp record of its own. Only ever fills
    -- a NULL: a keeper that already has a rating keeps it, and the case where
    -- both have one and they disagree was stopped above.
    select * into donor
      from instructors
     where id = any(ids) and pt_slug is not null
     order by coalesce(pt_review_count, 0) desc, id
     limit 1;

    update instructors i
       set first_seen_term = least(
               i.first_seen_term,
               (select min(d.first_seen_term) from instructors d where d.id = any(ids))),
           last_seen_term = greatest(
               i.last_seen_term,
               (select max(d.last_seen_term) from instructors d where d.id = any(ids))),
           -- Active if any of them was. The next scrape overwrites this from
           -- what it actually sees; until then, dropping the flag would hide a
           -- professor who is teaching right now.
           is_active = i.is_active
               or coalesce((select bool_or(d.is_active) from instructors d where d.id = any(ids)), false),
           pt_slug           = coalesce(i.pt_slug,           donor.pt_slug),
           pt_average_rating = coalesce(i.pt_average_rating, donor.pt_average_rating),
           pt_review_count   = coalesce(i.pt_review_count,   donor.pt_review_count),
           pt_snapshot_at    = coalesce(i.pt_snapshot_at,    donor.pt_snapshot_at),
           updated_at        = now()
     where i.id = p_keep;

    -- The survivor has at most one `pt_slug`, so any other slug among the
    -- merged-away records would leave its PlanetTerp reviews joined to nothing
    -- once the record is deleted. Repoint them to the survivor's.
    update planetterp_reviews p
       set pt_slug = k.pt_slug
      from instructors k
     where k.id = p_keep
       and k.pt_slug is not null
       and p.pt_slug <> k.pt_slug
       and p.pt_slug in (select d.pt_slug from instructors d
                          where d.id = any(ids) and d.pt_slug is not null);
    get diagnostics moved_pt_reviews = row_count;

    -- Every merged-away spelling becomes an alias of the survivor.
    --
    -- Without this the merge undoes itself: `reconcile_instructors` sees the
    -- old name in the next Testudo scrape, resolves nothing, and creates the
    -- duplicate again -- or queues it, putting the same decision back in front
    -- of the next moderator. Their existing aliases moved above; this covers
    -- the name on the record itself, which need never have had one.
    insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
    select normalize_name(d.name), d.name, p_keep, 'manual', 1.0
      from instructors d
     where d.id = any(ids)
       and normalize_name(d.name) is not null
       and btrim(normalize_name(d.name)) <> ''
    on conflict (alias_norm)
    do update set instructor_id = excluded.instructor_id,
                  source        = 'manual',
                  confidence    = 1.0;

    -- Nothing points here any more, so the cascades have nothing to take:
    -- previous_term_courses was copied to the survivor above.
    delete from instructors where id = any(ids);

    -- Reviews moved, so the survivor's review count and combined rating are
    -- now wrong on their public page. This is guarded by `is distinct from`
    -- internally and takes about a second over the whole table, which is worth
    -- it to keep a merge from leaving a visibly wrong number up until the
    -- nightly run.
    perform refresh_instructor_ratings();

    return jsonb_build_object(
        'status',          'merged',
        'kept',            p_keep,
        'kept_slug',       (select slug from instructors where id = p_keep),
        'merged',          to_jsonb(ids),
        'moved_reviews',   moved_reviews,
        'moved_grade_rows',moved_grades,
        'moved_aliases',   moved_aliases,
        'moved_sections',  moved_sections,
        'moved_planetterp_reviews', moved_pt_reviews,
        'moved_previous_term_courses', moved_previous,
        'dropped_duplicate_section_links', dropped_links,
        -- Same convention as 0028: a batch of decisions should pay for one
        -- refresh, not one per click.
        'matviews_stale',  true);
end;
$$;

comment on function merge_instructors(bigint, bigint[], text, boolean) is
    'Merge duplicate instructor records into one, reassigning reviews, grades, '
    'aliases, section links, previous-term courses, PlanetTerp reviews and past '
    'queue decisions before '
    'deleting the '
    'duplicates. Returns needs_confirmation instead of merging when the records '
    'carry different PlanetTerp ratings; pass p_force to override. Grade '
    'matviews are NOT refreshed -- call refresh_grade_matviews() after a batch.';
