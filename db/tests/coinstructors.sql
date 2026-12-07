-- Co-instructor credit (20261208120000_grade_coinstructors). Every query
-- returns ZERO ROWS when things behave; each row is a failure, naming the
-- case. Runs in a transaction and rolls back.
--
--     supabase db start
--     psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -f db/tests/coinstructors.sql

\set ON_ERROR_STOP on
begin;

-- registrar_natural_names()
select 'registrar_natural_names(' || raw || ') = ' || got::text || ', want ' || want::text as failure
  from (values
          ('Van der Weele, Corine; Sukharev, Sergei I.', array['Corine Van der Weele', 'Sergei I. Sukharev']),
          ('Walsh, Shane Bolles',                        array['Shane Bolles Walsh']),
          ('Koppel',                                     array['Koppel']),
          ('Walsh, Shane;',                              array['Shane Walsh'])) t(raw, want),
       lateral (select registrar_natural_names(t.raw) as got) g
 where got is distinct from want;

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

-- repair_coinstructor_names(): plant the old damage.
insert into instructors (name, slug, is_active) values
    ('Mia; Zzqlee, Carol Zzqmoeller', 'zzq-junk', false),
    ('Mia Zzqmoeller', 'zzq-mia', false);
insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select normalize_name(name), name, id, 'registrar', 1.0 from instructors where slug in ('zzq-junk', 'zzq-mia');

insert into grades (term, course_code, sec_code, instructor, instructor_name, instructor_source, total, a, instructor_id)
select 202301, 'ZZQ200', s, raw, 'Mia; Zzqlee, Carol Zzqmoeller', src, 10, 10,
       (select id from instructors where slug = 'zzq-junk')
  from (values ('0101', 'Zzqmoeller, Mia; Zzqlee, Carol', 'reported'),
               ('0102', null, 'lead')) v(s, raw, src);

insert into instructor_match_queue (observed, source)
values ('Mia; Zzqlee, Carol Zzqmoeller', 'registrar');

-- What blocked the first production dry run: a plain spelling aliased to the
-- junk record, and resolved queue history pointing at it.
insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select 'mia q zzqmoeller', 'Mia Q Zzqmoeller', id, 'registrar', 0.9 from instructors where slug = 'zzq-junk';
insert into grades (term, course_code, sec_code, instructor_name, instructor_source, total, a, instructor_id)
select 202301, 'ZZQ300', '0101', 'Mia Q Zzqmoeller', 'reported', 10, 10, id from instructors where slug = 'zzq-junk';
insert into instructor_match_queue (observed, source, resolved_at, resolved_by, resolved_to)
select 'Mia Q Zzqmoeller', 'registrar', now(), 'backfill', id from instructors where slug = 'zzq-junk';

create temp table dry as select * from repair_coinstructor_names();

select 'dry run changed something' as failure
 where not exists (select 1 from instructors where slug = 'zzq-junk')
    or exists (select 1 from grade_coinstructors where course_code = 'ZZQ200');

select 'dry run should report 2 rows split, got ' || coalesce(n::text, 'none') as failure
  from (select (select n from dry where step = 'grade rows split') as n) t
 where n is distinct from 2;

select * from repair_coinstructor_names(true);

select 'ZZQ200 ' || sec_code || ' not split correctly: ' || coalesce(instructor_name, 'null') as failure
  from grades g
 where g.course_code = 'ZZQ200'
   and (g.instructor_name <> 'Mia Zzqmoeller'
        or g.instructor_id is distinct from (select id from instructors where slug = 'zzq-mia')
        or not exists (select 1 from grade_coinstructors c
                        where c.term = g.term and c.course_code = g.course_code
                          and c.sec_code = g.sec_code and c.position = 2
                          and c.instructor_name = 'Carol Zzqlee'));

select 'Carol Zzqlee should be credited after the repair' as failure
 where not exists (select 1 from grade_attributions ga join instructors i on i.id = ga.instructor_id
                    where ga.course_code = 'ZZQ200' and i.name = 'Carol Zzqlee');

select 'Mia Q Zzqmoeller''s grade row should now belong to a real record' as failure
 where (select i.name from grades g join instructors i on i.id = g.instructor_id
         where g.course_code = 'ZZQ300') is distinct from 'Mia Zzqmoeller';

select 'the mangled record, alias and queue entry should be gone' as failure
 where exists (select 1 from instructors where slug = 'zzq-junk')
    or exists (select 1 from instructor_aliases where alias_raw like '%;%')
    or exists (select 1 from instructor_match_queue where observed like '%;%' and resolved_at is null);

rollback;
