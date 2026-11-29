"""Provider model IDs and reasoning settings, shared by every module that calls Featherless/Groq/Gemini.

One definition on purpose: exam_controller.py and scenario_generator.py used to
carry their own fallback defaults (llama-3.3-70b-versatile / gemini-2.0-flash).
When Groq retired the Llama line, main.py's default was updated but those two
weren't, so /api/exam/interpret, the legacy topic examiner and scenario
generation 404'd (`model_not_found`) on every call while main.py's paths worked.
Env vars still win; only the fallback lives here. See main.py's config block
for why these particular defaults.
"""
from __future__ import annotations

import os
from typing import Any

GROQ_MODEL = os.getenv("GROQ_MODEL", "openai/gpt-oss-120b").strip()
GEMINI_MODEL = os.getenv("GEMINI_MODEL", "gemini-3.6-flash").strip()
# Hosted Whisper for /api/transcribe (and the pronunciation routers that reuse
# main._groq_whisper). Env-driven like every other model ID: a retired literal
# could not be swapped without a redeploy. The fallback is the full large-v3,
# not the faster-but-less-accurate -turbo; the benchmark (stt:bench) decides.
GROQ_WHISPER_MODEL = os.getenv("GROQ_WHISPER_MODEL", "whisper-large-v3").strip()
# "" when GROQ_MODEL is a non-reasoning model, which would reject the parameter.
GROQ_REASONING_EFFORT = os.getenv("GROQ_REASONING_EFFORT", "low").strip()
GROQ_REASONING_TOKEN_RESERVE = int(os.getenv("GROQ_REASONING_TOKEN_RESERVE", "512"))


# ── Featherless (chat completions; lib/chat_client.py) ───────────────────────
# Pay-as-you-go, OpenAI-compatible. With FEATHERLESS_API_KEY set, text chat calls can be served
# by Featherless (order: CHAT_PROVIDER below); Whisper always stays on Groq (Featherless has no
# speech-to-text). The default is the same gpt-oss-120b the app ran on Groq ($0.15 in /
# $0.60 out per 1M tokens, 131k context on 2026-11-29), so prompts and token budgets carry over.
FEATHERLESS_MODEL = os.getenv("FEATHERLESS_MODEL", "openai/gpt-oss-120b").strip()
FEATHERLESS_BASE_URL = os.getenv("FEATHERLESS_BASE_URL", "https://api.featherless.ai/v1").strip()
# "" when FEATHERLESS_MODEL is a non-reasoning model. Defaults to Groq's setting (same model).
FEATHERLESS_REASONING_EFFORT = os.getenv("FEATHERLESS_REASONING_EFFORT", GROQ_REASONING_EFFORT).strip()
FEATHERLESS_TIMEOUT_SEC = float(os.getenv("FEATHERLESS_TIMEOUT_SEC", "60"))
# Which chat provider goes first when both keys are set (lib/chat_client.chat_order):
# "" / "groq-first" (default) Groq first, Featherless backup; "featherless" Featherless first,
# Groq backup; "groq" Groq only (an instant rollback that leaves the Featherless key in place).
CHAT_PROVIDER = os.getenv("CHAT_PROVIDER", "").strip().lower()
# Featherless asks integrations to identify themselves (HTTP-Referer + X-Title).
APP_ORIGIN = os.getenv("APP_ORIGIN", "").strip()


def groq_reasoning_kwargs() -> dict[str, Any]:
    """Extra chat-completion params for a reasoning GROQ_MODEL; empty otherwise."""
    return {"reasoning_effort": GROQ_REASONING_EFFORT} if GROQ_REASONING_EFFORT else {}


def groq_token_budget(answer_tokens: int) -> int:
    """Grow an answer-token budget so the reasoning phase cannot consume it."""
    return answer_tokens + (GROQ_REASONING_TOKEN_RESERVE if GROQ_REASONING_EFFORT else 0)
