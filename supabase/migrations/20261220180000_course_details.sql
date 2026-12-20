-- Keep each course's details after the term it was scraped for.
--
-- `courses` is a snapshot of one term: every scrape replaces it, and a course
-- not offered in the scraped term is deleted. That is right for the planner,
-- which must only offer what can be registered for, but it means the title,
-- description and prerequisites of every other course are thrown away. Counted
-- on 2026-12-20, grade history covers 16,307 course codes and `courses` holds
-- 4,582, so a course page for most of them could show grades and professors
-- but not what the course is.
--
-- `course_details` is the same row kept by course code and never deleted, with
-- the last term it was seen in. It is written by the same call that replaces
-- the snapshot, in the same transaction, so it costs the scrape nothing and
-- cannot drift from it.
--
-- It starts from whatever `courses` holds today. Terms before that can be
-- loaded with `python main.py --courses --term <term> --details-only`, which
-- scrapes a term into this table without touching the live catalog.


/* ============================= course_details ============================ */

create table if not exists course_details (
    like courses including defaults,
    -- The newest term the details were scraped for. NULL when the caller gave
    -- none, which only a scraper predating this migration does.
    last_term  int,
    updated_at timestamptz not null default now(),
    primary key (course_code)
);

comment on table course_details is
    'The details of every course ever scraped, kept after `courses` drops it. '
    'Written by record_course_details(), which replace_catalog() calls. '
    'last_term is the newest term the course was seen in.';

-- Readable by anon: these are the rows `courses` already publishes, kept longer.
alter table course_details enable row level security;

drop policy if exists course_details_public_read on course_details;
create policy course_details_public_read on course_details
    for select using (true);

revoke all on course_details from anon, authenticated, service_role;
grant select on course_details to anon, authenticated;
grant select, insert, update, delete on course_details to service_role;


/* ========================== record_course_details ======================== */

-- Upsert a scrape's courses. Nothing is ever deleted here.
--
-- A course already recorded from a newer term keeps those details: loading an
-- older term fills in courses that have since stopped being offered without
-- rolling the rest back to an older description. A NULL term on either side
-- cannot be ordered, so the incoming row wins, as the most recent write.
create or replace function record_course_details(p_courses jsonb, p_term int default null)
returns int
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
    written int;
begin
    if p_courses is null
       or jsonb_typeof(p_courses) <> 'array'
       or jsonb_array_length(p_courses) = 0 then
        raise exception 'record_course_details: p_courses must be a non-empty array';
    end if;

    insert into course_details
        (course_code, name, min_credits, max_credits, gen_eds, conditions, description, last_term)
    select n.course_code, n.name, n.min_credits, n.max_credits, n.gen_eds, n.conditions,
           n.description, p_term
      from jsonb_populate_recordset(null::courses, p_courses) n
    on conflict (course_code) do update
       set name        = excluded.name,
           min_credits = excluded.min_credits,
           max_credits = excluded.max_credits,
           gen_eds     = excluded.gen_eds,
           conditions  = excluded.conditions,
           description = excluded.description,
           last_term   = excluded.last_term,
           updated_at  = now()
     where course_details.last_term is null
        or excluded.last_term is null
        or excluded.last_term >= course_details.last_term;

    get diagnostics written = row_count;
    return written;
end;
$$;

comment on function record_course_details(jsonb, int) is
    'Upsert scraped courses into course_details under p_term. Never deletes, and '
    'never overwrites details recorded from a newer term.';

revoke execute on function record_course_details(jsonb, int) from public, anon, authenticated;
grant execute on function record_course_details(jsonb, int) to service_role;


/* ============================= replace_catalog =========================== */

-- Re-issued with `p_term`, and otherwise as 20261117120000 left it. The term
-- defaults to NULL so a scraper deployed before this migration, which passes
-- three arguments, keeps working: its courses are still recorded, without a
-- term, until the scraper that passes one is deployed.
drop function if exists replace_catalog(jsonb, jsonb, jsonb);

create function replace_catalog(
    p_departments jsonb default null,
    p_courses     jsonb default null,
    p_sections    jsonb default null,
    p_term        int   default null
)
returns void
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
begin
    if p_departments is not null
       and (jsonb_typeof(p_departments) <> 'array' or jsonb_array_length(p_departments) = 0) then
        raise exception 'replace_catalog: p_departments must be a non-empty array';
    end if;
    if p_courses is not null
       and (jsonb_typeof(p_courses) <> 'array' or jsonb_array_length(p_courses) = 0) then
        raise exception 'replace_catalog: p_courses must be a non-empty array';
    end if;
    if p_sections is not null
       and (jsonb_typeof(p_sections) <> 'array' or jsonb_array_length(p_sections) = 0) then
        raise exception 'replace_catalog: p_sections must be a non-empty array';
    end if;

    if p_departments is not null then
        delete from departments where true;
        insert into departments
        select * from jsonb_populate_recordset(null::departments, p_departments);
    end if;

    if p_courses is not null then
        insert into courses
        select * from jsonb_populate_recordset(null::courses, p_courses)
        on conflict (course_code) do update
           set name        = excluded.name,
               min_credits = excluded.min_credits,
               max_credits = excluded.max_credits,
               gen_eds     = excluded.gen_eds,
               conditions  = excluded.conditions,
               description = excluded.description;

        delete from courses c
         where not exists (
             select 1
               from jsonb_populate_recordset(null::courses, p_courses) n
              where n.course_code = c.course_code
         );

        -- Before the snapshot's next replacement can drop them.
        perform record_course_details(p_courses, p_term);
    end if;

    if p_sections is not null then
        delete from sections where true;
        insert into sections
        select * from jsonb_populate_recordset(null::sections, p_sections);
    end if;
end;
$$;

comment on function replace_catalog(jsonb, jsonb, jsonb, int) is
    'Replace departments, courses and sections from a scrape in one transaction, '
    'so readers never see an empty or half-written catalog. Null leaves a table '
    'as it is; an empty array is refused. Courses are also recorded in '
    'course_details under p_term.';

revoke execute on function replace_catalog(jsonb, jsonb, jsonb, int)
    from public, anon, authenticated;
grant execute on function replace_catalog(jsonb, jsonb, jsonb, int)
    to service_role;


/* ================================== seed ================================= */

-- What the snapshot holds now, filed under the term it was scraped for.
insert into course_details
    (course_code, name, min_credits, max_credits, gen_eds, conditions, description, last_term)
select c.course_code, c.name, c.min_credits, c.max_credits, c.gen_eds, c.conditions,
       c.description, (select max(term) from section_instructors)
  from courses c
on conflict (course_code) do nothing;

notify pgrst, 'reload schema';
