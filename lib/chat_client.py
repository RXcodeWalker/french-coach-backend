"""The chat-completion client every text LLM call goes through: Groq and Featherless, each the other's backup.

Featherless (https://featherless.ai, pay-as-you-go credits) is OpenAI-compatible and serves the
same `openai/gpt-oss-120b` the app ran on Groq, with the same `reasoning` field, `json_object`
response format, `reasoning_effort` and SSE streaming (all checked live on 2026-11-29). It has no
speech-to-text, so Whisper stays on Groq: `ChatRouter.audio` is the Groq SDK's.

Why both (measured 2026-11-29 on the production feedback prompt): Groq answers in ~3 s but its free
on_demand tier allows ~8,000 tokens per minute, about one feedback per minute for the whole app;
Featherless runs at ~145 tokens/s (9-20 s for a full feedback, first streamed words in ~1.5 s) with
no per-minute cap, at ~$0.0013 per feedback.

Order (`chat_order`, env CHAT_PROVIDER), when both keys are set:
- "" / "groq-first" (default): Groq first; Featherless when Groq cannot serve (its 429 comes back
  at once, so the hand-over costs well under a second).
- "featherless": Featherless first; Groq when Featherless cannot serve.
- "groq": Groq only (an instant rollback).
With one key, that provider alone. Groq alone is the plain Groq SDK client, as before Featherless.
A request is re-sent to the backup only for "this provider can't serve it" errors (see
should_fall_back), never for a 400 that is our request's fault.

Each provider sends its own model ID and reasoning effort, whatever the call site passed, so one
call site works on both. Retries, timeouts and error reporting stay in main._run_with_retries.
"""
from __future__ import annotations

import logging
from dataclasses import dataclass
from types import SimpleNamespace
from typing import Any

import httpx

from lib import model_config

log = logging.getLogger("french-coach")

FEATHERLESS = "featherless"
GROQ = "groq"

# Statuses that mean "this provider can't serve it right now", not "the request is wrong":
# 401 bad key, 402/403 credits or model access, 404 model gone, 408/409 transient, 413 Groq's
# per-minute token cap for one big request, 429 rate/concurrency limits. Other 400s are our
# request's fault, except Featherless's cold (still-loading) model and Groq's json_validate_failed
# (a bad JSON sample; any resample usually succeeds).
_FALLBACK_STATUSES = frozenset({401, 402, 403, 404, 408, 409, 413, 429})
_FALLBACK_400_MARKERS = ("cold", "json_validate_failed")


@dataclass(frozen=True)
class _Provider:
    name: str
    client: Any
    model: str
    reasoning_effort: str

    async def create(self, kwargs: dict[str, Any]) -> Any:
        sent = dict(kwargs)
        sent["model"] = self.model
        if "reasoning_effort" in sent:
            if self.reasoning_effort:
                sent["reasoning_effort"] = self.reasoning_effort
            else:  # a non-reasoning model would reject the parameter
                sent.pop("reasoning_effort")
        return await self.client.chat.completions.create(**sent)


def _sdk_error_classes() -> tuple[tuple[type, ...], tuple[type, ...]]:
    """(connection errors, status errors) of the openai (Featherless) and groq SDKs."""
    connection: list[type] = []
    status: list[type] = []
    for name in ("openai", "groq"):
        try:
            sdk = __import__(name)
        except ImportError:  # pragma: no cover - both are in requirements.txt
            continue
        connection.append(sdk.APIConnectionError)  # includes APITimeoutError
        status.append(sdk.APIStatusError)
    return tuple(connection), tuple(status)


def should_fall_back(exc: Exception) -> bool:
    """True when the error is the provider being unable to serve, so the backup is worth one try."""
    if isinstance(exc, (httpx.TransportError, TimeoutError)):
        return True
    connection_errors, status_errors = _sdk_error_classes()
    if isinstance(exc, connection_errors):
        return True
    if isinstance(exc, status_errors):
        status = getattr(exc, "status_code", 0) or 0
        if status >= 500 or status in _FALLBACK_STATUSES:
            return True
        if status == 400:
            text = str(exc).lower()
            return any(marker in text for marker in _FALLBACK_400_MARKERS)
    return False


class _Completions:
    def __init__(self, primary: _Provider, fallback: _Provider | None) -> None:
        self._primary = primary
        self._fallback = fallback

    async def create(self, **kwargs: Any) -> Any:
        try:
            return await self._primary.create(kwargs)
        except Exception as exc:
            if self._fallback is None or not should_fall_back(exc):
                raise
            log.warning(
                "%s/%s failed (%r); sending the same request to %s/%s",
                self._primary.name, self._primary.model, exc, self._fallback.name, self._fallback.model,
            )
            return await self._fallback.create(kwargs)


