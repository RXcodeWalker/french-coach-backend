/*
  # Classe Live — a live class quiz game (main repo docs/systems/classe-live.md)

  A host (any signed-in account, usually a teacher) projects a game; students join on their
  phones with a 6-digit code and a nickname — NO account — and answer by tapping a choice or by
  saying (or typing) the French. A live leaderboard runs on the board.

  ## Trust model
  - The database is the only source of truth. Every write is one of the SECURITY DEFINER
    functions below; no client role has any privilege on live_games / live_players /
    live_answers. Realtime (a Supabase Broadcast channel per game, sent by the clients) is only a
    "something changed, fetch again" nudge: a forged broadcast can cause an extra fetch, never a
    change of state or score.
  - The answer key never leaves the server before the reveal: live_player_state sends the prompt
    and the choices, never `answer`/`accept`, until the question is revealed.
  - A player is a row with a random secret (returned once by live_join, stored as sha256). Every
    player call presents (player id, secret); a kicked player's secret stops working.
  - Marking and timing are server-side: points use the server's clock (q_open_at → now()), a
    'say' answer is compared with the accepted answers after _live_norm (case, accents,
    punctuation, œ/æ and a few spoken fillers ignored; otherwise exact — a one-letter slip such as
    grand/grande is the point of a grammar question, so there is no typo tolerance).

  ## Scoring (spec §5)
  Correct: round(1000 × (1 − ½ × elapsed/duration)), so 500–1000. Wrong or none: 0.
  Streak bonus at the reveal: 100 × (correct answers in a row before this one), capped at 500.

  ## Lifecycle
  lobby → question(0) → reveal → scores → question(1) → … → reveal(last) → final.
  live_host_advance takes the version the host last saw, so a double click or a second host tab
  cannot skip a phase. A game takes joins until it is final, locked, or 12 hours idle.
*/

-- ── Helpers ───────────────────────────────────────────────────────────────────

