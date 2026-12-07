-- Stop the resolver linking two different spelled-out first names, and undo
-- the links it already made.
--
-- Reported: JOUR347 0101 lists "Kimi Fleming", and the planner linked her to
-- Kelly Fleming's page. Step 3 of resolve_instructor() matches on surname and
-- first initial, and Kelly was the only K. Fleming, so "kimi fleming" became
-- an alias of Kelly. An alias is an exact hit at step 1 for ever after, so the
-- tightening in 20261203120000 never saw the name again.
--
-- That tightening was not enough on its own either. first_names_compatible()
-- says yes whenever two names share their first two letters, or either is two
-- letters long, and those are exactly the cases where a shared opening means
-- nothing: Jian / Jia, Jianing / Jian, Xiaoying / Xiaojing, Mengdi / Mengyi
-- (pinyin syllables), Yu / Yi Ting ("yi" read as initials), Robert / Ross,
-- Andrew / Anna. On 2026-12-04, the day after it shipped, the grade backfill
-- wrote 31 more such links.
--
-- In production there were 230 inferred aliases whose first name, spelled
-- out, differs from the instructor's: 179 from registrar grade files (so the
-- grades of one person shown on another's page, e.g. 124 rows of Robert D
-- Miller on Ross Miller's) and 51 from Testudo. Roughly half are genuine:
-- Laurence / Larry Herman, Timothy / Tim Kiemel, registrar typos like
-- Cheryi / Cheryl. Nothing in the names alone tells those apart from the
-- wrong ones, which is why step 3 now asks a person.
--
-- Step 3 now links on its own only when the first names are equivalent:
--   * one of them is a bare initial ("k fleming"), which is what the step
--     was written for; or
--   * they are recorded nicknames of each other (first_name_nicknames).
-- A single compatible candidate with any other first name is returned as
-- 'first_name_mismatch', with that candidate, and link_instructor() queues it.
-- An incompatible one is still no candidate at all and the name is created,
-- as 20261203120000 intended: Kimi Fleming gets her own record.


/* ============================ nicknames ================================= */

create table if not exists first_name_nicknames (
    -- The formal name, which also appears as a member of its own group.
    grp  text not null,
    name text not null,
    primary key (grp, name)
);

create index if not exists first_name_nicknames_name_idx on first_name_nicknames (name);

comment on table first_name_nicknames is
    'Groups of first names that are the same person''s name (robert, rob, bob). '
    'Normalized: lowercase, unaccented. A name may belong to several groups '
    '(chris: christopher, christine). Read by first_names_equivalent().';

-- resolve_instructor() runs as its caller, service_role for the scraper and
-- the backfills, so that is the role that reads this.
alter table first_name_nicknames enable row level security;
revoke all on first_name_nicknames from anon, authenticated, service_role;
grant select on first_name_nicknames to service_role;
drop policy if exists first_name_nicknames_service_read on first_name_nicknames;
create policy first_name_nicknames_service_read on first_name_nicknames
    for select to service_role using (true);

