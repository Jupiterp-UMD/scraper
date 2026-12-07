-- Follow-up to 20261207120000_first_name_mismatch.
--
-- Its dry run in production still linked "Rebecca Elizabeth Bell" to Richard
-- Bell. Richard also carries the alias "R Bell", and first_names_equivalent()
-- treats any one-letter name as equivalent, so his initial vouched for every
-- R- name. An initial is evidence only on the observed side ("r bell" may be
-- Richard). On the candidate's side it says nothing about a spelled-out name,
-- unless no spelled-out name of theirs has ever been seen.
--
-- resolve_instructor() as 20261207120000 defined it, with that one change in
-- step 3.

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
    spelled    boolean;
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

    select array_agg(distinct s.id),
           bool_or(length(s.first) > 1 and first_names_equivalent(s.first, given))
      into matches, equivalent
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

    -- An initial on the observed side is what this step is for. One on the
    -- candidate's side only counts when that is all we have ever seen of
    -- them; otherwise their spelled-out names decide.
    -- "Spelled out" looks at every name of theirs, not just the compatible
    -- ones above: Richard Bell's own name is no candidate for "rebecca", which
    -- is exactly why his "r bell" alias must not stand in for him.
    if array_length(matches, 1) = 1 then
        select exists (select 1 from instructors i
                        where i.id = matches[1] and length(name_first(i.name_norm)) > 1)
            or exists (select 1 from instructor_aliases a
                        where a.instructor_id = matches[1] and length(name_first(a.alias_norm)) > 1)
          into spelled;
    end if;

    equivalent := length(given) = 1 or coalesce(equivalent, false) or not coalesce(spelled, true);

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
