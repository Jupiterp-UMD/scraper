-- Credit every co-teacher of a registrar section, not a mangled blend of them.
--
-- The registrar writes a co-taught section as "Van der Weele, Corine; Sukharev,
-- Sergei I.". natural_name() split on the first comma only, so the row was
-- filed under "Corine; Sukharev, Sergei I. Van der Weele": 2,070 grade rows
-- (735 spellings, 2010-2024). The resolver then matched that string to
-- whichever professor it resembled, or created one of 17 records named after
-- it, and wrote 804 aliases of the same shape. Every co-teacher after the first
-- was credited nowhere.
--
-- `grades` keeps one instructor per row: the first listed, in
-- `instructor_name` / `instructor_id`, exactly as before, so nothing that
-- writes grades changes. The others go to `grade_coinstructors`, and are
-- attributed through `instructor_aliases` at read time rather than by a stored
-- id: queue decisions, merges and the backfill all maintain aliases already,
-- so none of them has to learn about this table.
--
-- The per-instructor grade views read `grade_attributions`, which is the union
-- of the two. Course-level views still read `grades` alone and count each
-- section once.


/* ========================= registrar name order ========================= */

-- Every person in a registrar instructor cell, "First Middle Last" order.
-- Mirrors natural_names() in grades/parse.py.
create or replace function registrar_natural_names(raw text)
returns text[]
language sql
immutable
strict
parallel safe
as $$
    select coalesce(array_agg(n order by ord) filter (where n <> ''), '{}')
      from (
          select ord,
                 case when position(',' in p) = 0 then p
                      else btrim(btrim(substr(p, position(',' in p) + 1))
                                 || ' ' || btrim(split_part(p, ',', 1)))
                 end as n
            from unnest(string_to_array(raw, ';')) with ordinality as u(part, ord),
                 lateral (select btrim(part) as p) t
      ) s
$$;

comment on function registrar_natural_names(text) is
    'Every name in a registrar instructor cell ("Last, First; Last, First"), '
    'converted to "First Last" order, in the order listed.';


/* ========================== grade_coinstructors ========================= */

create table if not exists grade_coinstructors (
    term            int      not null,
    course_code     text     not null,
    sec_code        text     not null,
    -- 2 for the second name listed, and so on; 1 is grades.instructor_name.
    position        smallint not null check (position >= 2),
    instructor_name text     not null,
    name_norm       text generated always as (normalize_name(instructor_name)) stored,
    primary key (term, course_code, sec_code, position),
    foreign key (term, course_code, sec_code)
        references grades (term, course_code, sec_code) on delete cascade
);

create index if not exists grade_coinstructors_norm_idx on grade_coinstructors (name_norm);

comment on table grade_coinstructors is
    'Second and later instructors the registrar listed for a section. The first '
    'is grades.instructor_name. Attributed through instructor_aliases by '
    'name_norm; see grade_attributions. Written by replace_grade_coinstructors().';

alter table grade_coinstructors enable row level security;
drop policy if exists grade_coinstructors_public_read on grade_coinstructors;
create policy grade_coinstructors_public_read on grade_coinstructors
    for select using (true);
revoke all on grade_coinstructors from anon, authenticated, service_role;
grant select on grade_coinstructors to anon, authenticated;
grant select, insert, update, delete on grade_coinstructors to service_role;


-- Replace one term's co-instructor rows in a single statement, so no reader
-- sees the term between the delete and the insert. Called by the grade loader
-- after it upserts the term's grade rows.
create or replace function replace_grade_coinstructors(p_term int, p_rows jsonb)
returns bigint
language plpgsql
set search_path = public, extensions, pg_catalog
as $$
declare
    n bigint;
begin
    delete from grade_coinstructors where term = p_term;

    insert into grade_coinstructors (term, course_code, sec_code, position, instructor_name)
    select p_term, r->>'course_code', r->>'sec_code', (r->>'position')::smallint,
           btrim(r->>'instructor_name')
      from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) r
    on conflict (term, course_code, sec_code, position)
    do update set instructor_name = excluded.instructor_name;

    get diagnostics n = row_count;
    return n;
end;
$$;

revoke all on function replace_grade_coinstructors(int, jsonb) from public, anon, authenticated;
grant execute on function replace_grade_coinstructors(int, jsonb) to service_role;


/* =========================== grade_attributions ========================= */

