-- Behaviour of resolve_instructor() / link_instructor() after
-- 20261203120000_reduce_instructor_triage, 20261207120000_first_name_mismatch
-- and 20261207130000_candidate_initial_alias,
-- and of repair_first_name_aliases(). Every query returns ZERO ROWS when
-- the resolver behaves; each row is a failure, naming the case.
--
-- Runs inside a transaction and rolls back, so it is safe against any
-- database, but it is meant for a local one:
--
--     supabase db start
--     psql postgresql://postgres:postgres@127.0.0.1:54322/postgres -f db/tests/resolver_rules.sql

\set ON_ERROR_STOP on
begin;

-- Fixture people, under surnames no real record should carry.
insert into instructors (name, slug, is_active) values
    ('Snehesh Zzqshrestha', 'zzq-snehesh', true),
    ('Srijan Zzqshrestha',  'zzq-srijan',  false),
    ('Dave Zzqlevin',       'zzq-dave',    true),
    ('Daniel Zzqlevin',     'zzq-daniel',  false),
    ('Jeffrey Zzqmckinney', 'zzq-jeffrey', false),
    ('Patrick Zzqfleming',  'zzq-patrick', false),
    ('Paul Zzqfleming',     'zzq-paul',    false),
    ('Kelly Zzqfleming',    'zzq-kelly',   true),
    ('Jia Zzqzheng',        'zzq-jia',     false),
    ('Yi Ting Zzqhuang',    'zzq-yiting',  false),
    ('Ross Zzqmiller',      'zzq-ross',    false),
    ('Larry Zzqherman',     'zzq-larry',   true);

-- first_names_compatible()
select 'first_names_compatible(' || a || ', ' || b || ') should be ' || want as failure
  from (values ('dave', 'david', true), ('jeff', 'jeffrey', true),
               ('j', 'jason', true),    ('pc', 'patrick', true),
               ('sudip', 'snehesh', false), ('ruoshi', 'rossina', false)) t(a, b, want)
 where first_names_compatible(a, b) is distinct from want;

-- Step 3 no longer offers candidates whose first name plainly differs, so a
-- new name with only such neighbours resolves to nothing rather than queuing.
select 'Sudip Zzqshrestha should resolve to nothing, got ' || coalesce(method, 'null') as failure
  from resolve_instructor('Sudip Zzqshrestha');

-- ...but still finds the one compatible neighbour, nickname or initial.
select 'Jeff Zzqmckinney should match Jeffrey by first initial' as failure
 where not exists (select 1 from resolve_instructor('Jeff Zzqmckinney') r
                    join instructors i on i.id = r.instructor_id
                   where i.slug = 'zzq-jeffrey' and r.method = 'first_initial');

-- Two compatible neighbours are still a question for a person.
select 'David Zzqlevin should stay ambiguous between Dave and Daniel' as failure
 where not exists (select 1 from resolve_instructor('David Zzqlevin')
                   where method = 'ambiguous_initial' and cardinality(candidates) = 2);

select 'PC Zzqfleming should stay ambiguous: two letters read as initials' as failure
 where not exists (select 1 from resolve_instructor('PC Zzqfleming')
                   where method = 'ambiguous_initial');

-- link_instructor(): a registrar name with nothing similar is created inactive,
-- a Testudo one active, and neither is queued.
select link_instructor('Sudip Zzqshrestha', 'registrar', null, true, 201008);
select link_instructor('Ruoshi Zzqliu', 'testudo', null, true, 202608);

select 'created ' || name || ' with is_active = ' || is_active as failure
  from instructors
 where (slug like 'sudip-zzqshrestha%' and is_active)
    or (slug like 'ruoshi-zzqliu%' and not is_active);

select 'expected one record for ' || n as failure
  from (values ('sudip-zzqshrestha'), ('ruoshi-zzqliu')) t(n)
 where (select count(*) from instructors where slug like n || '%') <> 1;

select 'queued ' || observed as failure
  from instructor_match_queue
 where observed in ('Sudip Zzqshrestha', 'Ruoshi Zzqliu');

