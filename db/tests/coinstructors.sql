-- Co-instructor credit (20261208120000_grade_coinstructors, 20261208140000). Every query
-- returns ZERO ROWS when things behave; each row is a failure, naming the
-- case. Runs in a transaction and rolls back.
--
--     supabase db start
--     psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -f db/tests/coinstructors.sql

\set ON_ERROR_STOP on
begin;

-- Fixtures: two teachers, one section co-taught, one taught alone.
insert into instructors (name, slug, is_active) values
    ('Corine Zzqweele', 'zzq-corine', false),
    ('Sergei Zzqsukharev', 'zzq-sergei', false);
insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select normalize_name(name), name, id, 'manual', 1.0 from instructors where slug like 'zzq-%';

insert into grades (term, course_code, sec_code, instructor, instructor_name, instructor_source, total, a, instructor_id)
select 202401, 'ZZQ170', s, raw, nm, 'reported', 10, 10, (select id from instructors where slug = 'zzq-corine')
  from (values ('0101', 'Zzqweele, Corine; Zzqsukharev, Sergei', 'Corine Zzqweele'),
               ('0201', 'Zzqweele, Corine', 'Corine Zzqweele')) v(s, raw, nm);

select replace_grade_coinstructors(202401, '[
    {"course_code": "ZZQ170", "sec_code": "0101", "position": 2, "instructor_name": "Sergei Zzqsukharev"},
    {"course_code": "ZZQ170", "sec_code": "0201", "position": 2, "instructor_name": "Corine Zzqweele"}
]'::jsonb);

-- The co-teacher gets the co-taught section; the primary is not counted twice
-- for a section that lists them twice.
select 'expected ' || want || ' ZZQ170 sections for ' || slug || ', got ' || coalesce(got::text, 'none') as failure
  from (values ('zzq-corine', 2), ('zzq-sergei', 1)) t(slug, want)
  left join lateral (select count(*) as got from grade_attributions c
                       join instructors i on i.id = c.instructor_id
                      where i.slug = t.slug and c.course_code = 'ZZQ170') x on true
 where got is distinct from want;

select 'instructor_course_terms should list ZZQ170 for Sergei' as failure
 where not exists (select 1 from instructor_course_terms c join instructors i on i.id = c.instructor_id
                    where i.slug = 'zzq-sergei' and c.course_code = 'ZZQ170');

-- What the API asks: one professor's terms by slug, which now filters
-- grade_attributions directly.
select 'instructor_term_grades by slug should give Sergei 1 section' as failure
 where (select section_count from instructor_term_grades where instructor_slug = 'zzq-sergei') is distinct from 1
    or (select count(*) from course_instructor_grades_all
         where course_code = 'ZZQ170' and instructor = 'Sergei Zzqsukharev') <> 1;

select refresh_grade_matviews();

select 'instructor_grades should credit Sergei with 1 section' as failure
 where (select section_count from instructor_grades g join instructors i on i.id = g.instructor_id
         where i.slug = 'zzq-sergei') is distinct from 1;

select 'course_grades must count the co-taught section once' as failure
 where (select section_count from course_grades where course_code = 'ZZQ170') is distinct from 2;

-- A co-teacher with no alias is invisible until resolved, and the backfill
-- is told about them.
select replace_grade_coinstructors(202401, '[
    {"course_code": "ZZQ170", "sec_code": "0101", "position": 2, "instructor_name": "Hana Zzqnewname"}
]'::jsonb);

select 'replace_grade_coinstructors should have replaced the term' as failure
 where (select count(*) from grade_coinstructors where course_code = 'ZZQ170') <> 1;

select 'Hana Zzqnewname should be offered to the backfill' as failure
 where not exists (select 1 from unlinked_instructor_names(100000, 0) where name_norm = 'hana zzqnewname');

-- Someone listed at two co-instructor positions is still credited once.
select replace_grade_coinstructors(202401, '[
    {"course_code": "ZZQ170", "sec_code": "0101", "position": 2, "instructor_name": "Sergei Zzqsukharev"},
    {"course_code": "ZZQ170", "sec_code": "0101", "position": 3, "instructor_name": "Sergei Zzqsukharev"}
]'::jsonb);

select 'Sergei listed twice should be credited once, at position 2' as failure
 where (select array_agg(position) from grade_attributions ga join instructors i on i.id = ga.instructor_id
         where i.slug = 'zzq-sergei' and ga.course_code = 'ZZQ170') is distinct from array[2::smallint];

-- The matviews go stale when co-instructor rows change...
select refresh_grade_matviews();
create temp table gen as select generation from grade_matview_state;

select replace_grade_coinstructors(202401, '[
    {"course_code": "ZZQ170", "sec_code": "0101", "position": 2, "instructor_name": "Hana Zzqnewname"}
]'::jsonb);

select 'writing grade_coinstructors should mark the grade matviews stale' as failure
 where (select generation from grade_matview_state) = (select generation from gen);

-- ...and when an alias that credits one appears, but not for any other alias.
select refresh_grade_matviews();
truncate gen; insert into gen select generation from grade_matview_state;

insert into instructors (name, slug, is_active) values ('Otto Zzqunrelated', 'zzq-otto', false);
insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select 'otto zzqunrelated', 'Otto Zzqunrelated', id, 'testudo', 1.0 from instructors where slug = 'zzq-otto';

select 'an alias no co-instructor reads should not mark the matviews stale' as failure
 where (select generation from grade_matview_state) <> (select generation from gen);

insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select 'hana zzqnewname', 'Hana Zzqnewname', id, 'testudo', 1.0 from instructors where slug = 'zzq-otto';

select 'linking a co-instructor name should mark the matviews stale' as failure
 where (select generation from grade_matview_state) = (select generation from gen);

rollback;