-- One row per (section, instructor credited with it). A co-teacher who is also
-- the primary (the registrar sometimes repeats a name) is counted once.
create or replace view grade_attributions as
select term, course_code, sec_code, instructor_id, min(position)::smallint as position
  from (
      select g.term, g.course_code, g.sec_code, g.instructor_id, 1 as position
        from grades g
       where g.instructor_id is not null
      union all
      select c.term, c.course_code, c.sec_code, a.instructor_id, c.position
        from grade_coinstructors c
        join instructor_aliases a on a.alias_norm = c.name_norm
  ) s
 group by term, course_code, sec_code, instructor_id;

comment on view grade_attributions is
    'Every instructor credited with each grade row: grades.instructor_id, plus '
    'each grade_coinstructors name that has an alias. The per-instructor grade '
    'views aggregate over this.';

revoke all on grade_attributions from anon, authenticated, service_role;
grant select on grade_attributions to service_role;


/* ===================== per-instructor grade views ======================= */

-- As 20260912200959 defined them, reading grade_attributions in place of
-- grades.instructor_id. Nothing else depends on them.
drop view if exists instructor_course_terms;
drop view if exists instructor_term_grades;
drop view if exists course_instructor_grades_all;
drop materialized view if exists instructor_grades;
drop materialized view if exists course_instructor_grades;

create materialized view course_instructor_grades as
select
    g.course_code,
    ga.instructor_id,
    i.name as instructor,
    i.slug as instructor_slug,
    count(*)::int             as section_count,
    count(distinct g.term)::int as term_count,
    min(g.term) as first_term,
    max(g.term) as last_term,
    sum(g.total)::int   as total,
    sum(g.graded)::int  as graded,
    sum(g.a_plus)::int  as a_plus,
    sum(g.a)::int       as a,
    sum(g.a_minus)::int as a_minus,
    sum(g.b_plus)::int  as b_plus,
    sum(g.b)::int       as b,
    sum(g.b_minus)::int as b_minus,
    sum(g.c_plus)::int  as c_plus,
    sum(g.c)::int       as c,
    sum(g.c_minus)::int as c_minus,
    sum(g.d_plus)::int  as d_plus,
    sum(g.d)::int       as d,
    sum(g.d_minus)::int as d_minus,
    sum(g.f)::int       as f,
    sum(g.w)::int       as w,
    sum(g.other)::int   as other,
    umd_gpa(sum(g.a_plus)::int, sum(g.a)::int, sum(g.a_minus)::int,
            sum(g.b_plus)::int, sum(g.b)::int, sum(g.b_minus)::int,
            sum(g.c_plus)::int, sum(g.c)::int, sum(g.c_minus)::int,
            sum(g.d_plus)::int, sum(g.d)::int, sum(g.d_minus)::int,
            sum(g.f)::int) as gpa
from grade_attributions ga
join grades g using (term, course_code, sec_code)
join instructors i on i.id = ga.instructor_id
where true
  and g.instructor_source in ('reported', 'lead', 'testudo')
group by g.course_code, ga.instructor_id, i.name, i.slug;

create view course_instructor_grades_all as
select
    g.course_code,
    ga.instructor_id,
    i.name as instructor,
    i.slug as instructor_slug,
    count(*)::int             as section_count,
    count(distinct g.term)::int as term_count,
    min(g.term) as first_term,
    max(g.term) as last_term,
    sum(g.total)::int   as total,
    sum(g.graded)::int  as graded,
    sum(g.a_plus)::int  as a_plus,
    sum(g.a)::int       as a,
    sum(g.a_minus)::int as a_minus,
    sum(g.b_plus)::int  as b_plus,
    sum(g.b)::int       as b,
    sum(g.b_minus)::int as b_minus,
    sum(g.c_plus)::int  as c_plus,
    sum(g.c)::int       as c,
    sum(g.c_minus)::int as c_minus,
    sum(g.d_plus)::int  as d_plus,
    sum(g.d)::int       as d,
    sum(g.d_minus)::int as d_minus,
    sum(g.f)::int       as f,
    sum(g.w)::int       as w,
    sum(g.other)::int   as other,
    umd_gpa(sum(g.a_plus)::int, sum(g.a)::int, sum(g.a_minus)::int,
            sum(g.b_plus)::int, sum(g.b)::int, sum(g.b_minus)::int,
            sum(g.c_plus)::int, sum(g.c)::int, sum(g.c_minus)::int,
            sum(g.d_plus)::int, sum(g.d)::int, sum(g.d_minus)::int,
            sum(g.f)::int) as gpa
