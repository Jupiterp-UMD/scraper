-- Grade distributions per course, per instructor, per term.
--
-- The summaries so far each drop one of the three: `course_term_grades` has no
-- instructor, `course_instructor_grades` no term, `instructor_term_grades` no
-- course. So a page could say how a professor grades in a course, or how the
-- course's grades have moved, but not how that professor graded it last year,
-- and not who else taught it in the same years. `course_term_instructors` has
-- the three keys, with a GPA and a head count and no letter grades.
--
-- This is the missing grouping, built exactly as `course_instructor_grades` is
-- with `term` added to the key: the same join through `grade_attributions`,
-- where co-instructors are resolved, and the same attribution tiers. Its rows
-- for a (course, instructor) therefore sum to that view's row.
--
-- A plain view, like `instructor_term_grades`. It is only useful narrowed to a
-- course or an instructor, the API refuses it otherwise, and narrowed it reads
-- a few hundred grade rows through `grades_course_idx`.
create view course_instructor_term_grades as
select
    g.course_code,
    g.term,
    ga.instructor_id,
    i.name as instructor,
    i.slug as instructor_slug,
    count(*)::int       as section_count,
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
where g.instructor_source in ('reported', 'lead', 'testudo')
group by g.course_code, g.term, ga.instructor_id, i.name, i.slug;

comment on view course_instructor_term_grades is
    'One row per (course, instructor, term): letter-grade counts and GPA. '
    'course_instructor_grades with term added to the key. Read it narrowed to '
    'a course or an instructor.';

revoke all on course_instructor_term_grades from anon, authenticated, service_role;
grant select on course_instructor_term_grades to anon, authenticated, service_role;

notify pgrst, 'reload schema';
