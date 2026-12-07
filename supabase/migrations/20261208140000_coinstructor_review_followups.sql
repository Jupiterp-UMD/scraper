-- Follow-ups from the review of 20261207120000 .. 20261208130000.
--
-- 1. resolve_instructor() step 3: one spelled-out name of a candidate that is
--    equivalent to the observed first name no longer outweighs another that is
--    not. "sam" sits in both the samantha and samuel nickname groups, so
--    Samantha Lee's "sam lee" alias linked "Samuel Lee" to her.
-- 2. Names with a ";" in them are denylisted: they are several registrar
--    names run together, and must never become an instructor record again.
-- 3. grade_attributions without a GROUP BY, so a filter on one instructor or
--    one course reaches the indexes instead of aggregating every grade row on
--    each API request (about 400ms, growing with every term).
-- 4. The grade matviews go stale when co-instructor rows or the aliases that
--    credit them change, not only when grades and instructors do.
-- 5. The one-off repairs are dropped. Both have been applied in production;
--    kept, they would go out of date as the resolver changes, and
--    repair_coinstructor_names() blanked instructor_name on rows whose
--    registrar cell was empty (restored by hand on 2026-12-07).


/* ======================= 1. resolve_instructor() ======================== */

create or replace function resolve_instructor(observed text)
returns table (instructor_id bigint, confidence real, method text, candidates bigint[])
language plpgsql
stable
set search_path = public, extensions, pg_catalog
as $$
declare
    norm       text := normalize_name(observed);
    surname    text;
    given      text;
    initial    text;
    matches    bigint[];
    equivalent boolean;
begin
    if norm is null or is_instructor_denylisted(observed) then
        return;
    end if;

    -- 1. Exact alias hit.
    select array_agg(a.instructor_id)
      into matches
      from instructor_aliases a
     where a.alias_norm = norm;

    if array_length(matches, 1) = 1 then
        return query select matches[1], 1.0::real, 'exact'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        return query select null::bigint, null::real, 'ambiguous_alias'::text, matches;
        return;
    end if;

    surname := name_surname(norm);

    -- 2. First + last, middles dropped, within this surname.
    select array_agg(distinct id)
      into matches
      from (
          select i.id
            from instructors i
           where i.name_norm is not null
             and name_surname(i.name_norm) = surname
             and name_first_last(i.name_norm) = name_first_last(norm)
           union
          select a.instructor_id
            from instructor_aliases a
           where name_surname(a.alias_norm) = surname
             and name_first_last(a.alias_norm) = name_first_last(norm)
      ) s;

    if array_length(matches, 1) = 1 then
        return query select matches[1], 0.9::real, 'first_last'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        return query select null::bigint, null::real, 'ambiguous_first_last'::text, matches;
        return;
    end if;

    -- 3. First initial + last, among candidates whose first name is not
    --    plainly another name (first_names_compatible). One candidate is
    --    linked only if a spelling of theirs is equivalent to this first name
    --    (first_names_equivalent): an initial, or a known nickname. Otherwise
    --    it is a question for a person: "kimi" is not "kelly", and "jian" is
    --    not "jia" however many letters they share.
    given   := name_first(norm);
    initial := left(given, 1);

    select array_agg(distinct s.id)
      into matches
      from (
          select i.id, name_first(i.name_norm) as first
            from instructors i
           where i.name_norm is not null
             and name_surname(i.name_norm) = surname
             and left(name_first(i.name_norm), 1) = initial
             and first_names_compatible(name_first(i.name_norm), given)
           union
          select a.instructor_id, name_first(a.alias_norm)
            from instructor_aliases a
           where name_surname(a.alias_norm) = surname
             and left(name_first(a.alias_norm), 1) = initial
             and first_names_compatible(name_first(a.alias_norm), given)
      ) s;

    -- An initial on the observed side is what this step is for. On the
    -- candidate's side, every spelled-out first name ever seen for them --
    -- display name and all aliases, compatible or not -- must be equivalent
    -- to this one. One that is not means a different person: Richard Bell's
    -- "r bell" alias cannot vouch for "rebecca", and Samantha Lee's "sam lee"
    -- alias cannot vouch for "samuel" just because "sam" is his nickname too.
    -- A candidate never seen spelled out is linked on the initial alone.
    if array_length(matches, 1) = 1 then
        select coalesce(bool_and(first_names_equivalent(f, given)), true)
          into equivalent
          from (select name_first(i.name_norm) as f from instructors i
                 where i.id = matches[1] and i.name_norm is not null
                union
                select name_first(a.alias_norm) from instructor_aliases a
                 where a.instructor_id = matches[1]) n
         where length(f) > 1;
        equivalent := length(given) = 1 or equivalent;
    end if;

    if array_length(matches, 1) = 1 and equivalent then
        return query select matches[1], 0.7::real, 'first_initial'::text, matches;
        return;
    elsif array_length(matches, 1) = 1 then
        return query select null::bigint, null::real, 'first_name_mismatch'::text, matches;
        return;
    elsif array_length(matches, 1) > 1 then
        return query select null::bigint, null::real, 'ambiguous_initial'::text, matches;
        return;
    end if;

    -- 4. Trigram similarity, to catch typos and transliteration differences
    --    only. Still confined to an exact surname match.
    return query
    with scored as (
        select i.id,
               similarity(i.name_norm, norm) as sim
          from instructors i
         where i.name_norm is not null
           and name_surname(i.name_norm) = surname
           and similarity(i.name_norm, norm) >= 0.85
    )
    select s.id, s.sim::real, 'trigram'::text, array_agg(s.id) over ()
      from scored s
     order by s.sim desc
     limit 1;