class ChatRouter:
    """Drop-in for the Groq SDK client at every chat call site: `.chat.completions.create(**kw)`
    (non-streaming and `stream=True`) and `.audio` (Groq Whisper)."""

    def __init__(self, primary: _Provider, fallback: _Provider | None, groq_sdk: Any) -> None:
        self.primary = primary
        self.fallback = fallback
        self._groq_sdk = groq_sdk
        self.chat = SimpleNamespace(completions=_Completions(primary, fallback))

    @property
    def featherless(self) -> _Provider | None:
        """The Featherless provider, whichever position it holds (the /health probe asks it alone)."""
        for provider in (self.primary, self.fallback):
            if provider is not None and provider.name == FEATHERLESS:
                return provider
        return None

    @property
    def audio(self) -> Any:
        if self._groq_sdk is None:
            raise RuntimeError("Groq not configured (Whisper transcription needs GROQ_API_KEY)")
        return self._groq_sdk.audio


def chat_order(featherless_key: str, groq_key: str) -> list[str]:
    """Providers in the order a chat call tries them (see the module docstring)."""
    has_featherless, has_groq = bool(featherless_key), bool(groq_key)
    mode = model_config.CHAT_PROVIDER
    if mode == GROQ or not has_featherless:
        return [GROQ] if has_groq else []
    if not has_groq:
        return [FEATHERLESS]
    if mode == FEATHERLESS:
        return [FEATHERLESS, GROQ]
    return [GROQ, FEATHERLESS]


def new_groq_sdk(groq_key: str, *, max_retries: int = 0) -> Any:
    if not groq_key:
        return None
    from groq import AsyncGroq

    # max_retries=0: the SDK's hidden retries ran under main._run_with_retries and pushed one
    # answer past the browser's 15 s limit. All retrying happens there, capped and logged.
    return AsyncGroq(api_key=groq_key, max_retries=max_retries)


def new_featherless_sdk(featherless_key: str) -> Any:
    from openai import AsyncOpenAI

    headers = {"X-Title": "French Coach"}
    if model_config.APP_ORIGIN:
        headers["HTTP-Referer"] = model_config.APP_ORIGIN
    return AsyncOpenAI(
        api_key=featherless_key,
        base_url=model_config.FEATHERLESS_BASE_URL,
        max_retries=0,
        # A short connect timeout so an unreachable Featherless falls back to Groq quickly; the
        # overall time limit stays the caller's asyncio.wait_for.
        timeout=httpx.Timeout(model_config.FEATHERLESS_TIMEOUT_SEC, connect=5.0),
        default_headers=headers,
    )


def build_chat_client(featherless_key: str, groq_key: str, *, groq_max_retries: int = 0) -> Any:
    """The client for chat completions (see the module docstring), or None when neither key is set.

    `groq_max_retries` applies only to a plain Groq client: in a router the Groq SDK never retries,
    so a Groq 429 hands over to Featherless at once instead of waiting out the SDK's backoff."""
    order = chat_order(featherless_key, groq_key)
    if not order:
        return None
    if order == [GROQ]:
        return new_groq_sdk(groq_key, max_retries=groq_max_retries)
    groq_sdk = new_groq_sdk(groq_key, max_retries=0)
    providers = {
        FEATHERLESS: _Provider(
            FEATHERLESS, new_featherless_sdk(featherless_key),
            model_config.FEATHERLESS_MODEL, model_config.FEATHERLESS_REASONING_EFFORT,
        ),
    }
    if groq_sdk is not None:
        providers[GROQ] = _Provider(GROQ, groq_sdk, model_config.GROQ_MODEL, model_config.GROQ_REASONING_EFFORT)
    primary = providers[order[0]]
    fallback = providers[order[1]] if len(order) > 1 else None
    return ChatRouter(primary, fallback, groq_sdk)


def served_by(response: Any) -> str:
    """'featherless' or 'groq': which provider produced this response or stream.

    Read from the SDK the object came from (openai -> Featherless, groq -> Groq), so a fallback
    reply is labelled Groq. Anything else (a test's fake) counts as Groq, the historical default."""
    module = type(response).__module__ or ""
    return FEATHERLESS if module.split(".")[0] == "openai" else GROQ


def served_label(response: Any) -> str:
    """'<provider>/<model>' for modelUsed fields, e.g. 'featherless/openai/gpt-oss-120b'."""
    if served_by(response) == FEATHERLESS:
        return f"{FEATHERLESS}/{model_config.FEATHERLESS_MODEL}"
    return f"{GROQ}/{model_config.GROQ_MODEL}"