from grade_attributions ga
join grades g using (term, course_code, sec_code)
join instructors i on i.id = ga.instructor_id
where true
group by g.course_code, ga.instructor_id, i.name, i.slug;

create materialized view instructor_grades as
select
    ga.instructor_id,
    i.name as instructor,
    i.slug as instructor_slug,
    count(*)::int                      as section_count,
    count(distinct g.course_code)::int as course_count,
    count(distinct g.term)::int        as term_count,
    min(g.term) as first_term,
    max(g.term) as last_term,
    sum(g.total)::int   as total,
    sum(g.graded)::int  as graded,
    sum(g.a_plus)::int  as a_plus,
    sum(g.a)::int       as a,
    sum(g.a_minus)::int as a_minus,
    sum(g.b_plus)::int  as b_plus,
    sum(g.b)::int       as b,
    sum(g.b_minus)::int as b_minus,
    sum(g.c_plus)::int  as c_plus,
    sum(g.c)::int       as c,
    sum(g.c_minus)::int as c_minus,
    sum(g.d_plus)::int  as d_plus,
    sum(g.d)::int       as d,
    sum(g.d_minus)::int as d_minus,
    sum(g.f)::int       as f,
    sum(g.w)::int       as w,
    sum(g.other)::int   as other,
    umd_gpa(sum(g.a_plus)::int, sum(g.a)::int, sum(g.a_minus)::int,
            sum(g.b_plus)::int, sum(g.b)::int, sum(g.b_minus)::int,
            sum(g.c_plus)::int, sum(g.c)::int, sum(g.c_minus)::int,
            sum(g.d_plus)::int, sum(g.d)::int, sum(g.d_minus)::int,
            sum(g.f)::int) as gpa
from grade_attributions ga
join grades g using (term, course_code, sec_code)
join instructors i on i.id = ga.instructor_id
where true
  and g.instructor_source in ('reported', 'lead', 'testudo')
group by ga.instructor_id, i.name, i.slug;

create view instructor_term_grades as
select
    ga.instructor_id,
    g.term,
    i.name as instructor,
    i.slug as instructor_slug,
    count(*)::int                      as section_count,
    count(distinct g.course_code)::int as course_count,
    sum(g.total)::int   as total,
    sum(g.graded)::int  as graded,
    sum(g.a_plus)::int  as a_plus,
    sum(g.a)::int       as a,
    sum(g.a_minus)::int as a_minus,
    sum(g.b_plus)::int  as b_plus,
    sum(g.b)::int       as b,
    sum(g.b_minus)::int as b_minus,
    sum(g.c_plus)::int  as c_plus,
    sum(g.c)::int       as c,
    sum(g.c_minus)::int as c_minus,
    sum(g.d_plus)::int  as d_plus,
    sum(g.d)::int       as d,
    sum(g.d_minus)::int as d_minus,
    sum(g.f)::int       as f,
    sum(g.w)::int       as w,
    sum(g.other)::int   as other,
    umd_gpa(sum(g.a_plus)::int, sum(g.a)::int, sum(g.a_minus)::int,
            sum(g.b_plus)::int, sum(g.b)::int, sum(g.b_minus)::int,
            sum(g.c_plus)::int, sum(g.c)::int, sum(g.c_minus)::int,
            sum(g.d_plus)::int, sum(g.d)::int, sum(g.d_minus)::int,
            sum(g.f)::int) as gpa
from grade_attributions ga
join grades g using (term, course_code, sec_code)
join instructors i on i.id = ga.instructor_id
where true
  and g.instructor_source in ('reported', 'lead', 'testudo')
group by ga.instructor_id, g.term, i.name, i.slug;

create view instructor_course_terms as
select
    ga.instructor_id,
    g.course_code,
    count(distinct g.term)::int as term_count,
    min(g.term) as first_term,
    max(g.term) as last_term,
    sum(g.graded)::int as graded,
    array_agg(distinct g.term order by g.term desc) as terms
from grade_attributions ga
join grades g using (term, course_code, sec_code)
where true
  and g.instructor_source in ('reported', 'lead', 'testudo')
