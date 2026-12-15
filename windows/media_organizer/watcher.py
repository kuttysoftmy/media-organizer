"""Polls the watched folders and auto-moves settled files.

1:1 port of ``Sources/MediaOrganizer/Watcher.swift``. Rules move files
instantly (never blocked by AI). AI then runs in the background:
strict-JSON suggestions correct the group, others only add tags.
Unknown-extension files wait for AI in parallel, falling back to Other.
"""

from __future__ import annotations

import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from .ai_client import client_for
from .organizer import Classifier, MediaGroup, Organizer
from .settings import Settings


class WatcherService:
    def __init__(self, settings: Settings | None = None) -> None:
        self.settings = settings or Settings.load()
        self.organizer = self._make_organizer()
        self.on_move = None  # Callable[[MoveRecord], None] | None
        self.on_status = None  # Callable[[str], None] | None
        self.last_ai_error: str | None = None
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None
        self._ai_pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix="moz-ai")
        self._ai_futures: set = set()
        self._ai_futures_lock = threading.Lock()
        self.settings.add_listener(self.reload_settings)

    def _make_organizer(self) -> Organizer:
        organizer = Organizer(
            watched_folders=self.settings.watched_folders(),
            settle_seconds=self.settings.settle_seconds,
        )
        organizer.on_move = lambda record: self._forward_move(record)
        return organizer

    def _forward_move(self, record) -> None:
        if self.on_move is None:
            return
        try:
            self.on_move(record)
        except Exception:
            pass

    def reload_settings(self) -> None:
        # Swift rebuilds the Organizer, which reloads persisted history.
        self.organizer = self._make_organizer()

    # -- lifecycle -----------------------------------------------------------

    def start(self) -> None:
        self.organizer.create_standard_folders()
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._loop, name="moz-watcher", daemon=True
        )
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop_event.is_set():
            try:
                self.scan_once(force=False)
            except Exception as exc:  # never let the watcher die silently
                if self.on_status is not None:
                    self.on_status(f"Scan fail: {exc}")
            self._stop_event.wait(2.0)

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None
        self._ai_pool.shutdown(wait=False, cancel_futures=True)

    def flush_ai(self, timeout: float | None = None) -> None:
        """Wait for scheduled background AI work (used by --scan-now)."""
        deadline = None if timeout is None else time.time() + timeout
        while True:
            with self._ai_futures_lock:
                futures = list(self._ai_futures)
            if not futures:
                return
            for future in futures:
                remaining = None if deadline is None else max(0.0, deadline - time.time())
                try:
                    future.result(timeout=remaining)
                except Exception:
                    pass
            if deadline is not None and time.time() >= deadline:
                return

    # -- scanning --------------------------------------------------------------

    def scan_once(self, force: bool = False) -> None:
        """One pass. force=True (Scan Now) also moves files stable across 0.3s."""
        unknown: list[Path] = []
        for file_url in self.organizer.candidate_files():
            if force:
                if not self._is_stable_now(file_url):
                    continue
            elif not self.organizer.is_settled(file_url):
                continue
            rule_group = Classifier.group_for_file_name(file_url.name)
            if rule_group is MediaGroup.OTHER and client_for(self.settings.provider) is not None:
                unknown.append(file_url)
                continue
            dest = self._move_now(file_url, rule_group, [])
            if dest is not None:
                self._schedule_background_ai(dest, rule_group)
        if unknown:
            with ThreadPoolExecutor(max_workers=8, thread_name_prefix="moz-unknown") as pool:
                list(pool.map(self._organize_unknown, unknown))

    @staticmethod
    def _is_stable_now(url: Path) -> bool:
        def size() -> int | None:
            try:
                return url.stat().st_size
            except OSError:
                return None

        first = size()
        if first is None:
            return False
        time.sleep(0.3)
        return size() == first

    def _move_now(self, file_url: Path, group: MediaGroup, tags: list[str]) -> Path | None:
        try:
            return self.organizer.move(file_url, group, tags)
        except Exception:
            self.organizer.forget(file_url)
            if self.on_status is not None:
                self.on_status(f"Move mudiyala: {file_url.name}")
            return None

    def _schedule_background_ai(self, dest: Path, rule_group: MediaGroup) -> None:
        client = client_for(self.settings.provider)
        if client is None:
            return

        def run() -> None:
            try:
                suggestion = client.suggest(dest, self.settings)
                self.last_ai_error = None
                if suggestion.strict and suggestion.group is not rule_group:
                    try:
                        self.organizer.correct_move(dest, suggestion.group, suggestion.tags)
                    except Exception:
                        pass
                elif suggestion.tags:
                    self.organizer.update_tags(dest, suggestion.tags)
            except Exception as exc:
                self.last_ai_error = str(exc)

        future = self._ai_pool.submit(run)
        with self._ai_futures_lock:
            self._ai_futures.add(future)
        future.add_done_callback(self._discard_future)

    def _discard_future(self, future) -> None:
        with self._ai_futures_lock:
            self._ai_futures.discard(future)

    def _organize_unknown(self, file_url: Path) -> None:
        group = MediaGroup.OTHER
        tags: list[str] = []
        client = client_for(self.settings.provider)
        if client is not None:
            try:
                suggestion = client.suggest(file_url, self.settings)
                group = suggestion.group
                tags = suggestion.tags
                self.last_ai_error = None
            except Exception as exc:
                self.last_ai_error = str(exc)
        self._move_now(file_url, group, tags)
