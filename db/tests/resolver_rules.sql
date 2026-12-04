-- Behaviour of resolve_instructor() / link_instructor() after
-- 20261203120000_reduce_instructor_triage. Every query returns ZERO ROWS when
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
    ('Paul Zzqfleming',     'zzq-paul',    false);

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

rollback;
