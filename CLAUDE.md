# CLAUDE.md — backend/

**This is a separate git repository** (own remote, own `.gitignore`) from the main app repo
that references it. The main repo's git history is no safety net here.

- Before editing: run `git -C backend status` from the main repo (or `git status` from here)
  and expect clean. **Every commit made here must be followed by `git push` in the same
  turn — no exceptions.** The main repo's commits (and its own push) don't cover this
  directory, so a commit left unpushed here is silently invisible everywhere else.
- Migrations live in `backend/supabase/migrations/`, read in date order as the only in-repo
  record of the deployed schema. `backend/supabase/tests/*.test.mjs` is the executable spec of
  the privileged RPC contracts — run against a **local** `npx supabase start` stack only, never
  the hosted project.
- `evaluator_service.py` is a legacy, unreached Cambridge scorer (zero callers from `src/` in
  the main repo) with its own unsourced rubric — see the main repo's
  `docs/decisions/0003-node-engine-is-the-authoritative-scorer.md`. Do not "fix" its rubric to
  match the main repo's `rubric.ts`; that's a separate decision, not a documentation or routine
  change.
- **Admin = the `admin` role AND an allow-listed email** (`lib/auth.py`'s `is_admin_payload`; env `ADMIN_EMAILS`,
  default the owner `omjhamvar29@gmail.com`; fails closed). `require_admin` and the exam-pronunciation `admin` mode both use
  it, and the SQL `is_admin()` (migration `20261102090000`) repeats the email — change all of them together. Never
  check `app_metadata.role` alone.
- Its own CI runs pytest; there is no frontend CI here.
- A guest's id and slowapi's address bucket come from `lib/guest.py`'s `client_ip`: the X-Forwarded-For entry
  `TRUSTED_PROXY_HOPS` (default 1) places from the right, never the first hop (the caller writes it). slowapi
  keys on the verified user id first (`main._rate_limit_key`).