end;
$$;


/* ======================== 2. ";" is denylisted ========================== */

create or replace function is_instructor_denylisted(raw text)
returns boolean
language sql
immutable
parallel safe
set search_path = public, extensions, pg_catalog
as $$
    select normalize_name(raw) is null
        or raw like '%;%'
        or normalize_name(raw) in (
            'tba', 'tbd', 'staff', 'instructor', 'instructor tba',
            'instructor tbd', 'instructor staff', 'no instructor',
            'unknown', 'not assigned', 'to be announced', 'to be determined'
        )
$$;


/* ========================= 3. grade_attributions ======================== */

-- Same rows as before: one per (section, instructor credited). The primary is
-- position 1; a co-instructor leg drops a person already credited by the
-- primary or by an earlier co-instructor position, which is what the GROUP BY
-- did.
create or replace view grade_attributions as
select g.term, g.course_code, g.sec_code, g.instructor_id, 1::smallint as position
  from grades g
 where g.instructor_id is not null
union all
select c.term, c.course_code, c.sec_code, a.instructor_id, c.position::smallint
  from grade_coinstructors c
  join instructor_aliases a on a.alias_norm = c.name_norm
 where not exists (select 1 from grades g
                    where g.term = c.term and g.course_code = c.course_code
                      and g.sec_code = c.sec_code and g.instructor_id = a.instructor_id)
   and not exists (select 1 from grade_coinstructors c2
                     join instructor_aliases a2 on a2.alias_norm = c2.name_norm
                    where c2.term = c.term and c2.course_code = c.course_code
                      and c2.sec_code = c.sec_code and c2.position < c.position
                      and a2.instructor_id = a.instructor_id);


/* ======================= 4. matview staleness =========================== */

create trigger grade_coinstructors_mark_matviews_stale
    after insert or update or delete on grade_coinstructors
    for each statement execute function mark_grade_matviews_stale();

-- Row-level, and only for aliases a co-instructor row actually reads: the
-- scrape writes aliases every 30 minutes, and almost none of them do.
create function mark_grade_matviews_stale_for_alias()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
    if (tg_op <> 'INSERT' and exists (select 1 from grade_coinstructors where name_norm = old.alias_norm))
       or (tg_op <> 'DELETE' and exists (select 1 from grade_coinstructors where name_norm = new.alias_norm)) then
        update grade_matview_state
           set generation = generation + 1,
               changed_at = now()
         where id;
    end if;
    return null;
end;
$$;

revoke all on function mark_grade_matviews_stale_for_alias() from public, anon, authenticated;

create trigger instructor_aliases_mark_matviews_stale
    after insert or delete or update of instructor_id, alias_norm on instructor_aliases
    for each row execute function mark_grade_matviews_stale_for_alias();


/* ======================== 5. one-off repairs ============================ */

drop function if exists repair_first_name_aliases(boolean);
drop function if exists repair_coinstructor_names(boolean);
drop function if exists registrar_natural_names(text);

revoke all on function first_names_compatible(text, text) from public, anon, authenticated;
grant execute on function first_names_compatible(text, text) to service_role;