group by ga.instructor_id, g.course_code;

create unique index course_instructor_grades_key
    on course_instructor_grades (course_code, instructor_id);
create index course_instructor_grades_instructor_idx
    on course_instructor_grades (instructor_id);
create index course_instructor_grades_slug_idx
    on course_instructor_grades (instructor_slug);

create unique index instructor_grades_key
    on instructor_grades (instructor_id);
create index instructor_grades_slug_idx
    on instructor_grades (instructor_slug);
create index instructor_grades_gpa_idx
    on instructor_grades (gpa desc nulls last);

revoke all on course_instructor_grades, course_instructor_grades_all, instructor_grades,
              instructor_term_grades, instructor_course_terms
    from anon, authenticated, service_role;
grant select on course_instructor_grades, course_instructor_grades_all, instructor_grades,
                instructor_term_grades, instructor_course_terms
    to anon, authenticated, service_role;


/* ===================== backfill sees co-instructors ===================== */

-- As 20260912200959 defined it, plus co-instructor names that have no alias
-- yet, so scripts/backfill_instructor_ids.py resolves them too. Resolving
-- writes the alias, which is all a co-instructor needs.
create or replace function unlinked_instructor_names(
    page_limit  int default 1000,
    page_offset int default 0
)
returns table (
    name_norm         text,
    observed          text,
    variants          text[],
    row_count         bigint,
    course_code       text,
    term              int,
    sec_code          text,
    instructor_source text
)
language sql
stable
set search_path = public, extensions, pg_catalog
as $$
    with kept as (
        select g.instructor_name,
               normalize_name(g.instructor_name) as nn,
               g.course_code, g.term, g.sec_code, g.instructor_source
        from grades g
        where g.instructor_name is not null
          and g.instructor_id is null
          and normalize_name(g.instructor_name) is not null
        union all
        select c.instructor_name, c.name_norm,
               c.course_code, c.term, c.sec_code, g.instructor_source
        from grade_coinstructors c
        join grades g using (term, course_code, sec_code)
        where c.name_norm is not null
          and not exists (select 1 from instructor_aliases a where a.alias_norm = c.name_norm)
    ),
    grouped as (
        select nn,
               (array_agg(instructor_name   order by term desc, instructor_name))[1] as observed,
               array_agg(distinct instructor_name)                                   as variants,
               count(*)                                                              as row_count,
               (array_agg(course_code       order by term desc, instructor_name))[1] as course_code,
               (array_agg(term              order by term desc, instructor_name))[1] as term,
               (array_agg(sec_code          order by term desc, instructor_name))[1] as sec_code,
               (array_agg(instructor_source order by term desc, instructor_name))[1] as instructor_source
        from kept
        group by nn
    )
    select name_norm, observed, variants, row_count,
           course_code, term, sec_code, instructor_source
    from (
        select nn as name_norm, observed, variants, row_count,
               course_code, term, sec_code, instructor_source
        from grouped
        where not is_instructor_denylisted(observed)
    ) filtered
    order by name_norm
    limit page_limit offset page_offset
$$;


/* =============================== repair ================================= */

-- Split the existing mangled rows and clean up after them.
--
--     select * from repair_coinstructor_names();       -- dry run
--     select * from repair_coinstructor_names(true);   -- apply
--
-- For every grade row whose instructor_name has a ';' in it:
--   * the raw registrar cell is `instructor` on a reported row; a carried row
--     has none, so it borrows the cell of the reported row it was carried
--     from (same term and course, same mangled name);
--   * instructor_name becomes the first person, instructor_id is cleared, and
--     the others become grade_coinstructors rows.
-- Then every alias spelled with a ';' is deleted, the open queue entries for
-- such names are closed, every name involved is resolved through
-- link_instructor() (as the grade backfill would), primary ids are written,
-- and the records that were named after a mangled string are deleted once
-- nothing points at them. Returns one row per step.
create or replace function repair_coinstructor_names(p_apply boolean default false)
returns table (step text, n bigint)
language plpgsql
set search_path = public, extensions, pg_temp
as $$
declare
    results jsonb := '[]'::jsonb;
    r       record;
    k       bigint;
    new_id  bigint;