-- The ambiguous one is queued, never created.
select link_instructor('David Zzqlevin', 'registrar', null, true, 201008);

select 'David Zzqlevin should be queued' as failure
 where not exists (select 1 from instructor_match_queue
                   where observed = 'David Zzqlevin' and resolved_at is null);
select 'David Zzqlevin should not have been created' as failure
 where exists (select 1 from instructors where slug like 'david-zzqlevin%');

-- A queued entry later settled by creating a record shows as `created` in the
-- review view even though it was queued with candidates.
insert into instructor_match_queue (observed, source, candidates)
select 'Xavier Zzqshrestha', 'registrar', array_agg(id)
  from instructors where slug in ('zzq-snehesh', 'zzq-srijan');
select link_instructor('Xavier Zzqshrestha', 'registrar', null, true, 201008);

select 'Xavier Zzqshrestha should be outcome = created, got ' || coalesce(outcome, 'nothing') as failure
  from (select (select outcome from instructor_match_auto_resolved
                 where observed = 'Xavier Zzqshrestha') as outcome) t
 where outcome is distinct from 'created';

-- 20261207120000: one compatible candidate is linked only when the first
-- names are equivalent -- an initial or a recorded nickname.
select 'first_names_equivalent(' || a || ', ' || b || ') should be ' || want as failure
  from (values ('k', 'kelly', true),     ('jeff', 'jeffrey', true),
               ('larry', 'laurence', true), ('kathy', 'kathryn', true),
               ('jian', 'jia', false),   ('yu', 'yi', false),
               ('robert', 'ross', false), ('pc', 'patrick', false)) t(a, b, want)
 where first_names_equivalent(a, b) is distinct from want;

-- The reported case: Kimi is no candidate for Kelly at all, so she would be
-- created, never linked.
select 'Kimi Zzqfleming should resolve to nothing, got ' || coalesce(method, 'null') as failure
  from resolve_instructor('Kimi Zzqfleming');

select 'K Zzqfleming should still match Kelly by initial' as failure
 where not exists (select 1 from resolve_instructor('K Zzqfleming') r
                    join instructors i on i.id = r.instructor_id
                   where i.slug = 'zzq-kelly' and r.method = 'first_initial');

-- Compatible but spelled-out and not nicknames: a person decides.
select n || ' should be first_name_mismatch, got ' || coalesce(r.method, 'nothing') as failure
  from (values ('Jian Zzqzheng'), ('Yu Zzqhuang'), ('Robert Zzqmiller')) t(n)
  left join lateral resolve_instructor(t.n) r on true
 where r.method is distinct from 'first_name_mismatch'
    or r.instructor_id is not null
    or cardinality(r.candidates) <> 1;

select link_instructor('Jian Zzqzheng', 'testudo', null, true, 202608);

select 'Jian Zzqzheng should be queued against Jia, not linked or created' as failure
 where not exists (select 1 from instructor_match_queue q
                    where q.observed = 'Jian Zzqzheng' and q.resolved_at is null
                      and q.candidates = (select array[id] from instructors where slug = 'zzq-jia'))
    or exists (select 1 from instructor_aliases where alias_norm = 'jian zzqzheng')
    or exists (select 1 from instructors where slug like 'jian-zzqzheng%');

-- 20261207130000: a candidate's own initial alias does not vouch for every
-- first name with that letter...
insert into instructors (name, slug, is_active) values ('Richard Zzqbell', 'zzq-richard', false);
insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select 'r zzqbell', 'R Zzqbell', id, 'registrar', 0.7 from instructors where slug = 'zzq-richard';

select 'Rebecca Zzqbell should be first_name_mismatch, got ' || coalesce(method, 'nothing') as failure
  from (select (select method from resolve_instructor('Rebecca Zzqbell')) as method) t
 where method is distinct from 'first_name_mismatch';

-- ...but a candidate only ever seen as an initial still matches.
insert into instructors (name, slug, is_active) values ('S Zzqwalsh', 'zzq-s-walsh', false);

