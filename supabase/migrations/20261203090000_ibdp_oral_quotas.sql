/*
  # IB DP French B oral Part 3 drill: daily rows for its AI routes

  The Part 3 general-discussion drill (main repo docs/systems/ibdp-french-b.md §7, §10 mode 1;
  ADR 0020) adds an AI examiner, a criterion-band judgement and its own transcription purpose.
  Each gets its own row so a drill session never drains the Learn or exam caps.

    ibdp_oral_turn         60 a day  (POST /api/ibdp/oral/turn: one examiner reply; a 5-6 minute
                                      Part 3 is about 8-15 turns, so about four sessions a day)
    ibdp_oral_feedback     10 a day  (POST /api/ibdp/oral/feedback: one judgement per session)
    ibdp_oral_transcribe  150 a day  (/api/transcribe purpose=ibdp_oral: one per candidate turn)

  A failed provider call is given back (release_ai_quota_grant); a session with too little candidate
  speech to judge is answered without a charge. premium_daily_limit stays NULL (same as free).

  ai_usage_grants.feature is an FK to ai_quota_limits, so these rows must exist before the
  backend that names them deploys, or every call to those routes 503s.

  Depends on nothing newer than 20260914090000 (ai_quota_limits). Rollback: delete the rows
  only after the backend no longer names them.
*/

INSERT INTO public.ai_quota_limits (feature, daily_limit) VALUES
  ('ibdp_oral_turn', 60),
  ('ibdp_oral_feedback', 10),
  ('ibdp_oral_transcribe', 150)
ON CONFLICT (feature) DO NOTHING;
