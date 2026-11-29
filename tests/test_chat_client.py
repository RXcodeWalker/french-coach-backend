"""lib/chat_client.py: Groq and Featherless as each other's backup, Whisper on Groq — and main.py's use of it."""
import asyncio
from types import SimpleNamespace

import httpx
import groq as groq_sdk
import openai
import pytest

import main
from lib import chat_client, model_config


def _status_error(status: int, message: str = "boom", sdk=openai):
    response = httpx.Response(status, request=httpx.Request("POST", "https://api.example/v1/chat/completions"))
    cls = {429: sdk.RateLimitError, 400: sdk.BadRequestError}.get(status, sdk.APIStatusError)
    return cls(message, response=response, body=None)


class _FakeSdk:
    def __init__(self, reply=None, error: Exception | None = None):
        self.calls: list[dict] = []
        self._reply = reply if reply is not None else SimpleNamespace(choices=[])
        self._error = error
        self.audio = SimpleNamespace(transcriptions="groq-whisper")

        async def create(**kwargs):
            self.calls.append(kwargs)
            if self._error is not None:
                raise self._error
            return self._reply

        self.chat = SimpleNamespace(completions=SimpleNamespace(create=create))


def _router(primary_sdk, fallback_sdk=None, *, primary_effort="low", fallback_effort="low"):
    primary = chat_client._Provider("featherless", primary_sdk, "fl/model", primary_effort)
    fallback = chat_client._Provider("groq", fallback_sdk, "groq/model", fallback_effort) if fallback_sdk else None
    return chat_client.ChatRouter(primary, fallback, fallback_sdk)


def _create(router, **kwargs):
    return asyncio.run(router.chat.completions.create(**kwargs))


def test_featherless_serves_and_groq_is_not_called():
    fl, gq = _FakeSdk(reply="fl-reply"), _FakeSdk(reply="groq-reply")
    assert _create(_router(fl, gq), model="whatever", messages=[], reasoning_effort="high") == "fl-reply"
    assert fl.calls == [{"model": "fl/model", "messages": [], "reasoning_effort": "low"}]
    assert gq.calls == []


@pytest.mark.parametrize("error", [
    _status_error(402, "Insufficient credits"),
    _status_error(401),
    _status_error(403),
    _status_error(404),
    _status_error(429, "concurrent unit limit"),
    _status_error(500),
    _status_error(503, "No valid Executor"),
    _status_error(400, "Model is cold, please retry"),
    openai.APIConnectionError(request=httpx.Request("POST", "https://api.featherless.ai")),
    httpx.ConnectError("unreachable"),
])
def test_featherless_failures_fall_back_to_groq_with_groqs_model(error):
    fl, gq = _FakeSdk(error=error), _FakeSdk(reply="groq-reply")
    assert _create(_router(fl, gq), model="x", stream=True) == "groq-reply"
    assert gq.calls == [{"model": "groq/model", "stream": True}]


@pytest.mark.parametrize("error", [
    _status_error(429, "Rate limit reached ... tokens per minute (TPM)", sdk=groq_sdk),
    _status_error(413, "Request too large", sdk=groq_sdk),
    _status_error(400, "json_validate_failed", sdk=groq_sdk),
    _status_error(503, sdk=groq_sdk),
    groq_sdk.APIConnectionError(request=httpx.Request("POST", "https://api.groq.com")),
])
def test_groq_failures_hand_over_to_featherless(error):
    gq, fl = _FakeSdk(error=error), _FakeSdk(reply="fl-reply")
    primary = chat_client._Provider("groq", gq, "groq/model", "low")
    backup = chat_client._Provider("featherless", fl, "fl/model", "low")
    router = chat_client.ChatRouter(primary, backup, gq)
    assert _create(router, model="x") == "fl-reply"
    assert fl.calls == [{"model": "fl/model"}]
    assert router.featherless is backup


def test_a_bad_request_is_not_retried_on_groq():
    fl, gq = _FakeSdk(error=_status_error(400, "max_tokens_too_large")), _FakeSdk()
    with pytest.raises(openai.BadRequestError):
        _create(_router(fl, gq), model="x")
    assert gq.calls == []


def test_without_groq_the_featherless_error_surfaces():
    fl = _FakeSdk(error=_status_error(503))
    with pytest.raises(openai.APIStatusError):
        _create(_router(fl), model="x")


def test_groqs_error_surfaces_when_both_fail():
    fl, gq = _FakeSdk(error=_status_error(503)), _FakeSdk(error=RuntimeError("groq down"))
    with pytest.raises(RuntimeError, match="groq down"):
        _create(_router(fl, gq), model="x")


def test_a_non_reasoning_model_gets_no_reasoning_effort():
    fl = _FakeSdk(reply="ok")
    _create(_router(fl, primary_effort=""), model="x", reasoning_effort="low")
    assert "reasoning_effort" not in fl.calls[0]


def test_audio_is_groq_whisper_and_fails_clearly_without_groq():
    gq = _FakeSdk()
    assert _router(_FakeSdk(), gq).audio is gq.audio
    with pytest.raises(RuntimeError, match="GROQ_API_KEY"):
        _router(_FakeSdk()).audio


