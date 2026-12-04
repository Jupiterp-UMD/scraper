-- Keep what each professor taught in the two terms before the scraped one.
--
-- The scrape follows registration, not the calendar: from October the cron
-- scrapes the coming spring, and every run replaces `section_instructors`
-- wholesale. So for the rest of the fall semester nothing in the database says
-- who is teaching what *now*. The review form builds its course picker from
-- grade history plus that table, so a student could not review the course they
-- were sitting in: a professor new this fall had an empty picker and could not
-- be reviewed at all. Counted on 2026-12-03, that was 169 professors with an
-- empty picker and 1,243 with at least one current course missing from it.
--
-- Fall grades cover the gap eventually, but only months later. This keeps the
-- two most recent past terms -- this fall, and the summer before it -- as plain
-- (term, instructor, course) rows, carried over by the same swap that replaces
-- the live table, in the same transaction.
--
-- Only terms the cron actually scrapes are carried over automatically. A term
-- it skips (the cron goes straight from spring to fall) is only here if it was
-- loaded by hand: `scripts/backfill_previous_term_courses.py`.


/* ============================ live table's term ========================== */

-- Which term the live rows describe, so the swap can tell when the scrape has
-- moved on. NULL on rows written before this migration and by any caller that
-- does not pass a term; those are never carried over, because a row whose term
-- is unknown cannot be filed under one.
alter table section_instructors add column if not exists term int;

comment on column section_instructors.term is
    'Term these rows were scraped for. Set by swap_section_instructors(p_term); '
    'NULL when the caller passed none.';


/* ========================== previous_term_courses ======================== */

create table if not exists previous_term_courses (
    term          int    not null,
    -- Cascades with the instructor. merge_instructors() deletes the records it
    -- merges away, so their rows here go with them rather than moving to the
    -- kept record. They are at most two terms old and only feed a course
    -- picker, which grade data takes over from in time; carrying them across a
    -- merge would mean re-issuing merge_instructors() in full.
    instructor_id bigint not null references instructors (id) on delete cascade,
    course_code   text   not null,
    primary key (term, instructor_id, course_code)
);

create index if not exists previous_term_courses_instructor_idx
    on previous_term_courses (instructor_id);

comment on table previous_term_courses is
    'Courses each instructor taught in the two most recent terms before the one '
    'in section_instructors. Carried over and trimmed by '
    'swap_section_instructors(p_term); loaded by hand for terms the cron never '
    'scraped. Read through instructor_recent_courses.';

-- Public, like section_instructors: it mirrors what Testudo published.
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
        -- The scrape has moved to a different term: file the outgoing live rows
        -- under the term they were scraped for before they are replaced.
        select max(term) into live_term from section_instructors;

        if live_term is not null and live_term <> p_term then
            insert into previous_term_courses (term, instructor_id, course_code)
            select distinct si.term, si.instructor_id, si.course_code
              from section_instructors si
             where si.term is not null
            on conflict do nothing;
        end if;

        -- Keep the two newest terms before the live one. A term at or after
        -- p_term is now (or will be) described by the live table instead; this
        -- also covers a hand-run scrape of an older term, which the next
        -- scheduled run puts back.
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
    'Given the scraped term, first carries the outgoing rows into '
    'previous_term_courses when the term has changed, and keeps the two newest '
    'terms there.';

revoke all on function swap_section_instructors(int) from public, anon, authenticated;
grant execute on function swap_section_instructors(int) to service_role;


/* ======================== instructor_recent_courses ====================== */

-- What the review form's course picker offers beyond grade history: the courses
-- a professor teaches in the scraped term and taught in the two before it.
-- `term` is NULL for live rows written before the scraper passed one.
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