begin
    begin
        drop table if exists coin_rows;
        create temp table coin_rows on commit drop as
        select g.term, g.course_code, g.sec_code,
               registrar_natural_names(coalesce(
                   g.instructor,
                   (select x.instructor from grades x
                     where x.instructor_name = g.instructor_name
                       and x.instructor like '%;%'
                       and x.term = g.term and x.course_code = g.course_code
                     limit 1),
                   (select x.instructor from grades x
                     where x.instructor_name = g.instructor_name
                       and x.instructor like '%;%'
                     limit 1))) as names
          from grades g
         where g.instructor_name like '%;%';

        select count(*) into k from coin_rows where cardinality(names) = 0;
        results := results || jsonb_build_object('step', 'rows with no registrar cell to split (left alone)', 'n', k);
        delete from coin_rows where cardinality(names) = 0;

        update grades g
           set instructor_name = c.names[1],
               instructor_id   = null
          from coin_rows c
         where g.term = c.term and g.course_code = c.course_code and g.sec_code = c.sec_code;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'grade rows split', 'n', k);

        insert into grade_coinstructors (term, course_code, sec_code, position, instructor_name)
        select c.term, c.course_code, c.sec_code, u.pos::smallint, u.nm
          from coin_rows c,
               unnest(c.names) with ordinality as u(nm, pos)
         where u.pos >= 2
        on conflict (term, course_code, sec_code, position)
        do update set instructor_name = excluded.instructor_name;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'co-instructor rows written', 'n', k);

        delete from instructor_aliases where alias_raw like '%;%' or alias_norm in
            (select normalize_name(name) from instructors where name like '%;%');
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'mangled aliases deleted', 'n', k);

        update instructor_match_queue
           set resolved_at = now(), resolved_by = 'coinstructor-repair', resolved_to = null
         where observed like '%;%' and resolved_at is null;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'mangled queue entries closed', 'n', k);

        -- Resolve every name involved, most recent term as context.
        k := 0;
        for r in
            select nm, max(term) as term
              from (select c.term, u.nm from coin_rows c, unnest(c.names) as u(nm)) s
             where normalize_name(nm) is not null
             group by nm
        loop
            new_id := link_instructor(r.nm, 'registrar',
                                      jsonb_build_object('term', r.term, 'repair', 'coinstructor'),
                                      true, r.term);
            update grades g
               set instructor_id = new_id
              from coin_rows c
             where new_id is not null
               and g.term = c.term and g.course_code = c.course_code and g.sec_code = c.sec_code
               and g.instructor_name = r.nm
               and g.instructor_id is null;
            k := k + 1;
        end loop;
        results := results || jsonb_build_object('step', 'names resolved', 'n', k);

        select count(*) into k from grades g join coin_rows c using (term, course_code, sec_code)
         where g.instructor_id is null;
        results := results || jsonb_build_object('step', 'split rows whose first name is queued', 'n', k);

        delete from instructors i
         where i.name like '%;%'
           and not exists (select 1 from grades g where g.instructor_id = i.id)
           and not exists (select 1 from reviews v where v.instructor_id = i.id)
           and not exists (select 1 from section_instructors s where s.instructor_id = i.id)
           and not exists (select 1 from instructor_aliases a where a.instructor_id = i.id);
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'mangled instructor records deleted', 'n', k);

        select count(*) into k from instructors where name like '%;%';
        results := results || jsonb_build_object('step', 'mangled instructor records still referenced', 'n', k);

        select count(*) into k from grade_coinstructors c
         where not exists (select 1 from instructor_aliases a where a.alias_norm = c.name_norm);
        results := results || jsonb_build_object('step', 'co-instructor rows not yet credited (queued)', 'n', k);

        if not p_apply then
            raise exception using errcode = 'JPDRY', message = 'dry run';
        end if;

        perform refresh_section_instructor_slugs();
        perform refresh_grade_matviews();
    exception
        when sqlstate 'JPDRY' then
            null;
    end;

    return query select x->>'step', (x->>'n')::bigint from jsonb_array_elements(results) x;
end;
$$;

comment on function repair_coinstructor_names(boolean) is
    'One-off repair for 20261208120000: splits grade rows whose instructor_name '
    'is a mangled co-teacher list. Dry run by default; pass true to apply. '
    'Run as postgres, with a raised statement_timeout.';

revoke all on function repair_coinstructor_names(boolean)
    from public, anon, authenticated, service_role;
revoke all on function registrar_natural_names(text) from anon, authenticated;