def test_build_defaults_to_groq_first_with_featherless_as_backup(monkeypatch):
    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "")
    client = chat_client.build_chat_client("fl-key", "groq-key", groq_max_retries=2)
    assert isinstance(client, chat_client.ChatRouter)
    assert (client.primary.name, client.fallback.name) == ("groq", "featherless")
    # Inside a router Groq never retries on its own: its 429 must hand over at once.
    assert client.primary.client.max_retries == 0
    assert client.featherless is client.fallback


def test_build_featherless_first(monkeypatch):
    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "featherless")
    client = chat_client.build_chat_client("fl-key", "groq-key")
    assert isinstance(client, chat_client.ChatRouter)
    assert client.primary.name == "featherless" and client.primary.model == model_config.FEATHERLESS_MODEL
    assert str(client.primary.client.base_url).rstrip("/") == model_config.FEATHERLESS_BASE_URL.rstrip("/")
    assert client.primary.client.max_retries == 0
    assert client.fallback.name == "groq" and client.fallback.model == model_config.GROQ_MODEL
    assert client.fallback.client.max_retries == 0

    alone = chat_client.build_chat_client("fl-key", "")
    assert alone.fallback is None


def test_build_is_plain_groq_without_featherless_or_when_rolled_back(monkeypatch):
    import groq

    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "")
    assert isinstance(chat_client.build_chat_client("", "groq-key"), groq.AsyncGroq)
    assert chat_client.build_chat_client("", "groq-key", groq_max_retries=2).max_retries == 2
    assert chat_client.build_chat_client("", "") is None
    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "groq")
    assert isinstance(chat_client.build_chat_client("fl-key", "groq-key"), groq.AsyncGroq)


def test_served_label_names_the_sdk_that_answered():
    from openai.types.chat import ChatCompletion

    fl_reply = ChatCompletion(id="1", object="chat.completion", created=0, model="m", choices=[])
    assert chat_client.served_label(fl_reply) == f"featherless/{model_config.FEATHERLESS_MODEL}"
    assert chat_client.served_label(SimpleNamespace()) == f"groq/{model_config.GROQ_MODEL}"


# ── main.py wiring ───────────────────────────────────────────────────────────


def test_main_get_groq_builds_the_router_from_the_featherless_key(monkeypatch):
    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "")
    monkeypatch.setattr(main, "GROQ_API_KEY", "groq-key")
    assert main._chat_name() == f"groq/{main.GROQ_MODEL}"
    monkeypatch.setattr(main, "FEATHERLESS_API_KEY", "fl-key")
    monkeypatch.setattr(main, "GROQ_API_KEY", "")
    monkeypatch.setattr(main, "_groq_client", None)
    assert main._chat_configured()
    assert isinstance(main.get_groq(), chat_client.ChatRouter)
    assert main._chat_name() == f"featherless/{model_config.FEATHERLESS_MODEL}"


def test_featherless_retry_and_engine_classification():
    assert main._is_retryable(_status_error(429))
    assert main._is_retryable(_status_error(503))
    assert not main._is_retryable(_status_error(400))
    assert main._feedback_provider_name({"modelUsed": "featherless/openai/gpt-oss-120b"}) == "groq"


def test_health_reports_the_chat_provider(monkeypatch):
    from fastapi.testclient import TestClient

    async def _ok():
        return "ok"

    async def _no_cache(key):
        return None

    monkeypatch.setattr(model_config, "CHAT_PROVIDER", "")
    monkeypatch.setattr(main, "FEATHERLESS_API_KEY", "fl-key")
    monkeypatch.setattr(main, "_probe_groq", _ok)
    monkeypatch.setattr(main, "_cache_get", _no_cache)
    with TestClient(main.app) as client:
        body = client.get("/health").json()
    assert body["featherless_configured"] is True
    assert body["chat_provider"] == "featherless"
    assert body["groq"] == "ok"


def test_the_health_probe_asks_featherless_alone(monkeypatch):
    fl, gq = _FakeSdk(error=_status_error(402, "Insufficient credits")), _FakeSdk(reply="groq-ok")
    monkeypatch.setattr(main, "FEATHERLESS_API_KEY", "fl-key")
    groq_first = chat_client.ChatRouter(
        chat_client._Provider("groq", gq, "g", "low"), chat_client._Provider("featherless", fl, "f", "low"), gq,
    )
    monkeypatch.setattr(main, "get_groq", lambda: groq_first)
    assert asyncio.run(main._probe_groq()) == "degraded"
    assert gq.calls == []
    assert fl.calls[0]["max_tokens"] == 16  # Featherless 500s a 1-token request


def test_a_reply_that_is_not_json_gets_one_resample(monkeypatch):
    replies = iter(['{"a": 1 "b": 2}', '{"scores": {}}'])
    calls = []

    async def create(**kwargs):
        calls.append(kwargs)
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=next(replies)))])

    async def no_sleep(_):
        return None

    monkeypatch.setattr(main.asyncio, "sleep", no_sleep)
    monkeypatch.setattr(main, "get_groq", lambda: SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=create))))
    result = asyncio.run(main._call_groq("p", "brief"))
    assert len(calls) == 2 and result["scores"] == {}
