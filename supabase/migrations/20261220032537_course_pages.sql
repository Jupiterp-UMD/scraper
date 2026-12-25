-- Course pages: who taught a course in which term, how each of them is rated
-- in it, and reviews readable by course rather than only by professor.
--
-- Everything here is additive. Two new views, two indexes, and one column
-- appended to `public_reviews`; nothing that exists today changes what it
-- returns.

/* ======================= who taught it, term by term ====================== */

-- One row per (course, term, instructor).
--
-- Two sources, because no one table knows every term:
--
--   * grade history, through `grade_attributions`, which is where
--     co-instructors are resolved. These rows carry the instructor's own GPA in
--     that course that term.
--   * `section_instructors` and `previous_term_courses`, for the term being
--     registered for and the one in session. Neither has grades yet, so `graded`
--     and `gpa` are null there.
--
-- The second source is dropped for any (course, term) that already has grade
-- rows, so a term does not list its instructors twice in the weeks after a
-- grade file is loaded and before the next scrape rolls `previous_term_courses`
-- forward.
--
-- A plain view, not a matview: every reader filters by `course_code`, the
-- filter reaches both branches, and `grades_course_idx` answers the first.
create view course_term_instructors as
select
    x.course_code,
    x.term,
    i.id   as instructor_id,
    i.slug as instructor_slug,
    i.name as instructor,
    x.section_count,
    x.graded,
    x.gpa
from (
    select
        g.course_code,
        g.term,
        ga.instructor_id,
        count(*)::int        as section_count,
        sum(g.graded)::int   as graded,
        umd_gpa(sum(g.a_plus)::int, sum(g.a)::int, sum(g.a_minus)::int,
                sum(g.b_plus)::int, sum(g.b)::int, sum(g.b_minus)::int,
                sum(g.c_plus)::int, sum(g.c)::int, sum(g.c_minus)::int,
                sum(g.d_plus)::int, sum(g.d)::int, sum(g.d_minus)::int,
                sum(g.f)::int) as gpa
    from grade_attributions ga
    join grades g using (term, course_code, sec_code)
    -- The same tiers the instructor summaries count. `course` attributions are
    -- carried across lecture groups and are sometimes wrong.
    where g.instructor_source in ('reported', 'lead', 'testudo')
    group by g.course_code, g.term, ga.instructor_id

    union all

    select
        c.course_code,
        c.term,
        c.instructor_id,
        null::int     as section_count,
        null::int     as graded,
        null::numeric as gpa
    from (
        select course_code, term, instructor_id from section_instructors
        where term is not null
        union
        select course_code, term, instructor_id from previous_term_courses
    ) c
    where not exists (
        select 1 from grades g
        where g.course_code = c.course_code and g.term = c.term
    )
) x
join instructors i on i.id = x.instructor_id;

comment on view course_term_instructors is
    'One row per (course, term, instructor): grade history, plus the scraped '
    'term and the one before it, which have no grades yet. graded and gpa are '
    'the instructor''s own in that course that term, null where no grades exist.';


/* ===================== how each of them is rated in it ==================== */

create index planetterp_reviews_course_idx on planetterp_reviews (course_code);
create index reviews_course_approved_idx on reviews (course_code) where status = 'approved';

-- One row per (course, instructor) with at least one review naming the course.
--
-- `rating` is the plain mean of those reviews, Jupiterp's and PlanetTerp's
-- together. It is deliberately not the recency-weighted model behind
-- `instructors.display_rating`: split by course, most professors have a
-- handful of reviews, and a weighted mean of four is not more honest than a
-- mean of four with the count beside it.
--
-- The instructor's overall rating rides along so a reader can fall back to it
-- for a professor nobody has reviewed in this course.
create view course_instructor_ratings as
select
    r.course_code,
    i.id   as instructor_id,
    i.slug as instructor_slug,
    i.name as instructor,
    round(avg(r.rating), 2)                                  as rating,
    count(*)::int                                            as review_count,
    (count(*) filter (where r.source = 'jupiterp'))::int     as jupiterp_review_count,
    max(r.submitted_at)                                      as last_review_at,
    i.display_rating                                         as overall_rating,
    (coalesce(i.jupiterp_review_count, 0)
        + coalesce(i.pt_review_count, 0))::int               as overall_review_count,
    i.is_active
from public_reviews r
join instructors i on i.id = r.instructor_id
where r.course_code is not null
group by r.course_code, i.id, i.slug, i.name, i.display_rating,
         i.jupiterp_review_count, i.pt_review_count, i.is_active;

comment on view course_instructor_ratings is
    'Per (course, instructor): the mean of every published review naming that '
    'course, with its count, beside the instructor''s overall rating. Built on '
    'public_reviews, so it can only ever see approved reviews.';


/* ========================= reviews, read by course ======================== */

-- `instructor_name` appended, so a list of a course's reviews can say who each
-- one is about without a second request per row. Appended rather than placed
-- beside the slug because `create or replace view` only allows new columns at
-- the end, and replacing keeps the view's grants as they are.
create or replace view public_reviews as
select
    r.id,
    r.instructor_id,
    i.slug as instructor_slug,
    r.course_code,
    r.term,
    r.rating,
    r.expected_grade,
    r.title,
    r.body,
    r.submitted_at,
    r.edited_at,
    'jupiterp'::text as source,
    i.name as instructor_name
from reviews r
join instructors i on i.id = r.instructor_id
where r.status = 'approved'
union all
select
    p.id,
    i.id as instructor_id,
    i.slug as instructor_slug,
    p.course_code,
    null::int as term,
    p.rating,
    p.expected_grade,
    null::text as title,
    p.body,
    p.created_at as submitted_at,
    null::timestamptz as edited_at,
    'planetterp'::text as source,
    i.name as instructor_name
from planetterp_reviews p
join instructors i on i.pt_slug = p.pt_slug;


/* ================================= grants ================================= */

-- A fresh object starts with no grants; see the grants section of
-- 20260912200959.
revoke all on course_term_instructors, course_instructor_ratings
    from anon, authenticated, service_role;
grant select on course_term_instructors, course_instructor_ratings
    to anon, authenticated, service_role;