-- The canonical form two answers are compared in. The main repo's
-- src/features/classeLive/norm.ts is a port (shared vectors: classe_live_test.sql ↔ norm.test.ts).
CREATE OR REPLACE FUNCTION public._live_norm(p text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT btrim(regexp_replace(
    regexp_replace(
      regexp_replace(
        lower(translate(
          replace(replace(replace(replace(coalesce(p, ''), 'œ', 'oe'), 'Œ', 'oe'), 'æ', 'ae'), 'Æ', 'ae'),
          'àâäáãåçéèêëíìîïñóòôöõúùûüýÿÀÂÄÁÃÅÇÉÈÊËÍÌÎÏÑÓÒÔÖÕÚÙÛÜÝŸ',
          'aaaaaaceeeeiiiinooooouuuuyyaaaaaaceeeeiiiinooooouuuuyy'
        )),
        '[^a-z0-9]+', ' ', 'g'),
      -- spoken fillers a recogniser may write around the answer
      '\m(euh|heu|hum|hmm|bah|ben)\M', ' ', 'g'),
    ' +', ' ', 'g'));
$$;

-- Is a question list well formed? Used by the live_decks CHECK and by live_create_game.
CREATE OR REPLACE FUNCTION public._live_questions_valid(q jsonb)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  e jsonb;
  c jsonb;
  n int;
BEGIN
  IF jsonb_typeof(q) IS DISTINCT FROM 'array' THEN RETURN false; END IF;
  n := jsonb_array_length(q);
  IF n < 1 OR n > 60 OR octet_length(q::text) > 120000 THEN RETURN false; END IF;
  FOR e IN SELECT value FROM jsonb_array_elements(q) LOOP
    IF jsonb_typeof(e) IS DISTINCT FROM 'object' THEN RETURN false; END IF;
    IF jsonb_typeof(e->'prompt') IS DISTINCT FROM 'string'
       OR char_length(btrim(e->>'prompt')) NOT BETWEEN 1 AND 200 THEN RETURN false; END IF;
    IF e ? 'note' AND (jsonb_typeof(e->'note') IS DISTINCT FROM 'string' OR char_length(e->>'note') > 240) THEN
      RETURN false;
    END IF;
    IF e->>'kind' = 'choice' THEN
      IF jsonb_typeof(e->'choices') IS DISTINCT FROM 'array'
         OR jsonb_array_length(e->'choices') NOT BETWEEN 2 AND 4 THEN RETURN false; END IF;
      FOR c IN SELECT value FROM jsonb_array_elements(e->'choices') LOOP
        IF jsonb_typeof(c) IS DISTINCT FROM 'string' OR char_length(btrim(c #>> '{}')) NOT BETWEEN 1 AND 120 THEN
          RETURN false;
        END IF;
      END LOOP;
      IF jsonb_typeof(e->'answer') IS DISTINCT FROM 'number'
         OR (e->>'answer')::numeric <> trunc((e->>'answer')::numeric)
         OR (e->>'answer')::numeric NOT BETWEEN 0 AND jsonb_array_length(e->'choices') - 1 THEN RETURN false; END IF;
    ELSIF e->>'kind' = 'say' THEN
      IF jsonb_typeof(e->'accept') IS DISTINCT FROM 'array'
         OR jsonb_array_length(e->'accept') NOT BETWEEN 1 AND 8 THEN RETURN false; END IF;
      FOR c IN SELECT value FROM jsonb_array_elements(e->'accept') LOOP
        IF jsonb_typeof(c) IS DISTINCT FROM 'string' OR char_length(c #>> '{}') > 120
           OR public._live_norm(c #>> '{}') = '' THEN RETURN false; END IF;
      END LOOP;
    ELSE
      RETURN false;
    END IF;
  END LOOP;
  RETURN true;
END;
$$;

-- A said/typed answer against a 'say' question's accepted answers (up to 5 recogniser alternatives).
CREATE OR REPLACE FUNCTION public._live_say_correct(p_accept jsonb, p_said text[])
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM unnest(coalesce(p_said, '{}'::text[])) AS s(t)
    JOIN jsonb_array_elements_text(p_accept) AS a(t)
      ON public._live_norm(a.t) = public._live_norm(s.t)
    WHERE public._live_norm(s.t) <> ''
  );
$$;

-- A nickname a class should not see on the board. Deliberately short: the host can also kick.
CREATE OR REPLACE FUNCTION public._live_name_blocked(p text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT replace(public._live_norm(p), ' ', '') ~
    '(fuck|fuk|shit|bitch|cunt|dick|cock|pussy|nigg|nigga|fag|slut|whore|rape|porn|penis|vagina|wank|twat|bollock|anal|nazi|hitler|merde|putain|pute|salop|connard|connass|encul|couille|niquer|nique|batard|bordel|chatte|enfoire|pede|tapette)';
$$;

-- ── Tables ────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS public.live_decks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 80),
  questions jsonb NOT NULL CHECK (public._live_questions_valid(questions)),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS live_decks_owner_idx ON public.live_decks (owner_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS public.live_games (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL CHECK (code ~ '^[1-9][0-9]{5}$'),
  host_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title text NOT NULL,
  questions jsonb NOT NULL,
  settings jsonb NOT NULL,
  phase text NOT NULL DEFAULT 'lobby' CHECK (phase IN ('lobby', 'question', 'reveal', 'scores', 'final')),
  q_index int NOT NULL DEFAULT -1,
  q_open_at timestamptz,
  q_ends_at timestamptz,
  version int NOT NULL DEFAULT 1,
  locked boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz
);
CREATE INDEX IF NOT EXISTS live_games_code_idx ON public.live_games (code) WHERE ended_at IS NULL;
CREATE INDEX IF NOT EXISTS live_games_host_idx ON public.live_games (host_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.live_players (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  game_id uuid NOT NULL REFERENCES public.live_games(id) ON DELETE CASCADE,
  nickname text NOT NULL,
  secret_hash text NOT NULL,
  score int NOT NULL DEFAULT 0,
  streak int NOT NULL DEFAULT 0,
  prev_rank int,
  kicked boolean NOT NULL DEFAULT false,
  joined_at timestamptz NOT NULL DEFAULT now(),
  last_seen timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS live_players_game_idx ON public.live_players (game_id);
CREATE UNIQUE INDEX IF NOT EXISTS live_players_name_idx
  ON public.live_players (game_id, lower(nickname)) WHERE NOT kicked;

CREATE TABLE IF NOT EXISTS public.live_answers (
  player_id uuid NOT NULL REFERENCES public.live_players(id) ON DELETE CASCADE,
  q_index int NOT NULL,
  game_id uuid NOT NULL REFERENCES public.live_games(id) ON DELETE CASCADE,
  choice int,
  said text,
  spoken boolean NOT NULL DEFAULT false,
  correct boolean NOT NULL,
  points int NOT NULL DEFAULT 0,
  bonus int NOT NULL DEFAULT 0,
  ms int NOT NULL,
  answered_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (player_id, q_index)
);
CREATE INDEX IF NOT EXISTS live_answers_game_idx ON public.live_answers (game_id, q_index);

ALTER TABLE public.live_decks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.live_games ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.live_players ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.live_answers ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.live_games, public.live_players, public.live_answers FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.live_decks FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.live_decks TO authenticated;

DROP POLICY IF EXISTS live_decks_owner ON public.live_decks;
CREATE POLICY live_decks_owner ON public.live_decks
  FOR ALL TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE OR REPLACE FUNCTION public._live_decks_touch()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  NEW.updated_at := now();
  NEW.owner_id := OLD.owner_id;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS live_decks_touch ON public.live_decks;
CREATE TRIGGER live_decks_touch BEFORE UPDATE ON public.live_decks
  FOR EACH ROW EXECUTE FUNCTION public._live_decks_touch();

-- A host keeps at most 50 saved decks.
CREATE OR REPLACE FUNCTION public._live_decks_cap()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  IF (SELECT count(*) FROM public.live_decks WHERE owner_id = NEW.owner_id) >= 50 THEN
    RAISE EXCEPTION 'live_deck_limit' USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS live_decks_cap ON public.live_decks;
CREATE TRIGGER live_decks_cap BEFORE INSERT ON public.live_decks
  FOR EACH ROW EXECUTE FUNCTION public._live_decks_cap();

-- ── Internal: ranks, question views, phase moves ──────────────────────────────

-- The public part of a question: never the answer key.
CREATE OR REPLACE FUNCTION public._live_question_public(g public.live_games)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT CASE WHEN g.q_index < 0 OR g.q_index >= jsonb_array_length(g.questions) THEN NULL ELSE
    jsonb_build_object(
      'index', g.q_index,
      'kind', g.questions->g.q_index->>'kind',
      'prompt', g.questions->g.q_index->>'prompt',
      'choices', CASE WHEN g.questions->g.q_index->>'kind' = 'choice' THEN g.questions->g.q_index->'choices' END,
      'openAt', g.q_open_at,
      'endsAt', g.q_ends_at
    )
  END;
$$;

-- The answer key of the current question, for after the reveal.
CREATE OR REPLACE FUNCTION public._live_question_key(g public.live_games)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT CASE WHEN g.q_index < 0 OR g.q_index >= jsonb_array_length(g.questions) THEN NULL ELSE
    jsonb_build_object(
      'answer', CASE WHEN g.questions->g.q_index->>'kind' = 'choice' THEN g.questions->g.q_index->'answer' END,
      'accept', CASE WHEN g.questions->g.q_index->>'kind' = 'say' THEN g.questions->g.q_index->'accept' END,
      'note', g.questions->g.q_index->>'note'
    )
  END;
$$;

CREATE OR REPLACE FUNCTION public._live_open_question(p_game uuid, p_index int)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
  v_secs int;
BEGIN
  SELECT * INTO g FROM public.live_games WHERE id = p_game;
  v_secs := CASE WHEN g.questions->p_index->>'kind' = 'say'
                 THEN (g.settings->>'saySeconds')::int ELSE (g.settings->>'choiceSeconds')::int END;
  -- Three seconds to read the question on the board before answers open.
  UPDATE public.live_games
     SET phase = 'question', q_index = p_index,
         q_open_at = now() + interval '3 seconds',
         q_ends_at = now() + interval '3 seconds' + make_interval(secs => v_secs)
   WHERE id = p_game;
END;
$$;

-- Score the current question: streak bonus, streaks, totals. Called once per question (the
-- callers move the phase on in the same transaction).
CREATE OR REPLACE FUNCTION public._live_reveal(p_game uuid)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_idx int;
BEGIN
  SELECT q_index INTO v_idx FROM public.live_games WHERE id = p_game;
  UPDATE public.live_players p SET prev_rank = r.rk
    FROM (SELECT id, rank() OVER (ORDER BY score DESC) AS rk
            FROM public.live_players WHERE game_id = p_game AND NOT kicked) r
   WHERE p.id = r.id;
  UPDATE public.live_answers a SET bonus = least(500, 100 * p.streak)
    FROM public.live_players p
   WHERE a.player_id = p.id AND a.game_id = p_game AND a.q_index = v_idx AND a.correct;
  UPDATE public.live_players p
     SET score = p.score + coalesce(a.points + a.bonus, 0),
         streak = CASE WHEN a.correct THEN p.streak + 1 ELSE 0 END
    FROM public.live_players p2
    LEFT JOIN public.live_answers a ON a.player_id = p2.id AND a.q_index = v_idx AND a.correct
   WHERE p.id = p2.id AND p2.game_id = p_game AND NOT p2.kicked;
  UPDATE public.live_games SET phase = 'reveal' WHERE id = p_game;
END;
$$;

CREATE OR REPLACE FUNCTION public._live_leaderboard(p_game uuid, p_limit int)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT coalesce(jsonb_agg(x ORDER BY (x->>'rank')::int, x->>'nickname'), '[]'::jsonb)
  FROM (
    SELECT jsonb_build_object('nickname', nickname, 'score', score, 'rank', rk) AS x
    FROM (SELECT nickname, score, rank() OVER (ORDER BY score DESC) AS rk
            FROM public.live_players WHERE game_id = p_game AND NOT kicked) r
    ORDER BY rk, nickname
    LIMIT p_limit
  ) t;
$$;

-- ── Host: create a game ───────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.live_create_game(p_title text, p_questions jsonb, p_settings jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  me uuid := auth.uid();
  v_code text;
  v_id uuid;
  v_settings jsonb;
  v_choice int;
  v_say int;
  v_tries int := 0;
BEGIN
  IF me IS NULL THEN RAISE EXCEPTION 'not_signed_in' USING ERRCODE = '28000'; END IF;
  IF p_title IS NULL OR char_length(btrim(p_title)) NOT BETWEEN 1 AND 80 THEN
    RAISE EXCEPTION 'live_bad_title' USING ERRCODE = '22023';
  END IF;
  IF NOT public._live_questions_valid(p_questions) THEN
    RAISE EXCEPTION 'live_bad_questions' USING ERRCODE = '22023';
  END IF;
  v_choice := CASE WHEN jsonb_typeof(p_settings->'choiceSeconds') = 'number'
                   THEN greatest(5, least(120, (p_settings->>'choiceSeconds')::numeric::int)) ELSE 20 END;
  v_say := CASE WHEN jsonb_typeof(p_settings->'saySeconds') = 'number'
                THEN greatest(5, least(180, (p_settings->>'saySeconds')::numeric::int)) ELSE 30 END;
  v_settings := jsonb_build_object(
    'choiceSeconds', v_choice,
    'saySeconds', v_say,
    'names', CASE WHEN p_settings->>'names' = 'generated' THEN 'generated' ELSE 'free' END
  );

  -- One host runs at most five open games: a sixth closes the oldest.
  UPDATE public.live_games SET phase = 'final', ended_at = now(), version = version + 1, updated_at = now()
   WHERE id IN (SELECT id FROM public.live_games WHERE host_id = me AND ended_at IS NULL
                ORDER BY created_at DESC OFFSET 4);

  LOOP
    v_tries := v_tries + 1;
    v_code := (100000 + floor(random() * 900000))::int::text;
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.live_games
       WHERE code = v_code AND ended_at IS NULL AND updated_at > now() - interval '1 day');
    IF v_tries > 50 THEN RAISE EXCEPTION 'live_no_code'; END IF;
  END LOOP;

  INSERT INTO public.live_games (code, host_id, title, questions, settings)
  VALUES (v_code, me, btrim(p_title), p_questions, v_settings)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'gameId', v_id, 'code', v_code);
END;
$$;

-- ── Players ───────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public._live_generated_name(p_game uuid)
RETURNS text
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  nouns text[] := ARRAY['Croissant','Macaron','Escargot','Camembert','Éclair','Brioche','Baguette','Crêpe',
                        'Fromage','Chocolat','Soufflé','Gâteau','Bonbon','Chamois','Hibou','Renard','Lapin',
                        'Dauphin','Panda','Koala','Pingouin','Papillon','Hérisson','Écureuil'];
  adjs text[] := ARRAY['Rapide','Magique','Calme','Célèbre','Drôle','Énorme','Fantastique','Sympa','Mystique',
                       'Héroïque','Sage','Libre','Agile','Habile','Brave','Fidèle','Rouge','Jaune','Rose',
                       'Comique','Unique','Solide','Timide','Électrique'];
  v text;
  i int := 0;
BEGIN
  LOOP
    v := nouns[1 + floor(random() * array_length(nouns, 1))::int] || ' ' ||
         adjs[1 + floor(random() * array_length(adjs, 1))::int];
    IF i > 8 THEN v := v || ' ' || (2 + floor(random() * 98))::int; END IF;
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.live_players
                           WHERE game_id = p_game AND NOT kicked AND lower(nickname) = lower(v));
    i := i + 1;
    IF i > 40 THEN RAISE EXCEPTION 'live_full'; END IF;
  END LOOP;
  RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION public.live_join(p_code text, p_nickname text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
  v_name text;
  v_secret text;
  v_id uuid;
BEGIN
  SELECT * INTO g FROM public.live_games
   WHERE code = btrim(coalesce(p_code, '')) AND ended_at IS NULL AND updated_at > now() - interval '12 hours'
   ORDER BY created_at DESC LIMIT 1
   FOR SHARE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'no_game'); END IF;
  IF g.locked THEN RETURN jsonb_build_object('ok', false, 'error', 'locked'); END IF;
  IF (SELECT count(*) FROM public.live_players WHERE game_id = g.id AND NOT kicked) >= 250 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'full');
  END IF;

  IF g.settings->>'names' = 'generated' THEN
    v_name := public._live_generated_name(g.id);
  ELSE
    v_name := btrim(regexp_replace(regexp_replace(coalesce(p_nickname, ''), '[[:cntrl:]]', '', 'g'), '\s+', ' ', 'g'));
    IF char_length(v_name) NOT BETWEEN 1 AND 20 OR public._live_norm(v_name) = '' THEN
      RETURN jsonb_build_object('ok', false, 'error', 'bad_name');
    END IF;
    IF public._live_name_blocked(v_name) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'blocked_name');
    END IF;
    IF EXISTS (SELECT 1 FROM public.live_players WHERE game_id = g.id AND NOT kicked AND lower(nickname) = lower(v_name)) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'name_taken');
    END IF;
  END IF;

  v_secret := encode(extensions.gen_random_bytes(24), 'hex');
  BEGIN
    INSERT INTO public.live_players (game_id, nickname, secret_hash)
    VALUES (g.id, v_name, encode(extensions.digest(v_secret, 'sha256'), 'hex'))
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    RETURN jsonb_build_object('ok', false, 'error', 'name_taken');
  END;
  RETURN jsonb_build_object('ok', true, 'gameId', g.id, 'playerId', v_id, 'secret', v_secret, 'nickname', v_name);
END;
$$;

CREATE OR REPLACE FUNCTION public._live_player(p_player uuid, p_secret text)
RETURNS public.live_players
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT * FROM public.live_players
   WHERE id = p_player AND secret_hash = encode(extensions.digest(coalesce(p_secret, ''), 'sha256'), 'hex');
$$;

CREATE OR REPLACE FUNCTION public.live_player_state(p_player uuid, p_secret text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  p public.live_players;
  g public.live_games;
  a public.live_answers;
  v_rank int;
  v_players int;
  v_ahead jsonb;
  v_out jsonb;
  v_revealed boolean;
BEGIN
  p := public._live_player(p_player, p_secret);
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'not_found'); END IF;
  IF p.kicked THEN RETURN jsonb_build_object('ok', false, 'error', 'kicked'); END IF;
  SELECT * INTO g FROM public.live_games WHERE id = p.game_id;
  IF p.last_seen < now() - interval '5 seconds' THEN
    UPDATE public.live_players SET last_seen = now() WHERE id = p.id;
  END IF;

  SELECT rk, cnt INTO v_rank, v_players FROM (
    SELECT id, rank() OVER (ORDER BY score DESC) AS rk, count(*) OVER () AS cnt
      FROM public.live_players WHERE game_id = g.id AND NOT kicked) r
   WHERE r.id = p.id;
  SELECT jsonb_build_object('nickname', nickname, 'gap', score - p.score) INTO v_ahead
    FROM public.live_players
   WHERE game_id = g.id AND NOT kicked AND score > p.score
   ORDER BY score ASC, joined_at ASC LIMIT 1;

  SELECT * INTO a FROM public.live_answers WHERE player_id = p.id AND q_index = g.q_index;
  v_revealed := g.phase IN ('reveal', 'scores', 'final');

  v_out := jsonb_build_object(
    'ok', true,
    'serverNow', now(),
    'phase', g.phase,
    'version', g.version,
    'title', g.title,
    'code', g.code,
    'total', jsonb_array_length(g.questions),
    'me', jsonb_build_object('nickname', p.nickname, 'score', p.score, 'streak', p.streak,
                             'rank', v_rank, 'prevRank', p.prev_rank, 'players', v_players, 'ahead', v_ahead),
    'question', CASE WHEN g.phase = 'lobby' THEN NULL ELSE public._live_question_public(g) END,
    'myAnswer', CASE WHEN a.player_id IS NULL THEN NULL ELSE
      jsonb_build_object('choice', a.choice, 'said', a.said, 'spoken', a.spoken,
        'correct', CASE WHEN v_revealed THEN a.correct END,
        'points', CASE WHEN v_revealed THEN a.points END,
        'bonus', CASE WHEN v_revealed THEN a.bonus END) END,
    'key', CASE WHEN v_revealed AND g.phase <> 'final' THEN public._live_question_key(g) END,
    'podium', CASE WHEN g.phase = 'final' THEN public._live_leaderboard(g.id, 3) END
  );
  RETURN v_out;
END;
$$;

CREATE OR REPLACE FUNCTION public.live_submit(
  p_player uuid, p_secret text, p_index int, p_choice int, p_said text[], p_spoken boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  p public.live_players;
  g public.live_games;
  q jsonb;
  v_said text[];
  v_correct boolean;
  v_ms int;
  v_dur numeric;
  v_points int := 0;
  v_best text;
BEGIN
  p := public._live_player(p_player, p_secret);
  IF p.id IS NULL OR p.kicked THEN RETURN jsonb_build_object('ok', false, 'error', 'not_found'); END IF;
  -- FOR SHARE: a reveal (FOR UPDATE) waits for answers already in flight, and vice versa.
  SELECT * INTO g FROM public.live_games WHERE id = p.game_id FOR SHARE;
  IF g.phase <> 'question' OR g.q_index <> p_index THEN
    RETURN jsonb_build_object('ok', false, 'error', 'closed');
  END IF;
  IF now() < g.q_open_at - interval '500 milliseconds' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'not_open');
  END IF;
  -- 1.5 s of grace for the network; the host normally reveals at the deadline.
  IF now() > g.q_ends_at + interval '1500 milliseconds' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'closed');
  END IF;
  IF EXISTS (SELECT 1 FROM public.live_answers WHERE player_id = p.id AND q_index = p_index) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'already');
  END IF;

  q := g.questions->p_index;
  IF q->>'kind' = 'choice' THEN
    IF p_choice IS NULL OR p_choice < 0 OR p_choice >= jsonb_array_length(q->'choices') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'bad_answer');
    END IF;
    v_correct := p_choice = (q->>'answer')::int;
  ELSE
    SELECT coalesce(array_agg(left(t, 200)), '{}') INTO v_said
      FROM (SELECT t FROM unnest(coalesce(p_said, '{}'::text[])) AS u(t) WHERE btrim(t) <> '' LIMIT 5) s;
    IF cardinality(v_said) = 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'bad_answer'); END IF;
    v_correct := public._live_say_correct(q->'accept', v_said);
    -- Keep the alternative that matched, else the recogniser's first guess.
    SELECT s INTO v_best FROM unnest(v_said) AS s
     WHERE public._live_say_correct(q->'accept', ARRAY[s]) LIMIT 1;
    v_best := coalesce(v_best, v_said[1]);
  END IF;

  v_ms := greatest(0, (extract(epoch FROM (now() - g.q_open_at)) * 1000)::int);
  v_dur := greatest(1, extract(epoch FROM (g.q_ends_at - g.q_open_at)) * 1000);
  IF v_correct THEN
    v_points := round(1000 * (1 - 0.5 * least(1, v_ms / v_dur)))::int;
  END IF;

  INSERT INTO public.live_answers (player_id, q_index, game_id, choice, said, spoken, correct, points, ms)
  VALUES (p.id, p_index, g.id, CASE WHEN q->>'kind' = 'choice' THEN p_choice END, v_best,
          coalesce(p_spoken, false) AND q->>'kind' = 'say', v_correct, v_points, v_ms)
  ON CONFLICT (player_id, q_index) DO NOTHING;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- A player leaves (or a phone hands the seat back). Their answers stay in the report.
