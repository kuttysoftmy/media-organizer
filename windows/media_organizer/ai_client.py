"""AI providers: Ollama (local) and any OpenAI-compatible Custom URL.

1:1 port of ``Sources/MediaOrganizer/AIClient.swift`` using only the
standard library (``urllib``), so the frozen exe needs no extra deps
for AI. Rules always move files first; AI only corrects/tags in the
background, and unknown extensions fall back to Other on any failure.
"""

from __future__ import annotations

import base64
import json
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from .organizer import Classifier, MediaGroup
from .settings import AIProvider, Settings


class AIClientError(Exception):
    """Message mirrors the Swift ``errorDescription`` strings."""

    BAD_URL = "bad_url"
    HTTP_STATUS = "http_status"
    PARSE_FAILED = "parse_failed"
    MODEL_MISSING = "model_missing"
    EMPTY_RESPONSE = "empty_response"
    REQUEST_FAILED = "request_failed"

    def __init__(self, kind: str, detail: str = "") -> None:
        self.kind = kind
        self.detail = detail
        super().__init__(self._message())

    def _message(self) -> str:
        if self.kind == self.BAD_URL:
            return f"URL thappu: {self.detail}"
        if self.kind == self.HTTP_STATUS:
            return f"AI server error: HTTP {self.detail}"
        if self.kind == self.PARSE_FAILED:
            return "AI reply parse panna mudiyala"
        if self.kind == self.MODEL_MISSING:
            return "Model illa. Settings-la model name kudukanum"
        if self.kind == self.EMPTY_RESPONSE:
            return "AI empty reply kuduthuchu"
        return self.detail or "AI request fail aachu"


@dataclass(frozen=True)
class AISuggestion:
    group: MediaGroup
    tags: list[str]
    # True only for clean JSON replies. Loose pattern matches must never
    # override a rules move.
    strict: bool


@dataclass(frozen=True)
class FetchedModel:
    name: str
    is_vision_likely: bool

    @property
    def display_name(self) -> str:
        return f"{self.name}  • vision" if self.is_vision_likely else self.name


class ModelCatalog:
    _VISION_PATTERNS = (
        "llava", "bakllava", "moondream", "minicpm-v", "cogvlm", "internvl",
        "pixtral", "blip", "vision", "multimodal", "gemma3",
        "-vl", "vl-", "vl:", "2.5vl", "2vl", "3vl",
    )

    @classmethod
    def is_vision_model(cls, name: str) -> bool:
        lowered = name.lower()
        return any(pattern in lowered for pattern in cls._VISION_PATTERNS)

    @classmethod
    def make_fetched(cls, names: list[str]) -> list[FetchedModel]:
        return [FetchedModel(name=n, is_vision_likely=cls.is_vision_model(n)) for n in names]

    @staticmethod
    def _vision_rank(name: str) -> int:
        lowered = name.lower()
        if "qwen" in lowered and "vl" in lowered:
            return 0
        if "llava" in lowered:
            return 1
        return 2

    @classmethod
    def preferred(cls, models: list[FetchedModel], prefer_vision: bool) -> str | None:
        if prefer_vision:
            vision = [m for m in models if m.is_vision_likely]
            if vision:
                return min(vision, key=lambda m: cls._vision_rank(m.name)).name
        return models[0].name if models else None


