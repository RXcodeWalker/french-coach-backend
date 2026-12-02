-- Classe Live (migration 20261202090000). Run with run_all_migrations.mjs (README.md); ends with 'ALL PASSED'.
-- PGlite runs this file as one transaction, so now() never moves: the test moves the game's
-- clock instead (q_open_at / q_ends_at) as the table owner between calls.

-- ── fixtures ────────────────────────────────────────────────────────────────
create or replace function public._t_user(p_n int) returns uuid language plpgsql as $$
declare v uuid := ('c1000000-0000-4000-8000-' || lpad(p_n::text, 12, '0'))::uuid;
begin
  insert into auth.users (id, email) values (v, 'cl' || p_n || '@example.test') on conflict do nothing;
  return v;
end $$;
create or replace function public._t_as(p uuid) returns void language sql as $$
  select set_config('request.jwt.claim.sub', coalesce(p::text, ''), false);
  select set_config('request.jwt.claims', case when p is null then '' else json_build_object('sub', p, 'role', 'authenticated')::text end, false);
$$;
create or replace function public._t_expect_error(p_sql text, p_needle text) returns void language plpgsql as $$
begin
  execute p_sql;
  raise exception 'expected error % from: %', p_needle, p_sql;
exception when others then
  if sqlerrm not like '%' || p_needle || '%' then
    raise exception 'expected error % from %, got: %', p_needle, p_sql, sqlerrm;
  end if;
end $$;
create or replace function public._t_check(p_ok boolean, p_msg text) returns void language plpgsql as $$
begin
  if p_ok is not true then raise exception 'FAILED: %', p_msg; end if;
end $$;
grant execute on function public._t_as(uuid), public._t_expect_error(text, text), public._t_check(boolean, text) to authenticated, anon;
create table public._t_kv (k text primary key, v text);
grant all on public._t_kv to anon, authenticated;

select public._t_user(1), public._t_user(2);

