-- repair_coinstructor_names() as 20261208120000 defined it, extended to
-- everything that points at a record named after a mangled co-teacher string.
--
-- Its production dry run failed: queue entries resolved to those records
-- still referenced them. And not only by mangled spellings: the resolver had
-- also matched plain names to them ("Douglas T. Parker" to "Douglas T.;
-- Lipton, Douglas W. Parker"), through aliases with no ';' in them. So for
-- every such record this now also detaches its grade rows, deletes all its
-- aliases, re-resolves each of those names, and clears `resolved_to` on
-- queue history that named it, before deleting it.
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
        drop table if exists junk;
        create temp table junk on commit drop as
        select id from instructors where name like '%;%';

        select count(*) into k from junk;
        results := results || jsonb_build_object('step', 'records named after a mangled string', 'n', k);

        -- Rows whose name is a mangled list, with the registrar cell to split.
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

        -- Every row to re-resolve: the split ones, and any row a junk record holds.
        drop table if exists affected;
        create temp table affected on commit drop as
        select term, course_code, sec_code from coin_rows
        union
        select g.term, g.course_code, g.sec_code from grades g join junk j on j.id = g.instructor_id;

        update grades g
           set instructor_name = c.names[1]
          from coin_rows c
         where g.term = c.term and g.course_code = c.course_code and g.sec_code = c.sec_code;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'grade rows split', 'n', k);

        update grades g
           set instructor_id = null
          from affected a
         where g.term = a.term and g.course_code = a.course_code and g.sec_code = a.sec_code;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'grade rows detached for re-resolution', 'n', k);

        insert into grade_coinstructors (term, course_code, sec_code, position, instructor_name)
        select c.term, c.course_code, c.sec_code, u.pos::smallint, u.nm
          from coin_rows c,
               unnest(c.names) with ordinality as u(nm, pos)
         where u.pos >= 2
        on conflict (term, course_code, sec_code, position)
        do update set instructor_name = excluded.instructor_name;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'co-instructor rows written', 'n', k);

        -- Names to resolve: everyone in a split cell, every detached row's
        -- name, and every plain spelling that was an alias of a junk record.
        drop table if exists to_resolve;
        create temp table to_resolve on commit drop as
        select nm, max(term) as term from (
            select c.term, u.nm from coin_rows c, unnest(c.names) as u(nm)
            union all
            select g.term, g.instructor_name from grades g join affected a using (term, course_code, sec_code)
            union all
            select null::int, a.alias_raw from instructor_aliases a join junk j on j.id = a.instructor_id
        ) s
        where nm is not null and nm not like '%;%' and normalize_name(nm) is not null
        group by nm;

        delete from instructor_aliases a
         where a.alias_raw like '%;%'
            or a.instructor_id in (select id from junk);
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'aliases deleted (mangled, or of a junk record)', 'n', k);

        update instructor_match_queue
           set resolved_at = now(), resolved_by = 'coinstructor-repair', resolved_to = null
         where observed like '%;%' and resolved_at is null;
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'mangled queue entries closed', 'n', k);

        update instructor_match_queue
           set resolved_to = null
         where resolved_to in (select id from junk);
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'queue history unpointed from junk records', 'n', k);

        -- Before resolving, not after: while a junk record exists its name
        -- shares first and last with the real person ("Mia; Lee, Carol
        -- Moeller" and "Mia Moeller"), so every spelling of them would come
        -- back ambiguous. Nothing points at them any more.
        delete from instructors i
         where i.id in (select id from junk)
           and not exists (select 1 from grades g where g.instructor_id = i.id)
           and not exists (select 1 from reviews v where v.instructor_id = i.id)
           and not exists (select 1 from section_instructors s where s.instructor_id = i.id);
        get diagnostics k = row_count;
        results := results || jsonb_build_object('step', 'junk records deleted', 'n', k);

        k := 0;
        for r in select * from to_resolve loop
            new_id := link_instructor(r.nm, 'registrar',
                                      jsonb_strip_nulls(jsonb_build_object('term', r.term, 'repair', 'coinstructor')),
                                      true, r.term);
            if new_id is not null then
                update grades g
                   set instructor_id = new_id
                  from affected a
                 where g.term = a.term and g.course_code = a.course_code and g.sec_code = a.sec_code
                   and g.instructor_id is null
                   and normalize_name(g.instructor_name) = normalize_name(r.nm);
            end if;
            k := k + 1;
        end loop;
        results := results || jsonb_build_object('step', 'names resolved', 'n', k);

        select count(*) into k from grades g join affected a using (term, course_code, sec_code)
         where g.instructor_id is null;
        results := results || jsonb_build_object('step', 'detached rows whose name is queued', 'n', k);

        select count(*) into k from instructors where name like '%;%';
        results := results || jsonb_build_object('step', 'junk records still referenced', 'n', k);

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

revoke all on function repair_coinstructor_names(boolean)
    from public, anon, authenticated, service_role;