CREATE OR REPLACE FUNCTION public.live_leave(p_player uuid, p_secret text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  p public.live_players;
BEGIN
  p := public._live_player(p_player, p_secret);
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok', true); END IF;
  UPDATE public.live_players SET kicked = true, secret_hash = 'left' WHERE id = p.id;
  RETURN jsonb_build_object('ok', true);
END;
$$;

-- ── Host: state and moves ─────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public._live_hosted(p_game uuid)
RETURNS public.live_games
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
BEGIN
  SELECT * INTO g FROM public.live_games WHERE id = p_game AND host_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'live_not_found' USING ERRCODE = 'P0002'; END IF;
  RETURN g;
END;
$$;

CREATE OR REPLACE FUNCTION public.live_host_state(p_game uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
  v_players jsonb;
  v_counts jsonb;
  v_answered int;
  v_correct int;
  v_common jsonb;
  v_revealed boolean;
BEGIN
  SELECT * INTO g FROM public.live_games WHERE id = p_game AND host_id = auth.uid();
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'not_found'); END IF;
  v_revealed := g.phase IN ('reveal', 'scores', 'final');

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 'nickname', p.nickname, 'score', p.score, 'streak', p.streak,
           'rank', p.rk, 'prevRank', p.prev_rank,
           'answered', a.player_id IS NOT NULL,
           'connected', p.last_seen > now() - interval '25 seconds',
           'gained', CASE WHEN v_revealed AND a.correct THEN a.points + a.bonus ELSE 0 END)
           ORDER BY p.rk, p.joined_at), '[]'::jsonb)
    INTO v_players
    FROM (SELECT *, rank() OVER (ORDER BY score DESC) AS rk
            FROM public.live_players WHERE game_id = g.id AND NOT kicked) p
    LEFT JOIN public.live_answers a ON a.player_id = p.id AND a.q_index = g.q_index;

  SELECT count(*), count(*) FILTER (WHERE correct) INTO v_answered, v_correct
    FROM public.live_answers a JOIN public.live_players p ON p.id = a.player_id AND NOT p.kicked
   WHERE a.game_id = g.id AND a.q_index = g.q_index;

  IF g.q_index >= 0 AND g.questions->g.q_index->>'kind' = 'choice' THEN
    SELECT jsonb_agg(coalesce(c.n, 0) ORDER BY i) INTO v_counts
      FROM generate_series(0, jsonb_array_length(g.questions->g.q_index->'choices') - 1) AS i
      LEFT JOIN (SELECT a.choice, count(*) AS n FROM public.live_answers a
                   JOIN public.live_players p ON p.id = a.player_id AND NOT p.kicked
                  WHERE a.game_id = g.id AND a.q_index = g.q_index GROUP BY a.choice) c ON c.choice = i;
  ELSIF v_revealed AND g.q_index >= 0 THEN
    -- The most common wrong answers, for the board's "Common slips" (shown on request).
    SELECT coalesce(jsonb_agg(jsonb_build_object('text', t, 'count', n) ORDER BY n DESC, t), '[]'::jsonb)
      INTO v_common
      FROM (SELECT min(a.said) AS t, count(*) AS n FROM public.live_answers a
              JOIN public.live_players p ON p.id = a.player_id AND NOT p.kicked
             WHERE a.game_id = g.id AND a.q_index = g.q_index AND NOT a.correct AND a.said IS NOT NULL
             GROUP BY public._live_norm(a.said) ORDER BY count(*) DESC LIMIT 4) s;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'serverNow', now(),
    'gameId', g.id,
    'code', g.code,
    'title', g.title,
    'phase', g.phase,
    'version', g.version,
    'locked', g.locked,
    'settings', g.settings,
    'total', jsonb_array_length(g.questions),
    'question', public._live_question_public(g),
    'key', public._live_question_key(g),
    'players', v_players,
    'answered', v_answered,
    'correct', CASE WHEN v_revealed THEN v_correct END,
    'counts', CASE WHEN v_revealed THEN v_counts END,
    'commonSlips', v_common
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.live_host_advance(p_game uuid, p_version int)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
  n int;