-- ═══ Part 1: the answer normaliser (vectors shared with the main repo's norm.test.ts) ═══
do $$ begin
  perform public._t_check(public._live_norm('Je vais à la gare.') = 'je vais a la gare', 'accents + full stop');
  perform public._t_check(public._live_norm('J’ai une sœur !') = 'j ai une soeur', 'curly apostrophe, œ, spaced !');
  perform public._t_check(public._live_norm('  ÉCOLE   Supérieure ') = 'ecole superieure', 'capitals with accents, spaces');
  perform public._t_check(public._live_norm('Euh… je mange du pain') = 'je mange du pain', 'leading filler');
  perform public._t_check(public._live_norm('arc-en-ciel') = 'arc en ciel', 'hyphens');
  perform public._t_check(public._live_norm('Benoît') = 'benoit', 'a filler is only a whole word');
  perform public._t_check(public._live_norm('?!') = '', 'punctuation only');
  perform public._t_check(public._live_norm('Ça coûte 15 €') = 'ca coute 15', 'cedilla, circumflex, digits');
  perform public._t_check(public._live_say_correct('["La maison est grande."]', array['la maison est grand', 'la maison est grande']), 'second alternative matches');
  perform public._t_check(not public._live_say_correct('["La maison est grande."]', array['la maison est grand']), 'no typo tolerance');
  perform public._t_check(not public._live_say_correct('["Il est heureux."]', array['il est heureux heureuse']), 'no containment');
end $$;

-- ═══ Part 2: question validation ═══
do $$ begin
  perform public._t_check(public._live_questions_valid('[{"kind":"choice","prompt":"le chat","choices":["cat","dog"],"answer":0}]'), 'minimal choice');
  perform public._t_check(public._live_questions_valid('[{"kind":"say","prompt":"the cat","accept":["le chat"],"note":"masc."}]'), 'minimal say');
  perform public._t_check(not public._live_questions_valid('[]'), 'empty');
  perform public._t_check(not public._live_questions_valid('{}'), 'not an array');
  perform public._t_check(not public._live_questions_valid('[{"kind":"choice","prompt":"x","choices":["a"],"answer":0}]'), 'one choice');
  perform public._t_check(not public._live_questions_valid('[{"kind":"choice","prompt":"x","choices":["a","b"],"answer":2}]'), 'answer out of range');
  perform public._t_check(not public._live_questions_valid('[{"kind":"choice","prompt":"x","choices":["a","b"],"answer":0.5}]'), 'fractional answer');
  perform public._t_check(not public._live_questions_valid('[{"kind":"choice","prompt":"x","choices":["a","b"]}]'), 'no answer');
  perform public._t_check(not public._live_questions_valid('[{"kind":"say","prompt":"x","accept":["?!"]}]'), 'accept normalises to nothing');
  perform public._t_check(not public._live_questions_valid('[{"kind":"say","prompt":" ","accept":["oui"]}]'), 'blank prompt');
  perform public._t_check(not public._live_questions_valid('[{"kind":"essay","prompt":"x"}]'), 'unknown kind');
  perform public._t_check(not public._live_questions_valid('[{"prompt":"x","choices":["a","b"],"answer":0}]'), 'no kind');
end $$;

-- ═══ Part 3: creating a game ═══
set role anon;
select public._t_expect_error($$select public.live_create_game('x', '[{"kind":"say","prompt":"x","accept":["oui"]}]', '{}')$$, 'permission denied');
reset role;

select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
select public._t_expect_error($$select public.live_create_game('x', '[]', '{}')$$, 'live_bad_questions');
select public._t_expect_error($$select public.live_create_game('', '[{"kind":"say","prompt":"x","accept":["oui"]}]', '{}')$$, 'live_bad_title');
insert into public._t_kv
select 'game', r->>'gameId' from (select public.live_create_game('Ma famille', $$[
  {"kind":"choice","prompt":"la sœur","choices":["the brother","the sister","the aunt"],"answer":1,"note":"Feminine: la sœur."},
  {"kind":"say","prompt":"Say: I have a sister.","accept":["J’ai une sœur.","J'ai une soeur"]},
  {"kind":"choice","prompt":"le père","choices":["the father","the mother"],"answer":0}
]$$, '{"choiceSeconds": 999, "saySeconds": 2, "names": "free"}') as r) s;
reset role;

do $$ declare g public.live_games; begin
  select * into g from public.live_games where id = (select v from public._t_kv where k = 'game')::uuid;
  perform public._t_check(g.code ~ '^[1-9][0-9]{5}$', 'six-digit code');
  perform public._t_check((g.settings->>'choiceSeconds')::int = 120 and (g.settings->>'saySeconds')::int = 5, 'timers clamped: ' || g.settings::text);
  perform public._t_check(g.phase = 'lobby' and g.version = 1, 'starts in the lobby');
  insert into public._t_kv values ('code', g.code);
end $$;

-- No client role touches the game tables directly.
set role anon;
select public._t_expect_error('select * from public.live_games', 'permission denied');
select public._t_expect_error('select * from public.live_players', 'permission denied');
select public._t_expect_error('select * from public.live_answers', 'permission denied');
select public._t_expect_error('select public._live_reveal(gen_random_uuid())', 'permission denied');
reset role;
set role authenticated;
select public._t_expect_error('select * from public.live_games', 'permission denied');
select public._t_expect_error($$update public.live_players set score = 99999$$, 'permission denied');
reset role;

-- ═══ Part 4: joining (anon, no account) ═══
select public._t_as(null);
set role anon;
do $$ declare r jsonb; v_code text := (select v from public._t_kv where k = 'code'); begin
  r := public.live_join('000000', 'Léa');
  perform public._t_check(r->>'error' = 'no_game', 'unknown code: ' || r::text);
  r := public.live_join(v_code, 'Léa');
  perform public._t_check((r->>'ok')::bool and r->>'nickname' = 'Léa' and length(r->>'secret') = 48, 'join: ' || r::text);
  insert into public._t_kv values ('lea', r->>'playerId'), ('lea_s', r->>'secret');
  r := public.live_join(v_code, 'LÉA');
  perform public._t_check(r->>'error' is null or r->>'error' = 'name_taken', 'case');
  r := public.live_join(v_code, 'léa');
  perform public._t_check(r->>'error' = 'name_taken', 'same name, other case: ' || r::text);
  r := public.live_join(v_code, 'Big Merde');
  perform public._t_check(r->>'error' = 'blocked_name', 'blocked name: ' || r::text);
  r := public.live_join(v_code, '');
  perform public._t_check(r->>'error' = 'bad_name', 'empty name');
  r := public.live_join(v_code, 'a name that is far too long for a board');
  perform public._t_check(r->>'error' = 'bad_name', 'long name');
  r := public.live_join(v_code, '  Tom   B ');
  perform public._t_check(r->>'nickname' = 'Tom B', 'name trimmed: ' || r::text);
  insert into public._t_kv values ('tom', r->>'playerId'), ('tom_s', r->>'secret');
  r := public.live_join(v_code, 'Sam');
  insert into public._t_kv values ('sam', r->>'playerId'), ('sam_s', r->>'secret');

  r := public.live_player_state((select v from public._t_kv where k = 'lea')::uuid, 'wrong');
  perform public._t_check(r->>'error' = 'not_found', 'wrong secret');
  r := public.live_player_state((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'));
  perform public._t_check(r->>'phase' = 'lobby' and r->'question' = 'null'::jsonb and (r->'me'->>'players')::int = 3, 'lobby state: ' || r::text);
end $$;
reset role;

-- ═══ Part 5: hosting — another account sees nothing ═══
select public._t_as('c1000000-0000-4000-8000-000000000002');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_state(v_game);
  perform public._t_check(r->>'error' = 'not_found', 'other account reads host state');
  perform public._t_expect_error(format('select public.live_host_advance(%L, 1)', v_game), 'live_not_found');
  perform public._t_expect_error(format('select public.live_host_kick(%L, %L)', v_game, (select v from public._t_kv where k = 'sam')), 'live_not_found');
  r := public.live_host_report(v_game);
  perform public._t_check(r->>'error' = 'not_found', 'other account reads the report');
end $$;
reset role;

-- ═══ Part 6: question 1 (choice) ═══
select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_state(v_game);
  perform public._t_check(jsonb_array_length(r->'players') = 3 and r->>'phase' = 'lobby', 'host sees 3 players');
  r := public.live_host_advance(v_game, 1);
  perform public._t_check(r->>'phase' = 'question' and (r->>'version')::int = 2 and (r->'question'->>'index')::int = 0, 'question 0 open: ' || r::text);
  -- a stale click is a no-op
  r := public.live_host_advance(v_game, 1);
  perform public._t_check(r->>'phase' = 'question' and (r->>'version')::int = 2, 'stale advance ignored');
end $$;
reset role;

select public._t_as(null);
set role anon;
do $$ declare r jsonb; begin
  r := public.live_player_state((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'));
  perform public._t_check(r->'question'->>'prompt' = 'la sœur' and jsonb_array_length(r->'question'->'choices') = 3, 'question visible');
  perform public._t_check(r::text not like '%"answer"%' and r::text not like '%"accept"%' and r->'key' = 'null'::jsonb, 'no answer key before the reveal: ' || r::text);
  r := public.live_submit((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'), 0, 1, null, false);
  perform public._t_check(r->>'error' = 'not_open', 'too early: ' || r::text);
end $$;
reset role;
-- answers opened 5 s ago, 20 s question
update public.live_games set q_open_at = now() - interval '5 seconds', q_ends_at = now() + interval '15 seconds'
 where id = (select v from public._t_kv where k = 'game')::uuid;
set role anon;
do $$ declare r jsonb;
  lea uuid := (select v from public._t_kv where k = 'lea')::uuid; lea_s text := (select v from public._t_kv where k = 'lea_s');
  tom uuid := (select v from public._t_kv where k = 'tom')::uuid; tom_s text := (select v from public._t_kv where k = 'tom_s');
begin
  r := public.live_submit(lea, 'nope', 0, 1, null, false);
  perform public._t_check(r->>'error' = 'not_found', 'forged secret');
  r := public.live_submit(lea, lea_s, 1, 1, null, false);
  perform public._t_check(r->>'error' = 'closed', 'wrong question index');
  r := public.live_submit(lea, lea_s, 0, 7, null, false);
  perform public._t_check(r->>'error' = 'bad_answer', 'choice out of range');
  r := public.live_submit(lea, lea_s, 0, 1, null, false);
  perform public._t_check((r->>'ok')::bool, 'lea answers: ' || r::text);
  r := public.live_submit(lea, lea_s, 0, 0, null, false);
  perform public._t_check(r->>'error' = 'already', 'one answer per question');
  r := public.live_submit(tom, tom_s, 0, 0, null, false);
  perform public._t_check((r->>'ok')::bool, 'tom answers');
  r := public.live_player_state(lea, lea_s);
  perform public._t_check((r->'myAnswer'->>'choice')::int = 1 and r->'myAnswer'->'correct' = 'null'::jsonb, 'own answer shown, verdict hidden: ' || r::text);
end $$;
reset role;

do $$ declare a public.live_answers; begin
  select * into a from public.live_answers where player_id = (select v from public._t_kv where k = 'lea')::uuid;
  -- 5 s of 20: 1000 × (1 − 0.5 × 0.25) = 875
  perform public._t_check(a.correct and a.points = 875 and a.ms = 5000, 'time-scaled points: ' || row_to_json(a)::text);
end $$;

select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_state(v_game);
  perform public._t_check((r->>'answered')::int = 2 and r->'counts' = 'null'::jsonb, 'answered count, distribution hidden while open');
  r := public.live_host_advance(v_game, 2);
  perform public._t_check(r->>'phase' = 'reveal' and (r->>'correct')::int = 1 and r->'counts' = '[1,1,0]'::jsonb, 'reveal: ' || r::text);
  perform public._t_check((r->'players'->0->>'nickname') = 'Léa' and (r->'players'->0->>'score')::int = 875, 'leader');
end $$;
reset role;

set role anon;
do $$ declare r jsonb; begin
  r := public.live_player_state((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'));
  perform public._t_check((r->'myAnswer'->>'correct')::bool and (r->'myAnswer'->>'points')::int = 875 and (r->'key'->>'answer')::int = 1, 'reveal for lea: ' || r::text);
  perform public._t_check((r->'me'->>'rank')::int = 1 and (r->'me'->>'streak')::int = 1, 'rank and streak');
  r := public.live_player_state((select v from public._t_kv where k = 'tom')::uuid, (select v from public._t_kv where k = 'tom_s'));
  perform public._t_check(not (r->'myAnswer'->>'correct')::bool and r->'me'->'ahead'->>'nickname' = 'Léa' and (r->'me'->'ahead'->>'gap')::int = 875, 'tom sees the gap: ' || r::text);
  r := public.live_submit((select v from public._t_kv where k = 'sam')::uuid, (select v from public._t_kv where k = 'sam_s'), 0, 1, null, false);
  perform public._t_check(r->>'error' = 'closed', 'no answers after the reveal');
end $$;
reset role;

-- ═══ Part 7: question 2 (say) — speech alternatives, fillers, streak bonus ═══
select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_advance(v_game, 3);
  perform public._t_check(r->>'phase' = 'scores', 'scores after reveal');
  r := public.live_host_advance(v_game, 4);
  perform public._t_check(r->>'phase' = 'question' and r->'question'->>'kind' = 'say' and r->'question'->'choices' = 'null'::jsonb, 'say question');
end $$;
reset role;
update public.live_games set q_open_at = now() - interval '2 seconds', q_ends_at = now() + interval '3 seconds'
 where id = (select v from public._t_kv where k = 'game')::uuid;
set role anon;
do $$ declare r jsonb; begin
  r := public.live_submit((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'), 1, null,
                          array['jaime une soeur', 'euh j''ai une sœur'], true);
  perform public._t_check((r->>'ok')::bool, 'lea speaks');
  r := public.live_submit((select v from public._t_kv where k = 'tom')::uuid, (select v from public._t_kv where k = 'tom_s'), 1, null,
                          array['J''ai un sœur'], false);
  perform public._t_check((r->>'ok')::bool, 'tom types');
  r := public.live_submit((select v from public._t_kv where k = 'sam')::uuid, (select v from public._t_kv where k = 'sam_s'), 1, null, array['  '], false);
  perform public._t_check(r->>'error' = 'bad_answer', 'blank answer refused');
end $$;
reset role;
do $$ declare a public.live_answers; begin
  select * into a from public.live_answers where player_id = (select v from public._t_kv where k = 'lea')::uuid and q_index = 1;
  perform public._t_check(a.correct and a.spoken and a.said = 'euh j''ai une sœur', 'matched alternative kept: ' || row_to_json(a)::text);
end $$;

select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_advance(v_game, 5);
  perform public._t_check(r->'commonSlips'->0->>'text' = 'J''ai un sœur' and (r->'commonSlips'->0->>'count')::int = 1, 'common slips: ' || r::text);
  -- lea: 2 of 5 s → 1000 × 0.8 = 800, + streak bonus 100
  perform public._t_check((r->'players'->0->>'score')::int = 875 + 800 + 100 and (r->'players'->0->>'gained')::int = 900, 'streak bonus: ' || r::text);
  perform public._t_check(r->'key'->'accept'->>0 = 'J’ai une sœur.', 'host sees the key');
end $$;
reset role;

-- ═══ Part 8: kick, lock, end, report ═══
select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_kick(v_game, (select v from public._t_kv where k = 'sam')::uuid);
  perform public._t_check(jsonb_array_length(r->'players') = 2, 'kicked player gone from the board');
  r := public.live_host_set_locked(v_game, true);
  perform public._t_check((r->>'locked')::bool, 'locked');
end $$;
reset role;
set role anon;
do $$ declare r jsonb; begin
  r := public.live_player_state((select v from public._t_kv where k = 'sam')::uuid, (select v from public._t_kv where k = 'sam_s'));
  perform public._t_check(r->>'error' = 'kicked', 'kicked player told: ' || r::text);
  r := public.live_join((select v from public._t_kv where k = 'code'), 'Sam2');
  perform public._t_check(r->>'error' = 'locked', 'locked game refuses joins');
end $$;
reset role;
select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
do $$ declare r jsonb; v_game uuid := (select v from public._t_kv where k = 'game')::uuid; begin
  r := public.live_host_end(v_game);
  perform public._t_check(r->>'phase' = 'final', 'ended');
  r := public.live_host_report(v_game);
  perform public._t_check(jsonb_array_length(r->'questions') = 3 and jsonb_array_length(r->'players') = 2, 'report shape: ' || r::text);
  perform public._t_check((r->'questions'->0->>'correct')::int = 1 and (r->'questions'->1->>'spoken')::int = 1
                          and not (r->'questions'->2->>'asked')::bool, 'report counts');
  perform public._t_check(jsonb_array_length(r->'players'->0->'answers') = 2, 'per-player answers');
  r := public.live_my_games();
  perform public._t_check(jsonb_array_length(r) = 1 and (r->0->>'players')::int = 2, 'my games: ' || r::text);
end $$;
reset role;
set role anon;
do $$ declare r jsonb; begin
  r := public.live_player_state((select v from public._t_kv where k = 'lea')::uuid, (select v from public._t_kv where k = 'lea_s'));
  perform public._t_check(r->>'phase' = 'final' and r->'podium'->0->>'nickname' = 'Léa', 'podium: ' || r::text);
  r := public.live_join((select v from public._t_kv where k = 'code'), 'Late');
  perform public._t_check(r->>'error' = 'no_game', 'an ended game takes no joins');
end $$;
reset role;

-- ═══ Part 9: generated names, the five-open-games cap ═══
select public._t_as('c1000000-0000-4000-8000-000000000002');
set role authenticated;
do $$ declare r jsonb; i int; begin
  for i in 1..6 loop
    r := public.live_create_game('G' || i, '[{"kind":"say","prompt":"x","accept":["oui"]}]', '{"names":"generated"}');
  end loop;
  insert into public._t_kv values ('code2', r->>'code');
  r := public.live_my_games();
  perform public._t_check((select count(*) from jsonb_array_elements(r) e where e->>'phase' <> 'final') = 5, 'at most five open: ' || r::text);
end $$;
reset role;
set role anon;
do $$ declare r jsonb; begin
  r := public.live_join((select v from public._t_kv where k = 'code2'), 'Whatever I typed');
  perform public._t_check((r->>'ok')::bool and r->>'nickname' <> 'Whatever I typed' and r->>'nickname' ~ '^\S+ \S+', 'generated name: ' || r::text);
end $$;
reset role;

-- ═══ Part 10: saved decks are private ═══
select public._t_as('c1000000-0000-4000-8000-000000000001');
set role authenticated;
insert into public.live_decks (title, questions) values ('Mine', '[{"kind":"say","prompt":"x","accept":["oui"]}]');
select public._t_expect_error($$insert into public.live_decks (title, questions) values ('Bad', '[{"kind":"say","prompt":"x","accept":[]}]')$$, 'check');
select public._t_expect_error($$insert into public.live_decks (owner_id, title, questions) values ('c1000000-0000-4000-8000-000000000002', 'Spoof', '[{"kind":"say","prompt":"x","accept":["oui"]}]')$$, 'row-level security');
do $$ begin perform public._t_check((select count(*) from public.live_decks) = 1, 'owner sees own deck'); end $$;
reset role;
select public._t_as('c1000000-0000-4000-8000-000000000002');
set role authenticated;
do $$ begin perform public._t_check((select count(*) from public.live_decks) = 0, 'other account sees no deck'); end $$;
update public.live_decks set title = 'Stolen';
reset role;
do $$ begin perform public._t_check((select title from public.live_decks) = 'Mine', 'other account cannot edit'); end $$;
set role anon;
select public._t_expect_error('select * from public.live_decks', 'permission denied');
reset role;

select 'ALL PASSED';