- **Text chat goes through `lib/chat_client.py`, never a raw `AsyncGroq`/`AsyncOpenAI` built at a call site.**
  With `FEATHERLESS_API_KEY` set, `main.get_groq()` (and `exam_controller._get_groq()`) return a `ChatRouter`:
  Groq first by default, Featherless when Groq can't serve (`should_fall_back`: 429/413/auth/credits/5xx/network,
  never an ordinary 400); `CHAT_PROVIDER=featherless` flips the order, `groq` turns Featherless off. Each provider
  sends its own model and reasoning effort, so call sites keep passing `GROQ_MODEL`. The `groq` names
  (`get_groq`, `_call_groq`, the frontend's `'groq'` engine) now mean that chat slot; `modelUsed` says which
  provider answered (`chat_client.served_label`). `.audio` is always Groq Whisper (Featherless has no STT).
  Featherless is ~145 tokens/s (9-20 s per full feedback): keep `AI_PROVIDER_TIMEOUT_SEC` (40) below the main
  repo's `ENGINE_TIMEOUT_MS.groq` (45 s). Specs: `tests/test_chat_client.py`.
- Every Groq/Gemini/Featherless model ID, Whisper included, comes from `lib/model_config.py` (env var with a fallback
  default there, nowhere else): `GROQ_WHISPER_MODEL` (default `whisper-large-v3`) is what
  `main._groq_whisper` sends, so never put a literal model string in a call site. `/api/transcribe`
  charges a quota feature chosen by its `purpose` form field (`learn` → `learn_transcribe`,
  `exam_turn` → `exam_turn_transcribe`, `junior` → `junior_transcribe`, default `transcribe`); any new feature must be seeded in
  `ai_quota_limits` by a migration first (FK), and `lib/guest.py`'s `_AUDIO_FEATURES` must list it so
  guests keep the audio backstop.
- Groq's on_demand tier refuses (413 "Request too large") any call whose prompt + `max_tokens` is over its
  8,000 tokens-per-minute limit, before the model runs. Check that sum before raising a Groq token budget:
  the one-call Learn ladder prompt (`learn-prompt-v9`) reached ~8,150 on six-ladder questions, one reason the
  ladder became a separate small checklist call (`LADDER_CHECK_ANSWER_TOKENS`, ~3,500 per request).
- Sentry lives in `lib/observability.py` (no-op without `SENTRY_DSN`; initialised at the top of
  `main.py`). 5xx responses are reported by the FastAPI integration; a provider's final failure by
  `_log_provider_failure` (pass `report=False` for a retry or when raising a 5xx `HTTPException
  from exc`); a failure inside a stream by `capture_route_error`. `log.error` is a breadcrumb, not
  an issue. Expected 4xx never report. Request bodies and frame locals are never sent.
- `POST /api/native-voice` (`routers/native_voice.py`, Pronunciation Lab Stage 4b) is the only place Azure
  **text-to-speech** runs at request time: it writes an AI-corrected sentence once into the public `tts-audio`
  bucket at `lib/voice_key.py`'s path — a port of the main repo's `src/services/tts/voiceKey.ts`; change neither
  without the other (vectors in `data/tts/voice_key_vectors.json`, checked by both repos' tests). It charges
  `native_voice` (20/day) and meters characters in `azure_tts_usage` against `azure_tts_budget.cap_characters`
  (50k/month — F0's 500k is shared with the "Record voices" workflow); a file already in the bucket costs nothing.
- `POST /api/pronunciation` charges `pronunciation_lab` (30/day, migration `20261029090000`) instead of `pronunciation`
  when the client sends `source=lab` on a **scripted** take (Pronunciation Lab: sentence takes, focus-word drills, monthly
  check); freeform and every other source keep `pronunciation`. Charged before its Whisper call (as is `/api/feedback` with
  audio, keyed on the recording's digest), given back on a cache hit, no speech, failure or no verdict, and the
  feature names stay string literals at the call sites (`test_quota_features_seeded` collects them). Read-only
  `GET /api/pronunciation/allowance` (in `main.py`, beside `/api/learn/allowance`) → `{limit, used, remaining, resetsAt}`.
- `scripts/probe_lab_calibration.py` (+ pure helpers in `services/pronunciation/lab_calibration.py`) records the Pronunciation Lab's
  §7 calibration fixtures: the production **scripted** Azure request on real recordings, metered as ledger source `probe`, written to
  `tests/fixtures/pronunciation_lab_calibration/` (no audio). That folder is the evidence the main repo's `gate.test.ts` reads, so only
  real, honestly recorded sets belong in it — use `--out-dir` for practice or synthetic runs.
- **Premium billing is Stripe, in `routers/billing.py` (migration `20261104230000`).** Only the Stripe webhook (signature =
  `STRIPE_WEBHOOK_SECRET`, raw body) and the signed-in `/sync` / `/cancel-for-deletion` routes write `billing_*` rows, always from a
  subscription **re-read from Stripe** — never trust an event payload's status or a browser's user id; the account link is the
  `user_id` metadata written at Checkout, outranked by `billing_customers`. Premium only raises limits: `consume_ai_quota` uses
  `ai_quota_limits.premium_daily_limit` (NULL = same as free; never set it below `daily_limit`) when `has_premium()` is true, and
  `has_premium()`'s status list must match `PREMIUM_STATUSES`. A profile with a live subscription cannot be deleted (trigger) —
  the app cancels first. Billing is off (503 `billing_not_configured`) until `STRIPE_SECRET_KEY` + `STRIPE_PRICE_MONTHLY` are set.
  Never sell gems here (main repo `shop-economy.md` §10).
  **Razorpay is the second provider (`routers/billing_razorpay.py`, migration `20261105090000`, table
  `billing_razorpay_subscriptions`)** under the same rules: the account link is the row inserted when this service creates the
  subscription (then its `user_id` note), every write comes from a re-read, the webhook is `X-Razorpay-Signature` over the raw body.
  `has_premium()` and the deletion trigger read both tables — `billing_razorpay.PREMIUM_STATUSES`/`LIVE_STATUSES` change with
  them (`test_statuses_match_the_migration`). Razorpay has no cancel-at-period-end flag, so `cancel_at_period_end` there is
  this app's own record from `/cancel`, kept across re-reads. Off until `RAZORPAY_KEY_ID` + `RAZORPAY_KEY_SECRET` +
  `RAZORPAY_PLAN_MONTHLY` are set; its table is read only while it is configured.
- **Teacher dashboard** (migration `20261103091000`, main repo `docs/systems/teacher-dashboard.md`, ADR 0015): a teacher
  reads a student's data only through the class-scoped `SECURITY DEFINER` `teacher_*` functions, for active members,
  from their join date onward — never widen RLS on `sessions`/`scoring_envelopes`/`session_transcripts`/
  `exam_feedback_reports` for teachers. Learn feedback (JSON, stream, examiner routes) charges `assignment_learn_answer`
  instead of `learn_answer` when `X-Assignment-Id` names homework the service-role RPC `assignment_allowance` accepts
  (`lib/assignment_allowance.py`; key prefix `asg:<id>:` so the RPC can count an assignment's answers); anything else
  falls back to `learn_answer`. Co-teachers and several classes per student (migration `20261105120000`): `_owned_class` = any
  teacher of the class, `_class_owner` = owner only (archive, managing teachers); teacher-table RLS goes through the SECURITY
  DEFINER `is_class_teacher()` (a policy querying `class_teachers` directly would recurse). SQL behaviour specs:
  `supabase/tests/plain_pg/` (plain local Postgres, or `run_all_migrations.mjs`, which applies every migration on PGlite).
- **Daily Challenge, Leagues and the XP caps** (migrations `20261126090000` + generated `20261126090100`; main repo
  `docs/systems/daily-challenge-and-leagues.md`; SQL spec `supabase/tests/plain_pg/daily_challenge_and_leagues_test.sql`).
  `submit_xp_event` clamps per source (`xp_source_limits`) and at 1500 per rolling 24 h and answers ok: a new client XP
  source needs a row there or it is worth 0. Leagues join on first XP (AFTER INSERT trigger on `xp_events` — it must
  never fail the write) and finalize past weeks lazily (`_league_rollover`); zones live only in `_league_zones`. The
  Daily Challenge bank (`daily_challenge_bank`, service-only, answer keys) is seeded by a migration GENERATED in the
  main repo (`npm run daily-challenge:seed -- <timestamp>`) — never hand-edit it. Cross-user reads (`get_my_league`,
  `daily_challenge_board`) are SECURITY DEFINER, scoped by `auth.uid()`, and return no user ids.
- **Classe Live** (migration `20261202090000_classe_live.sql`; main repo `docs/systems/classe-live.md`; SQL spec
  `supabase/tests/plain_pg/classe_live_test.sql`). The database runs the game: no client role has any privilege on
  `live_games`/`live_players`/`live_answers`; players (anon, no account) act through `live_join`/`live_player_state`/`live_submit`
  with a per-player secret (sha256 stored), hosts (any signed-in account) through `live_host_*` with the version they last saw.
  The answer key never leaves before the reveal. Say-it marking is exact after `_live_norm` (main repo `norm.ts` is a port —
  change both). `live_decks` is owner-only RLS.
- **IB DP French B individual oral and Paper 1** (`routers/ibdp_oral.py`, `routers/ibdp_writing.py`, migrations `20261203090000`,
  `20261204090000`, `20261205090000`; main repo ADR 0019, ADR 0020 + its amendments, `docs/systems/ibdp-french-b.md`). `/api/ibdp/oral/turn` charges `ibdp_oral_turn` (60/day, key
  `turn_id`, offline French line on any failure, address in "tu") for `part3` (drill; the simulator also sends `stimulus`, whose
  theme counts as covered; at HL it may send `extract`) and `part2` (simulator: SL `stimulus` / HL learner-pasted `extract`,
  + presentation, fenced as data, never a theme move). The stimulus is SL-only and the extract HL-only (422 at the other
  level); an extract is never stored here. `/api/ibdp/oral/feedback` charges `ibdp_oral_feedback` (10/day) for `part3` and
  `ibdp_oral_sim_feedback` (5/day) for `full` (SL and HL); feedback grants are keyed `grant_key` = `request_id` + a digest of
  the request (a reused id with new content is a new charge); too little speech is `insufficient_evidence` with
  no charge and no model call. `full` splits the judgement to keep each Groq call under 8,000 tokens — B1 (stimulus or extract
  + presentation) and A/B2/C (whole oral) — under ONE grant, released if either call fails or nothing is banded; SL B1's
  sourced cultural-link guardrail (guide p.44, SL-only) needs a verbatim presentation quote or B1 leaves the top band's upper
  placement; at HL `cultural_link` is null. `/api/transcribe` purpose `ibdp_oral` →
  `ibdp_oral_transcribe` (150/day, a guest audio feature). `/api/ibdp/writing/feedback` (Paper 1) charges `ibdp_paper1_feedback`
  (5/day; under 60 words or not French: no charge, no call; `count_words` = the frontend's rule, pinned by
  `data/ibdp/word_count_vectors.json`) for two judge calls under one grant — task fit + C,
  A + B — reusing the oral's quote/banned-text/marks-gate helpers; `task_fit` verdicts need a verbatim quote or become `unclear`,
  and p.35's "may receive 0" is quoted and flagged (`context_note`), never a cap; the word range is shown, never penalised. Feedback is ADR 0002's three layers on IB criteria and returns a
  `band_key` per criterion; `marks` stays null unless `IBDP_CRITERION_MARKS` is on **and** a passed, owner-approved record is in
  `data/ibdp/calibration/<component>.json` (`oral_part3`, `oral_full_sl`, `oral_full_hl`, `paper1_sl`, `paper1_hl`; none exists — never add one without the owner).
  Descriptors and guide rules come only from `data/ibdp/criteria.LB2020.json`, GENERATED by the main repo's
  `npm run ibdp:export-criteria` (parity test there) — never hand-edit it or type a descriptor in Python. Specs:
  `tests/test_ibdp_oral.py`, `tests/test_ibdp_oral_sim.py`, `tests/test_ibdp_oral_hl.py`, `tests/test_ibdp_writing.py` (incl. the
  8,000-token worst cases).
