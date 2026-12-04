-- Behaviour of swap_section_instructors(p_term), replace_previous_term_courses()
-- and merge_instructors() over previous_term_courses, after
-- 20261203130000_previous_term_courses. Every query returns ZERO ROWS when the
-- functions behave; each row is a failure, naming the case.
--
-- Runs inside a transaction and rolls back, so it is safe against any
-- database, but it is meant for a local one:
--
--     supabase db start
--     psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -f db/tests/previous_term_courses.sql

\set ON_ERROR_STOP on
begin;

-- The swap reads the whole live table, so start from an empty one.
delete from section_instructors where true;
delete from previous_term_courses where true;

insert into instructors (name, slug) values
    ('Ada Zzqprevterm',   'zzq-prev-ada'),
    ('Alan Zzqprevterm',  'zzq-prev-alan'),
    ('Grace Zzqprevterm', 'zzq-prev-grace');

create function pg_temp.id(p_slug text) returns bigint language sql as $$
    select id from instructors where slug = p_slug
$$;

-- Stage one section per fixture instructor in `course`, then swap.
create function pg_temp.scrape(course text, p_term int) returns void language plpgsql as $$
begin
    insert into section_instructors_staging (course_code, sec_code, instructor_id)
    select course, '0101', id from instructors where slug like 'zzq-prev-%';
    if p_term is null then
        perform swap_section_instructors();
    else
        perform swap_section_instructors(p_term);
    end if;
end $$;

create function pg_temp.stored() returns int[] language sql as $$
    select coalesce(array_agg(distinct term order by term), '{}') from previous_term_courses
$$;

create temp table failures (failure text);
create function pg_temp.expect(label text, want int[]) returns void language plpgsql as $$
begin
    if pg_temp.stored() is distinct from want then
        insert into failures values (label || ': expected ' || want::text || ', got ' || pg_temp.stored()::text);
    end if;
end $$;

-- A caller that passes no term records none and carries nothing.
select pg_temp.scrape('ZZQA100', null);
select pg_temp.expect('no-term swap', '{}');
insert into failures
select 'no-term swap should leave live term NULL' where exists (select 1 from section_instructors where term is not null);

-- The first termed swap after NULL live rows has nothing it can file.
select pg_temp.scrape('ZZQB100', 202601);
select pg_temp.expect('first termed swap', '{}');

-- Same term again: nothing moves.
select pg_temp.scrape('ZZQB100', 202601);
select pg_temp.expect('same term again', '{}');

-- Forward, forward, forward: the outgoing term is filed, two are kept.
select pg_temp.scrape('ZZQC100', 202605);
select pg_temp.expect('-> 202605', '{202601}');
select pg_temp.scrape('ZZQD100', 202608);
select pg_temp.expect('-> 202608', '{202601,202605}');
select pg_temp.scrape('ZZQE100', 202701);
select pg_temp.expect('-> 202701 trims the oldest', '{202605,202608}');

-- The filed rows are the outgoing term's courses, under that term.
insert into failures
select 'filed 202608 should be ZZQD100 for all three, got ' || count(*)
  from previous_term_courses where term = 202608 and course_code = 'ZZQD100'
having count(*) <> 3;

-- A hand-run of an older term leaves the stored terms alone. Trimming against
-- it used to delete every term after it, including the one in session.
select pg_temp.scrape('ZZQF100', 202605);
select pg_temp.expect('hand-run of the oldest stored term', '{202605,202608}');
-- ...and the next scheduled run moves forward again without losing anything.
select pg_temp.scrape('ZZQG100', 202701);
select pg_temp.expect('scheduled run after the hand-run', '{202605,202608}');
insert into failures
select 'live rows should be 202701 again' where exists (select 1 from section_instructors where term is distinct from 202701);

-- The view unions live and previous rows, by slug.
insert into failures
select 'instructor_recent_courses should list three terms for zzq-prev-ada, got ' || count(distinct term)
  from instructor_recent_courses where instructor_slug = 'zzq-prev-ada'
having count(distinct term) <> 3;

-- An empty staging table is still refused.
do $$
begin
    perform swap_section_instructors(202701);
    insert into failures values ('empty staging table was swapped');
exception when raise_exception then null;
end $$;

-- replace_previous_term_courses(): replaces one term atomically, and refuses
-- terms the review API would not accept or that are not before the live one.
select replace_previous_term_courses(
    202608,
    jsonb_build_array(jsonb_build_object('instructor_id', pg_temp.id('zzq-prev-ada'), 'course_code', 'ZZQH100')));
insert into failures
select 'replace should leave exactly one 202608 row, got ' || count(*)
  from previous_term_courses where term = 202608 having count(*) <> 1;

do $$
declare
    bad int;
    one jsonb := jsonb_build_array(jsonb_build_object('instructor_id', 1, 'course_code', 'X'));
begin
    foreach bad in array array[202605, 202612, 202701, 202708] loop
        begin
            perform replace_previous_term_courses(bad, one);
            insert into failures values ('replace_previous_term_courses accepted ' || bad);
        exception when raise_exception then null;
        end;
    end loop;
    begin
        perform replace_previous_term_courses(202601, '[]'::jsonb);
        insert into failures values ('replace_previous_term_courses accepted no rows');
    exception when raise_exception then null;
    end;
end $$;

-- merge_instructors() carries a merged-away record's rows to the survivor
-- instead of letting the cascade drop them.
insert into previous_term_courses values (202605, pg_temp.id('zzq-prev-grace'), 'ZZQONLYGRACE');
select merge_instructors(pg_temp.id('zzq-prev-ada'), array[pg_temp.id('zzq-prev-grace')], 'test');
insert into failures
select 'merge should move ZZQONLYGRACE to the survivor'
 where not exists (select 1 from previous_term_courses
                    where course_code = 'ZZQONLYGRACE' and instructor_id = pg_temp.id('zzq-prev-ada'));

-- Privileges: anon reads the view and the table, writes neither, calls neither function.
set local role anon;
select count(*) from instructor_recent_courses;
select count(*) from previous_term_courses;
reset role;
do $$
begin
    set local role anon;
    begin
        insert into previous_term_courses values (202601, 1, 'X');
        reset role;
        insert into failures values ('anon could write previous_term_courses');
    exception when insufficient_privilege then reset role;
    end;
    set local role anon;
    begin
        perform swap_section_instructors(202701);
        reset role;
        insert into failures values ('anon could call swap_section_instructors');
    exception when insufficient_privilege then reset role;
    end;
    set local role anon;
    begin
        perform replace_previous_term_courses(202601, '[]'::jsonb);
        reset role;
        insert into failures values ('anon could call replace_previous_term_courses');
    exception when insufficient_privilege then reset role;
    end;
end $$;

select failure from failures;

rollback;
