/*
  # IB DP French B Paper 1 writing studio: a daily row for its feedback

  The Paper 1 writing studio (main repo docs/systems/ibdp-french-b.md §5, §10 mode 4; ADR 0020,
  amendment 2026-12-05) judges one typed practice response against the Paper 1 criteria (A, B, C)
  and reports how it fits its task. Its own row, so writing practice never drains the oral caps.

    ibdp_paper1_feedback  5 a day  (POST /api/ibdp/writing/feedback: one grant per response,
                                    covering both judge calls; key = request_id)

  A failed judge call, or a judgement with no usable band, gives the grant back
  (release_ai_quota_grant); a response too short to judge, or not in French, is answered without a
  charge. premium_daily_limit stays NULL (same as free).

  ai_usage_grants.feature is an FK to ai_quota_limits, so this row must exist before the backend
  that names it deploys, or every Paper 1 feedback call 503s.

  Depends on nothing newer than 20260914090000 (ai_quota_limits). Rollback: delete the row only
  after the backend no longer names it.
*/

INSERT INTO public.ai_quota_limits (feature, daily_limit) VALUES
  ('ibdp_paper1_feedback', 5)
ON CONFLICT (feature) DO NOTHING;