BEGIN
  g := public._live_hosted(p_game);
  -- Someone (a second tab, a double click) already moved the game on: just report the state.
  IF g.version <> p_version OR g.phase = 'final' THEN RETURN public.live_host_state(p_game); END IF;
  n := jsonb_array_length(g.questions);
  IF g.phase = 'lobby' THEN
    PERFORM public._live_open_question(g.id, 0);
  ELSIF g.phase = 'question' THEN
    PERFORM public._live_reveal(g.id);
  ELSIF g.phase = 'reveal' THEN
    IF g.q_index >= n - 1 THEN
      UPDATE public.live_games SET phase = 'final', ended_at = now() WHERE id = g.id;
    ELSE
      UPDATE public.live_games SET phase = 'scores' WHERE id = g.id;
    END IF;
  ELSIF g.phase = 'scores' THEN
    PERFORM public._live_open_question(g.id, g.q_index + 1);
  END IF;
  UPDATE public.live_games SET version = version + 1, updated_at = now() WHERE id = g.id;
  RETURN public.live_host_state(p_game);
END;
$$;

-- End now: a question still open is scored first, then the podium.
CREATE OR REPLACE FUNCTION public.live_host_end(p_game uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
BEGIN
  g := public._live_hosted(p_game);
  IF g.phase = 'final' THEN RETURN public.live_host_state(p_game); END IF;
  IF g.phase = 'question' THEN PERFORM public._live_reveal(g.id); END IF;
  UPDATE public.live_games SET phase = 'final', ended_at = now(), version = version + 1, updated_at = now()
   WHERE id = g.id;
  RETURN public.live_host_state(p_game);
END;
$$;

CREATE OR REPLACE FUNCTION public.live_host_kick(p_game uuid, p_player uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
BEGIN
  g := public._live_hosted(p_game);
  UPDATE public.live_players SET kicked = true WHERE id = p_player AND game_id = g.id;
  UPDATE public.live_games SET version = version + 1, updated_at = now() WHERE id = g.id;
  RETURN public.live_host_state(p_game);
END;
$$;

CREATE OR REPLACE FUNCTION public.live_host_set_locked(p_game uuid, p_locked boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
BEGIN
  g := public._live_hosted(p_game);
  UPDATE public.live_games SET locked = coalesce(p_locked, false), updated_at = now() WHERE id = g.id;
  RETURN public.live_host_state(p_game);
END;
$$;

CREATE OR REPLACE FUNCTION public.live_host_delete(p_game uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  PERFORM public._live_hosted(p_game);
  DELETE FROM public.live_games WHERE id = p_game;
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.live_my_games()
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'gameId', g.id, 'code', g.code, 'title', g.title, 'phase', g.phase,
           'createdAt', g.created_at, 'endedAt', g.ended_at,
           'total', jsonb_array_length(g.questions),
           'players', (SELECT count(*) FROM public.live_players p WHERE p.game_id = g.id AND NOT p.kicked))
           ORDER BY g.created_at DESC), '[]'::jsonb)
  FROM (SELECT * FROM public.live_games WHERE host_id = auth.uid() ORDER BY created_at DESC LIMIT 30) g;
$$;

-- The teacher's report: every question with the class's answers, every player with theirs.
CREATE OR REPLACE FUNCTION public.live_host_report(p_game uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  g public.live_games;
  v_questions jsonb;
  v_players jsonb;
BEGIN
  SELECT * INTO g FROM public.live_games WHERE id = p_game AND host_id = auth.uid();
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'not_found'); END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'index', i,
           'kind', g.questions->i->>'kind',
           'prompt', g.questions->i->>'prompt',
           'choices', g.questions->i->'choices',
           'answer', g.questions->i->'answer',
           'accept', g.questions->i->'accept',
           'note', g.questions->i->>'note',
           'asked', i <= g.q_index,
           'answered', coalesce(s.answered, 0),
           'correct', coalesce(s.correct, 0),
           'spoken', coalesce(s.spoken, 0),
           'avgMs', s.avg_ms,
           'counts', s.counts,
           'slips', s.slips)
           ORDER BY i), '[]'::jsonb)
    INTO v_questions
    FROM generate_series(0, jsonb_array_length(g.questions) - 1) AS i
    LEFT JOIN LATERAL (
      SELECT count(*) AS answered,
             count(*) FILTER (WHERE a.correct) AS correct,
             count(*) FILTER (WHERE a.spoken) AS spoken,
             round(avg(a.ms))::int AS avg_ms,
             CASE WHEN g.questions->i->>'kind' = 'choice' THEN (
               SELECT jsonb_agg((SELECT count(*) FROM public.live_answers b
                                  JOIN public.live_players bp ON bp.id = b.player_id AND NOT bp.kicked
                                  WHERE b.game_id = g.id AND b.q_index = i AND b.choice = k) ORDER BY k)
                 FROM generate_series(0, jsonb_array_length(g.questions->i->'choices') - 1) AS k) END AS counts,
             (SELECT coalesce(jsonb_agg(jsonb_build_object('text', t, 'count', n) ORDER BY n DESC, t), '[]'::jsonb)
                FROM (SELECT min(b.said) AS t, count(*) AS n FROM public.live_answers b
                        JOIN public.live_players bp ON bp.id = b.player_id AND NOT bp.kicked
                       WHERE b.game_id = g.id AND b.q_index = i AND NOT b.correct AND b.said IS NOT NULL
                       GROUP BY public._live_norm(b.said) ORDER BY count(*) DESC LIMIT 5) x) AS slips
        FROM public.live_answers a
        JOIN public.live_players p ON p.id = a.player_id AND NOT p.kicked
       WHERE a.game_id = g.id AND a.q_index = i
    ) s ON true;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'nickname', p.nickname, 'score', p.score, 'rank', p.rk,
           'answers', (SELECT coalesce(jsonb_agg(jsonb_build_object(
                          'index', a.q_index, 'correct', a.correct, 'points', a.points + a.bonus,
                          'ms', a.ms, 'choice', a.choice, 'said', a.said, 'spoken', a.spoken) ORDER BY a.q_index), '[]'::jsonb)
                         FROM public.live_answers a WHERE a.player_id = p.id))
           ORDER BY p.rk, p.nickname), '[]'::jsonb)
    INTO v_players
    FROM (SELECT *, rank() OVER (ORDER BY score DESC) AS rk
            FROM public.live_players WHERE game_id = g.id AND NOT kicked) p;

  RETURN jsonb_build_object('ok', true, 'gameId', g.id, 'title', g.title, 'code', g.code,
    'createdAt', g.created_at, 'endedAt', g.ended_at, 'phase', g.phase,
    'questions', v_questions, 'players', v_players);