class SuggestionParser:
    @staticmethod
    def parse(text: str) -> AISuggestion:
        start = text.find("{")
        end = text.rfind("}")
        if 0 <= start < end:
            try:
                dto = json.loads(text[start : end + 1])
            except ValueError:
                dto = None
            if isinstance(dto, dict) and isinstance(dto.get("group"), str):
                group = MediaGroup.from_ai_name(dto["group"])
                if group is not None:
                    raw_tags = dto.get("tags") or []
                    tags = [
                        str(tag).strip()
                        for tag in raw_tags
                        if isinstance(tag, str) and str(tag).strip()
                    ]
                    return AISuggestion(group=group, tags=tags[:6], strict=True)
        group = SuggestionParser._group_from_pattern(text)
        if group is not None:
            return AISuggestion(group=group, tags=[], strict=False)
        raise AIClientError(AIClientError.PARSE_FAILED)

    @staticmethod
    def _group_from_pattern(text: str) -> MediaGroup | None:
        lowered = text.lower()
        at = lowered.find("group")
        if at < 0:
            return None
        rest = lowered[at + len("group") :]
        colon = rest.find(":")
        if colon < 0:
            return None
        after = rest[colon + 1 :]
        capture = ""
        for ch in after:
            if ch in ',}"\n':
                break
            capture += ch
        cleaned = capture.strip().strip('"').strip()
        return MediaGroup.from_ai_name(cleaned)

    @staticmethod
    def prompt_for(file_url: Path) -> str:
        ext = Classifier.extension_of(file_url.name)
        return (
            "You organize one downloaded file. "
            f"File name: {file_url.name}\n"
            f"Extension: {ext if ext else '(none)'}\n"
            'Reply with ONLY a JSON object like {"group":"Images","tags":["screenshot"]}\n'
            "group must be exactly one of: Images, Screenshots, Videos, Music, "
            "Documents, Archives, Apps, Code, Other.\n"
            "tags: up to 4 short lowercase words about what this file likely is."
        )

    @staticmethod
    def image_base64(file_url: Path, max_bytes: int = 5_000_000) -> str | None:
        try:
            data = file_url.read_bytes()
        except OSError:
            return None
        if len(data) > max_bytes:
            return None
        return base64.b64encode(data).decode("ascii")

    @staticmethod
    def mime_type_for(file_url: Path) -> str:
        return {
            "png": "image/png",
            "webp": "image/webp",
            "gif": "image/gif",
        }.get(Classifier.extension_of(file_url.name), "image/jpeg")