select 'Shane Zzqwalsh should match the initial-only S Zzqwalsh' as failure
 where not exists (select 1 from resolve_instructor('Shane Zzqwalsh') r
                    join instructors i on i.id = r.instructor_id
                   where i.slug = 'zzq-s-walsh' and r.method = 'first_initial');

-- repair_first_name_aliases(): plant what the old step 3 wrote.
delete from instructor_match_queue where observed = 'Jian Zzqzheng';

insert into instructor_aliases (alias_norm, alias_raw, instructor_id, source, confidence)
select v.norm, v.raw, i.id, v.source, v.conf
  from (values ('kimi zzqfleming',   'Kimi Zzqfleming',   'testudo',   0.7::real, 'zzq-kelly'),
               ('robert zzqmiller',  'Robert Zzqmiller',  'registrar', 0.7::real, 'zzq-ross'),
               ('laurence zzqherman','Laurence Zzqherman','registrar', 0.7::real, 'zzq-larry'),
               ('ross a zzqmiller',  'Ross A Zzqmiller',  'manual',    1.0::real, 'zzq-ross'))
       as v(norm, raw, source, conf, slug)
  join instructors i on i.slug = v.slug;

insert into grades (term, course_code, sec_code, instructor_name, total, instructor_id)
select 202501, 'ZZQ101', v.sec, v.who, 10, i.id
  from (values ('0101', 'Robert Zzqmiller', 'zzq-ross'),
               ('0102', 'Ross Zzqmiller',   'zzq-ross'),
               ('0201', 'Laurence Zzqherman','zzq-larry'))
       as v(sec, who, slug)
  join instructors i on i.slug = v.slug;

create temp table dry as select * from repair_first_name_aliases();

select 'dry run: expected ' || want || ' for ' || n || ', got ' || coalesce(got, 'no row') as failure
  from (values ('Kimi Zzqfleming', 'created'), ('Robert Zzqmiller', 'queued')) t(n, want)
  left join lateral (select outcome from dry where alias_raw = t.n) d(got) on true
 where got is distinct from want;

select 'dry run should leave ' || alias_raw || ' alone' as failure
  from dry where alias_raw in ('Laurence Zzqherman', 'Ross A Zzqmiller');

select 'dry run changed something' as failure
 where not exists (select 1 from instructor_aliases where alias_norm = 'kimi zzqfleming')
    or exists (select 1 from instructors where slug like 'kimi-zzqfleming%')
    or exists (select 1 from grades where course_code = 'ZZQ101' and instructor_id is null);

select 'Robert Zzqmiller dry run should report 1 grade row, got ' || grade_rows as failure
  from dry where alias_raw = 'Robert Zzqmiller' and grade_rows <> 1;

select * from repair_first_name_aliases(true);

select 'Kimi Zzqfleming should now have her own record' as failure
 where not exists (select 1 from instructor_aliases a join instructors i on i.id = a.instructor_id
                    where a.alias_norm = 'kimi zzqfleming' and i.slug like 'kimi-zzqfleming%');

select 'Robert Zzqmiller should be queued against Ross, his grade detached' as failure
 where exists (select 1 from instructor_aliases where alias_norm = 'robert zzqmiller')
    or not exists (select 1 from instructor_match_queue
                    where observed = 'Robert Zzqmiller' and resolved_at is null
                      and (context->>'previously')::bigint = (select id from instructors where slug = 'zzq-ross'))
    or (select instructor_id from grades where course_code = 'ZZQ101' and sec_code = '0101') is not null;

select 'repair touched a row it should not have: ' || sec_code as failure
  from grades g join instructors i on i.id = g.instructor_id
 where g.course_code = 'ZZQ101'
   and (g.sec_code, i.slug) not in (('0102', 'zzq-ross'), ('0201', 'zzq-larry'));

select 'repair removed a nickname or manual alias' as failure
 where (select count(*) from instructor_aliases
         where alias_norm in ('laurence zzqherman', 'ross a zzqmiller')) <> 2;

rollback;