END;
$$;

-- ── Grants ────────────────────────────────────────────────────────────────────
-- Internal helpers: no client role (Supabase grants EXECUTE on new functions to anon and
-- authenticated by default, so PUBLIC alone is not enough).
REVOKE EXECUTE ON FUNCTION public._live_norm(text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public._live_questions_valid(jsonb) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public._live_say_correct(jsonb, text[]) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_name_blocked(text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_decks_touch() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_decks_cap() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_question_public(public.live_games) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_question_key(public.live_games) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_open_question(uuid, int) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_reveal(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_leaderboard(uuid, int) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_generated_name(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_player(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public._live_hosted(uuid) FROM PUBLIC, anon, authenticated;
-- The live_decks CHECK runs as the inserting role (both are pure functions of their argument).
GRANT EXECUTE ON FUNCTION public._live_questions_valid(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public._live_norm(text) TO authenticated;

-- Players: no account needed.
REVOKE EXECUTE ON FUNCTION public.live_join(text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.live_player_state(uuid, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.live_submit(uuid, text, int, int, text[], boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.live_leave(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.live_join(text, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.live_player_state(uuid, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.live_submit(uuid, text, int, int, text[], boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.live_leave(uuid, text) TO anon, authenticated;

-- Hosts: signed-in accounts only.
REVOKE EXECUTE ON FUNCTION public.live_create_game(text, jsonb, jsonb) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_state(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_advance(uuid, int) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_end(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_kick(uuid, uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_set_locked(uuid, boolean) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_delete(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_my_games() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.live_host_report(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.live_create_game(text, jsonb, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_state(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_advance(uuid, int) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_end(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_kick(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_set_locked(uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_delete(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_my_games() TO authenticated;
GRANT EXECUTE ON FUNCTION public.live_host_report(uuid) TO authenticated;
