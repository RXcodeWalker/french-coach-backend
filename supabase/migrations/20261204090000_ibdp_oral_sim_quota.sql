/*
  # IB DP French B SL individual-oral simulator: a daily row for its feedback

  The SL simulator (main repo docs/systems/ibdp-french-b.md §7, §10 mode 2; ADR 0020, amendment
  2026-12-04) runs a whole oral: preparation, presentation, Part 2 and Part 3. Its examiner turns
  reuse ibdp_oral_turn and its recordings ibdp_oral_transcribe (migration 20261203090000); its
  feedback is a separate, heavier judgement (two judge calls, criteria A, B1, B2, C) with its own row
  so a simulation never drains the Part 3 drill's feedback cap.

    ibdp_oral_sim_feedback  5 a day  (POST /api/ibdp/oral/feedback part=full: one grant per
                                      simulated oral, covering both judge calls)

  A failed judge call, or a judgement with no usable band, gives the grant back
  (release_ai_quota_grant); an oral with too little candidate speech is answered without a charge.
  premium_daily_limit stays NULL (same as free).

  ai_usage_grants.feature is an FK to ai_quota_limits, so this row must exist before the backend
  that names it deploys, or every full-oral feedback call 503s.

  Depends on nothing newer than 20260914090000 (ai_quota_limits). Rollback: delete the row only
  after the backend no longer names it.
*/

INSERT INTO public.ai_quota_limits (feature, daily_limit) VALUES
  ('ibdp_oral_sim_feedback', 5)
ON CONFLICT (feature) DO NOTHING;
