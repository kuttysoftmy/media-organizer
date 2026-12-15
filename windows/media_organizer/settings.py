"""User settings, persisted as JSON.

Windows location mirrors the macOS ``UserDefaults`` store:
``%APPDATA%\\MediaOrganizer\\settings.json`` (history sits next to it).
Defaults match ``Sources/MediaOrganizer/Settings.swift`` exactly:
watch Downloads, auto-move on, provider Ollama, image content NOT sent.
"""

from __future__ import annotations

import json
import os
import threading
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path


class AIProvider(str, Enum):
    OFF = "off"
    OLLAMA = "ollama"
    CUSTOM = "custom"

    @property
    def label(self) -> str:
        return {
            AIProvider.OFF: "Off (rules only)",
            AIProvider.OLLAMA: "Ollama (local)",
            AIProvider.CUSTOM: "Custom URL (OpenAI-compatible)",
        }[self]


def app_data_dir() -> Path:
    """%APPDATA%\\MediaOrganizer, falling back to ~/AppData/Roaming."""
    base = os.environ.get("APPDATA")
    root = Path(base) if base else Path.home() / "AppData" / "Roaming"
    return root / "MediaOrganizer"


def default_history_file() -> Path:
    return app_data_dir() / "history.json"


@dataclass
class Settings:
    provider: AIProvider = AIProvider.OLLAMA
    ollama_url: str = "http://localhost:11434"
    # Empty means: ask Ollama /api/tags and use the preferred model.
    ollama_model: str = ""
    custom_url: str = ""
    custom_model: str = ""
    # Stored locally in settings.json on this PC only.
    custom_api_key: str = ""
    # Default false: AI sees the filename only.
    send_image_to_ai: bool = False
    watch_downloads: bool = True
    # Default false: Downloads is the watched folder unless opted in.
    watch_documents: bool = False
    # Default true: only screenshot-named Desktop files are touched.
    watch_desktop: bool = True
    settle_seconds: int = 3

    _path: Path = field(default=None, repr=False)  # type: ignore[assignment]
    _lock: threading.Lock = field(default_factory=threading.Lock, repr=False)
    _listeners: list = field(default_factory=list, repr=False)

    def __post_init__(self) -> None:
        self.settle_seconds = self._clamp_settle(self.settle_seconds)
        # Swift: AIProvider(rawValue:) ?? .ollama for unknown stored values.
        if not isinstance(self.provider, AIProvider):
            try:
                self.provider = AIProvider(str(self.provider))
            except ValueError:
                self.provider = AIProvider.OLLAMA

    @staticmethod
    def _clamp_settle(value: int) -> int:
        try:
            value = int(value)
        except (TypeError, ValueError):
            return 3
        if value == 0:
            return 3
        return max(3, min(30, value))

    # -- persistence -----------------------------------------------------

    @classmethod
    def settings_path(cls) -> Path:
        return app_data_dir() / "settings.json"

    @classmethod
    def load(cls, path: Path | None = None) -> "Settings":
        path = path or cls.settings_path()
        data: dict = {}
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                data = {}
        except (OSError, ValueError):
            data = {}
        known = {f.name for f in cls.__dataclass_fields__.values()}  # type: ignore[attr-defined]
        kwargs = {k: v for k, v in data.items() if k in known}
        settings = cls(**kwargs)
        settings._path = path
        return settings

    def save(self) -> None:
        path = self._path or self.settings_path()
        self._path = path
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "provider": AIProvider(self.provider).value,
                "ollama_url": self.ollama_url,
                "ollama_model": self.ollama_model,
                "custom_url": self.custom_url,
                "custom_model": self.custom_model,
                "custom_api_key": self.custom_api_key,
                "send_image_to_ai": self.send_image_to_ai,
                "watch_downloads": self.watch_downloads,
                "watch_documents": self.watch_documents,
                "watch_desktop": self.watch_desktop,
                "settle_seconds": self.settle_seconds,
            }
            tmp = path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(payload, indent=2), encoding="utf-8")
            tmp.replace(path)
        except OSError:
            pass

    # -- change notification (mirrors Settings.didChange) ----------------

    def add_listener(self, callback) -> None:
        with self._lock:
            self._listeners.append(callback)

    def _notify(self) -> None:
        self.save()
        with self._lock:
            listeners = list(self._listeners)
        for callback in listeners:
            callback()

    def update(self, **changes) -> None:
        """Set several fields at once, persist, and notify once."""
        for key, value in changes.items():
            if key == "settle_seconds":
                value = self._clamp_settle(value)
            elif key == "provider" and not isinstance(value, AIProvider):
                try:
                    value = AIProvider(str(value))
                except ValueError:
                    value = AIProvider.OLLAMA
            setattr(self, key, value)
        self._notify()

    # -- watched folders --------------------------------------------------

    def watched_folders(self, home: Path | None = None) -> list[Path]:
        home = home or Path.home()
        folders: list[Path] = []
        if self.watch_downloads:
            folders.append(home / "Downloads")
        if self.watch_documents:
            folders.append(home / "Documents")
        if self.watch_desktop:
            folders.append(home / "Desktop")
        return folders