def _request_json(
    url: str,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 20,
) -> dict:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    request_headers = {"Content-Type": "application/json"} if body is not None else {}
    if headers:
        request_headers.update(headers)
    request = urllib.request.Request(
        url, data=data, headers=request_headers,
        method="POST" if body is not None else "GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise AIClientError(AIClientError.HTTP_STATUS, str(exc.code)) from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise AIClientError(AIClientError.REQUEST_FAILED, str(exc)) from exc
    try:
        parsed = json.loads(raw.decode("utf-8")) if raw else {}
    except (ValueError, UnicodeDecodeError) as exc:
        raise AIClientError(AIClientError.PARSE_FAILED) from exc
    return parsed if isinstance(parsed, dict) else {}


def _check_url(url: str, base: str) -> None:
    if not url.startswith(("http://", "https://")):
        raise AIClientError(AIClientError.BAD_URL, base)


class OllamaClient:
    """Local Ollama: POST /api/chat, model list from GET /api/tags."""

    def suggest(self, file_url: Path, settings: Settings) -> AISuggestion:
        base = settings.ollama_url.strip().rstrip("/")
        url = base + "/api/chat"
        _check_url(url, base)
        model = self._resolve_model(base, settings)
        message: dict = {"role": "user", "content": SuggestionParser.prompt_for(file_url)}
        is_image = Classifier.group_for_file_name(file_url.name) is MediaGroup.IMAGES
        sends_image = False
        if settings.send_image_to_ai and is_image:
            encoded = SuggestionParser.image_base64(file_url)
            if encoded is not None:
                message["images"] = [encoded]
                sends_image = True
        body = {"model": model, "stream": False, "messages": [message]}
        # Image inference on CPU models legitimately takes >8s.
        timeout = 30 if sends_image else 10
        payload = _request_json(url, body=body, timeout=timeout)
        message_out = payload.get("message")
        content = message_out.get("content") if isinstance(message_out, dict) else None
        if not content:
            raise AIClientError(AIClientError.EMPTY_RESPONSE)
        return SuggestionParser.parse(str(content))

    def test_connection(self, settings: Settings) -> str:
        models = self.fetch_models(settings)
        if not models:
            raise AIClientError(AIClientError.MODEL_MISSING)
        picked = ModelCatalog.preferred(models, settings.send_image_to_ai) or ""
        return f"Ollama connected. Models: {len(models)} (using: {picked})"

    def fetch_models(self, settings: Settings) -> list[FetchedModel]:
        base = settings.ollama_url.strip().rstrip("/")
        url = base + "/api/tags"
        _check_url(url, base)
        payload = _request_json(url, timeout=20)
        return self.parse_tags(payload)

    @staticmethod
    def parse_tags(payload: dict) -> list[FetchedModel]:
        models = payload.get("models") or []
        names = [m["name"] for m in models if isinstance(m, dict) and isinstance(m.get("name"), str)]
        return ModelCatalog.make_fetched(names)

    def _resolve_model(self, base: str, settings: Settings) -> str:
        wanted = settings.ollama_model.strip()
        if wanted:
            return wanted
        models = self.fetch_models(settings)
        picked = ModelCatalog.preferred(models, settings.send_image_to_ai)
        if picked is None:
            raise AIClientError(AIClientError.MODEL_MISSING)
        return picked


class CustomURLClient:
    """Any OpenAI-compatible endpoint: POST {base}/chat/completions."""

    @staticmethod
    def normalized_base(raw: str) -> str:
        base = raw.strip()
        while base.endswith("/"):
            base = base[:-1]
        suffix = "/chat/completions"
        if base.endswith(suffix):
            base = base[: -len(suffix)]
        return base

    def _headers(self, settings: Settings) -> dict[str, str]:
        key = settings.custom_api_key.strip()
        return {"Authorization": f"Bearer {key}"} if key else {}

    def suggest(self, file_url: Path, settings: Settings) -> AISuggestion:
        base = self.normalized_base(settings.custom_url)
        url = base + "/chat/completions"
        _check_url(url, base)
        model = self._resolve_model(settings)
        prompt = SuggestionParser.prompt_for(file_url)
        content: object = prompt
        sends_image = False
        is_image = Classifier.group_for_file_name(file_url.name) is MediaGroup.IMAGES
        if settings.send_image_to_ai and is_image:
            encoded = SuggestionParser.image_base64(file_url)
            if encoded is not None:
                sends_image = True
                content = [
                    {"type": "text", "text": prompt},
                    {
                        "type": "image_url",
                        "image_url": {
                            "url": f"data:{SuggestionParser.mime_type_for(file_url)};base64,{encoded}"
                        },
                    },
                ]
        body = {"model": model, "messages": [{"role": "user", "content": content}]}
        timeout = 30 if sends_image else 10
        payload = _request_json(url, body=body, headers=self._headers(settings), timeout=timeout)
        choices = payload.get("choices") or []
        content_text = None
        if choices and isinstance(choices[0], dict):
            message = choices[0].get("message")
            if isinstance(message, dict):
                content_text = message.get("content")
        if not content_text:
            raise AIClientError(AIClientError.EMPTY_RESPONSE)
        return SuggestionParser.parse(str(content_text))

    def test_connection(self, settings: Settings) -> str:
        models = self.fetch_models(settings)
        if not models:
            raise AIClientError(AIClientError.MODEL_MISSING)
        picked = ModelCatalog.preferred(models, settings.send_image_to_ai) or ""
        return f"Connected. Models: {len(models)} (using: {picked})"

    def fetch_models(self, settings: Settings) -> list[FetchedModel]:
        base = self.normalized_base(settings.custom_url)
        url = base + "/models"
        _check_url(url, base)
        payload = _request_json(url, headers=self._headers(settings), timeout=20)
        return self.parse_models(payload)

    @staticmethod
    def parse_models(payload: dict) -> list[FetchedModel]:
        models = payload.get("data") or []
        names = [m["id"] for m in models if isinstance(m, dict) and isinstance(m.get("id"), str)]
        return ModelCatalog.make_fetched(names)

    def _resolve_model(self, settings: Settings) -> str:
        wanted = settings.custom_model.strip()
        if wanted:
            return wanted
        models = self.fetch_models(settings)
        picked = ModelCatalog.preferred(models, settings.send_image_to_ai)
        if picked is None:
            raise AIClientError(AIClientError.MODEL_MISSING)
        return picked


def client_for(provider: AIProvider):
    if provider is AIProvider.OFF:
        return None
    if provider is AIProvider.OLLAMA:
        return OllamaClient()
    return CustomURLClient()
