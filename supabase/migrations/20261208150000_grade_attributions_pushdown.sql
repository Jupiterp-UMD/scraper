-- grade_attributions carries each credited instructor's name and slug, and
-- the two per-request views the API reads take them from it.
--
-- 20261208140000 dropped the GROUP BY, but a filter on instructors.slug still
-- reached grade_attributions only through a join, and Postgres does not push
-- a join condition into a UNION ALL whose branches have joins or WHERE
-- clauses: every request hashed all ~208k grade rows (about 600ms in
-- production). A filter on a column of the union itself is pushed into each
-- branch, so `instructor_slug = ...` or `instructor = ...` now reaches the
-- index on instructors and then grades (under 3ms in production).

create or replace view grade_attributions as
select g.term, g.course_code, g.sec_code, g.instructor_id, 1::smallint as position,
       i.name as instructor, i.slug as instructor_slug
  from grades g
  join instructors i on i.id = g.instructor_id
union all
select c.term, c.course_code, c.sec_code, a.instructor_id, c.position::smallint,
       i.name, i.slug
  from grade_coinstructors c
  join instructor_aliases a on a.alias_norm = c.name_norm
  join instructors i on i.id = a.instructor_id
  join grades p on p.term = c.term and p.course_code = c.course_code and p.sec_code = c.sec_code
 where p.instructor_id is distinct from a.instructor_id
   and not exists (select 1 from grade_coinstructors c2
                     join instructor_aliases a2 on a2.alias_norm = c2.name_norm
                    where c2.term = c.term and c2.course_code = c.course_code
                      and c2.sec_code = c.sec_code and c2.position < c.position
                      and a2.instructor_id = a.instructor_id);

create or replace view course_instructor_grades_all as
select
    g.course_code,
    ga.instructor_id,
    ga.instructor,
    ga.instructor_slug,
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
where true
group by g.course_code, ga.instructor_id, ga.instructor, ga.instructor_slug;

create or replace view instructor_term_grades as
select
    ga.instructor_id,
    g.term,
    ga.instructor,
    ga.instructor_slug,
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
where true
  and g.instructor_source in ('reported', 'lead', 'testudo')
group by ga.instructor_id, g.term, ga.instructor, ga.instructor_slug;