-- English diminutives only. Deliberately not similarity of any kind: every
-- way of guessing that two spellings are one name that was tried here (shared
-- prefix, edit distance, trigram) also says yes to Jian / Jia or Qian / Qiang.
insert into first_name_nicknames (grp, name)
select g.grp, unnest(g.names || g.grp)
  from (values
    ('abigail',     array['abby', 'abbie', 'gail']),
    ('alexander',   array['alex', 'al', 'xander', 'sasha']),
    ('alexandra',   array['alex', 'alexa', 'lexi', 'sasha', 'sandra']),
    ('albert',      array['al', 'bert']),
    ('alfred',      array['al', 'alf', 'fred']),
    ('andrew',      array['andy', 'drew']),
    ('anthony',     array['tony']),
    ('barbara',     array['barb', 'barbie']),
    ('benjamin',    array['ben', 'benji', 'benny']),
    ('bradley',     array['brad']),
    ('catherine',   array['cathy', 'cat', 'kate', 'katie', 'cate']),
    ('charles',     array['charlie', 'chuck', 'chas']),
    ('christina',   array['chris', 'tina', 'christy']),
    ('christine',   array['chris', 'christy', 'tina']),
    ('christopher', array['chris', 'topher', 'kit']),
    ('cynthia',     array['cindy']),
    ('daniel',      array['dan', 'danny']),
    ('danielle',    array['dani']),
    ('david',       array['dave', 'davey']),
    ('deborah',     array['deb', 'debbie', 'debra']),
    ('donald',      array['don', 'donny']),
    ('douglas',     array['doug']),
    ('edward',      array['ed', 'eddie', 'ted', 'ned']),
    ('elijah',      array['eli']),
    ('elizabeth',   array['liz', 'beth', 'betsy', 'betty', 'eliza', 'lisa', 'libby']),
    ('eugene',      array['gene']),
    ('frederick',   array['fred', 'freddie']),
    ('gregory',     array['greg']),
    ('jacob',       array['jake']),
    ('james',       array['jim', 'jimmy', 'jamie']),
    ('jeffrey',     array['jeff']),
    ('jennifer',    array['jen', 'jenny', 'jenn']),
    ('jessica',     array['jess', 'jessie']),
    ('john',        array['jack', 'johnny']),
    ('jonathan',    array['jon', 'jonny']),
    ('joseph',      array['joe', 'joey']),
    ('joshua',      array['josh']),
    ('judith',      array['judy']),
    ('katherine',   array['kathy', 'kate', 'katie', 'katy', 'kat', 'kathryn']),
    ('kathleen',    array['kathy', 'kate', 'katie']),
    ('kathryn',     array['kathy', 'kate', 'katie', 'katy']),
    ('kenneth',     array['ken', 'kenny']),
    ('kimberly',    array['kim']),
    ('laurence',    array['larry', 'laurie']),
    ('lawrence',    array['larry']),
    ('leonard',     array['leo', 'len', 'lenny']),
    ('margaret',    array['maggie', 'meg', 'peggy', 'marge', 'greta']),
    ('matthew',     array['matt']),
    ('michael',     array['mike', 'mikey', 'mick']),
    ('nathan',      array['nate']),
    ('nathaniel',   array['nate', 'nathan', 'nat']),
    ('nicholas',    array['nick', 'nicky']),
    ('pamela',      array['pam']),
    ('patricia',    array['pat', 'patty', 'trish', 'tricia']),
    ('patrick',     array['pat', 'paddy']),
    ('peter',       array['pete']),
    ('philip',      array['phil']),
    ('phillip',     array['phil']),
    ('rebecca',     array['becky', 'becca']),
    ('richard',     array['rich', 'rick', 'ricky', 'dick']),
    ('robert',      array['rob', 'bob', 'bobby', 'robbie', 'bert']),
    ('ronald',      array['ron', 'ronnie']),
    ('samantha',    array['sam', 'sammy']),
    ('samuel',      array['sam', 'sammy']),
    ('stanley',     array['stan']),
    ('stephanie',   array['steph']),
    ('stephen',     array['steve']),
    ('steven',      array['steve']),
    ('susan',       array['sue', 'susie', 'suzy']),
    ('theodore',    array['ted', 'teddy', 'theo']),
    ('thomas',      array['tom', 'tommy']),
    ('timothy',     array['tim', 'timmy']),
    ('victoria',    array['vicky', 'tori']),
    ('vincent',     array['vince']),
    ('william',     array['will', 'bill', 'billy', 'liam', 'willie']),
    ('zachariah',   array['zac', 'zach', 'zack']),
    ('zachary',     array['zac', 'zach', 'zack'])
  ) as g(grp, names)
on conflict do nothing;


/* ======================= first-name equivalence ========================= */

-- May step 3 link these two first names without asking anyone?
--
-- Stricter than first_names_compatible(), which still decides who is a
-- candidate at all. 'j' / 'jason' yes; 'jeff' / 'jeffrey' yes; 'kimi' /
-- 'kelly' never got this far; 'jian' / 'jia' and 'yi' / 'yu' no.
create or replace function first_names_equivalent(a text, b text)
returns boolean
language sql
stable
strict
parallel safe
set search_path = public, pg_catalog
as $$
    select a = b
        or length(a) = 1
        or length(b) = 1
        or exists (select 1
                     from first_name_nicknames x
                     join first_name_nicknames y on y.grp = x.grp
                    where x.name = a and y.name = b)
$$;

comment on function first_names_equivalent(text, text) is
    'True when two normalized first names are the same, one is a bare initial, '
    'or they are recorded nicknames of each other. Decides whether step 3 of '
    'resolve_instructor() may link without a person.';


/* ============================== resolver ================================ */

-- As 20261203120000 defined it, but step 3 links only an equivalent first
-- name. Steps 1, 2 and 4 are unchanged.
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

    select array_agg(distinct s.id), bool_or(first_names_equivalent(s.first, given))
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


/* =============================== repair ================================= */

-- Undo the links the old step 3 made between different first names.
--
--     select * from repair_first_name_aliases();        -- what it would do
--     select * from repair_first_name_aliases(true);    -- do it
--
-- Considers every inferred alias (not 'manual', confidence < 1) whose first
-- name and its instructor's are both spelled out, differ, and are not
-- equivalent. Each one is deleted and the grade rows that came through it are
-- detached; then every name is resolved again through link_instructor(), so
-- each ends up exactly where the resolver as it now stands would have put it:
--
--   created  nothing compatible exists: a record of its own (Kimi Fleming)
--   linked   now matches someone, maybe the same instructor by a better route
--   queued   needs a person; candidates include the instructor it had. Its
--            grade rows stay unattributed until a moderator decides, and
--            resolve_instructor_match() reattaches them.
--
-- All aliases are deleted before any is re-resolved. Otherwise one wrong
-- alias would be a step-2 match for the next name: "Anne Taylor Bolgiano"
-- reached Anney Bolgiano through the wrong "anne bolgiano".
--
-- The dry run does all of the above and rolls it back, so its outcomes are
-- the real ones. Applying also refreshes the planner's slugs and the grade
-- matviews. Not refreshed here: `section_instructors` and `is_active`, which
-- the next Testudo scrape rebuilds from the corrected aliases, and
-- `previous_term_courses`, which scripts/backfill_previous_term_courses.py
-- reloads.
create or replace function repair_first_name_aliases(p_apply boolean default false)
returns table (
    alias_raw     text,
    source        text,
    was_id        bigint,
    was_name      text,
    grade_rows    bigint,
    outcome       text,
    now_id        bigint,
    now_name      text
)
language plpgsql
set search_path = public, extensions, pg_temp
as $$
declare
    todo    jsonb;
    results jsonb := '[]'::jsonb;
    t       record;
    n       bigint;
    top_id  bigint;
    seen    int;
    new_id  bigint;
begin
    select coalesce(jsonb_agg(jsonb_build_object(
               'norm', a.alias_norm, 'raw', a.alias_raw, 'source', a.source,
               'was_id', i.id, 'was_name', i.name)
             order by i.name_norm, a.alias_norm), '[]'::jsonb)
      into todo
      from instructor_aliases a
      join instructors i on i.id = a.instructor_id
     where a.source <> 'manual'
       and a.confidence < 1
       and i.name_norm is not null
       and length(name_first(a.alias_norm)) > 1
       and length(name_first(i.name_norm)) > 1
       and not first_names_equivalent(name_first(a.alias_norm), name_first(i.name_norm));

    begin
        drop table if exists repair_detached;
        create temp table repair_detached (
            norm text, term int, course_code text, sec_code text
        ) on commit drop;

        -- Pass 1: take every wrong alias away first.
        for t in select * from jsonb_to_recordset(todo)
                     as x(norm text, raw text, source text, was_id bigint, was_name text)
        loop
            delete from instructor_aliases where alias_norm = t.norm;

            with d as (
                update grades g
                   set instructor_id = null
                 where g.instructor_id = t.was_id
                   and normalize_name(g.instructor_name) = t.norm
             returning g.term, g.course_code, g.sec_code
            )
            insert into repair_detached select t.norm, d.term, d.course_code, d.sec_code from d;
        end loop;

        -- Pass 2: resolve each name again, as the resolver now stands.
        for t in select * from jsonb_to_recordset(todo)
                     as x(norm text, raw text, source text, was_id bigint, was_name text)
        loop
            select count(*), max(r.term) into n, seen
              from repair_detached r where r.norm = t.norm;

            select max(id) into top_id from instructors;

            new_id := link_instructor(
                t.raw, t.source,
                jsonb_strip_nulls(jsonb_build_object(
                    'term', seen,
                    'repair', 'first_name_alias',
                    'previously', t.was_id)),
                true,
                case when t.source = 'registrar' then seen end);

            if new_id is not null then
                update grades g
                   set instructor_id = new_id
                  from repair_detached r
                 where r.norm = t.norm
                   and g.term = r.term and g.course_code = r.course_code
                   and g.sec_code = r.sec_code
                   and g.instructor_id is null;
            end if;

            results := results || jsonb_build_object(
                'alias_raw',  t.raw,
                'source',     t.source,
                'was_id',     t.was_id,
                'was_name',   t.was_name,
                'grade_rows', n,
                'outcome',    case when new_id is null then 'queued'
                                   when new_id > top_id then 'created'
                                   else 'linked' end,
                'now_id',     new_id,
                'now_name',   (select name from instructors where id = new_id));
        end loop;

        if not p_apply then
            raise exception using errcode = 'JPDRY', message = 'dry run';
        end if;

        perform refresh_section_instructor_slugs();
        perform refresh_grade_matviews();
    exception
        when sqlstate 'JPDRY' then
            null;  -- every change above is rolled back; `results` is not
    end;

    return query
    select * from jsonb_to_recordset(results) as r(
        alias_raw text, source text, was_id bigint, was_name text,
        grade_rows bigint, outcome text, now_id bigint, now_name text);
end;
$$;

comment on function repair_first_name_aliases(boolean) is
    'One-off repair for 20261207120000: re-resolves inferred aliases that '
    'linked two different spelled-out first names. Dry run by default; pass '
    'true to apply. Run as postgres.';

-- Same rule as the other resolver helpers (20260912200959): service_role
-- only, since resolve_instructor() runs with its caller's rights.
revoke all on function first_names_equivalent(text, text)
    from public, anon, authenticated;
grant execute on function first_names_equivalent(text, text) to service_role;

-- The repair is for the database owner alone.
revoke all on function repair_first_name_aliases(boolean)
    from public, anon, authenticated, service_role;
