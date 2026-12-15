"""Rule-based organizer core. No UI, no network: unit-testable.

1:1 port of ``Sources/MediaOrganizer/Organizer.swift``. Safety rules:
surface-level scan only (files directly inside watched folders);
hidden and partial files skipped; a file must stay unchanged for
``settle_seconds``; never overwrite. Move history persists to disk.
"""

from __future__ import annotations

import json
import shutil
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from enum import Enum
from pathlib import Path

from .settings import default_history_file


class MediaGroup(str, Enum):
    IMAGES = "Images"
    SCREENSHOTS = "Screenshot"
    VIDEOS = "Videos"
    MUSIC = "Music"
    DOCUMENTS = "Documents"
    ARCHIVES = "Archives"
    APPS = "Apps"
    CODE = "Code"
    OTHER = "Other"

    @property
    def folder_name(self) -> str:
        return self.value

    @classmethod
    def from_ai_name(cls, ai_name: str) -> "MediaGroup | None":
        normalized = ai_name.strip().lower()
        for group in cls:
            if group.value.lower() == normalized:
                return group
        return {
            "screenshot": cls.SCREENSHOTS,
            "screenshots": cls.SCREENSHOTS,
            "screen shot": cls.SCREENSHOTS,
            "screen shots": cls.SCREENSHOTS,
            "capture": cls.SCREENSHOTS,
            "captures": cls.SCREENSHOTS,
            "image": cls.IMAGES,
            "photo": cls.IMAGES,
            "picture": cls.IMAGES,
            "pictures": cls.IMAGES,
            "photos": cls.IMAGES,
            "video": cls.VIDEOS,
            "movie": cls.VIDEOS,
            "movies": cls.VIDEOS,
            "audio": cls.MUSIC,
            "song": cls.MUSIC,
            "songs": cls.MUSIC,
            "doc": cls.DOCUMENTS,
            "document": cls.DOCUMENTS,
            "file": cls.DOCUMENTS,
            "files": cls.DOCUMENTS,
            "installer": cls.APPS,
            "installers": cls.APPS,
            "application": cls.APPS,
            "applications": cls.APPS,
            "programming": cls.CODE,
            "developer": cls.CODE,
        }.get(normalized)


class Classifier:
    _TABLE: tuple[tuple[MediaGroup, tuple[str, ...]], ...] = (
        (MediaGroup.IMAGES, ("jpg", "jpeg", "png", "gif", "webp", "heic", "heif",
                             "tiff", "tif", "bmp", "svg", "avif", "raw", "cr2", "nef", "psd")),
        (MediaGroup.VIDEOS, ("mp4", "mov", "mkv", "avi", "webm", "m4v", "3gp", "wmv", "flv")),
        (MediaGroup.MUSIC, ("mp3", "wav", "flac", "aac", "ogg", "m4a", "opus", "aif", "aiff")),
        (MediaGroup.DOCUMENTS, ("pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                                "txt", "md", "rtf", "odt", "epub", "csv")),
        (MediaGroup.ARCHIVES, ("zip", "tar", "gz", "bz2", "xz", "7z", "rar", "tgz")),
        (MediaGroup.APPS, ("dmg", "pkg", "deb", "rpm", "iso", "exe", "msi")),
        # ps1/bat/cmd are the Windows additions to the macOS code list.
        (MediaGroup.CODE, ("swift", "py", "js", "ts", "java", "c", "h", "cpp", "hpp",
                           "html", "css", "json", "yml", "yaml", "sh", "rb", "go", "rs",
                           "php", "sql", "ps1", "bat", "cmd", "cs")),
    )
    BY_EXTENSION: dict[str, MediaGroup] = {
        ext: group for group, exts in _TABLE for ext in exts
    }

    # Browser partial-download suffixes: never move these.
    PARTIAL_EXTENSIONS: frozenset[str] = frozenset(
        {"crdownload", "part", "partial", "download", "tmp", "opdownload", "aria2"}
    )

    @staticmethod
    def is_screenshot_name(name: str) -> bool:
        lowered = name.lower()
        return "screenshot" in lowered or "screen shot" in lowered

    @classmethod
    def group_for_file_name(cls, name: str) -> MediaGroup:
        if cls.is_screenshot_name(name):
            return MediaGroup.SCREENSHOTS
        ext = Path(name).suffix.lstrip(".").lower()
        return cls.BY_EXTENSION.get(ext, MediaGroup.OTHER)

    @classmethod
    def is_partial_download(cls, name: str) -> bool:
        ext = Path(name).suffix.lstrip(".").lower()
        return ext in cls.PARTIAL_EXTENSIONS

    @staticmethod
    def extension_of(name: str) -> str:
        return Path(name).suffix.lstrip(".").lower()


@dataclass
class MoveRecord:
    file_name: str
    group: MediaGroup
    tags: list[str]
    destination_name: str
    date: datetime

    def to_json(self) -> dict:
        return {
            "fileName": self.file_name,
            "group": self.group.value,
            "tags": list(self.tags),
            "destinationName": self.destination_name,
            "date": self.date.astimezone(timezone.utc).isoformat(),
        }

    @classmethod
    def from_json(cls, data: dict) -> "MoveRecord":
        try:
            group = MediaGroup(data["group"])
        except (KeyError, ValueError):
            group = MediaGroup.OTHER
        raw_date = str(data.get("date", ""))
        try:
            when = datetime.fromisoformat(raw_date.replace("Z", "+00:00"))
        except ValueError:
            when = datetime.now(timezone.utc)
        if when.tzinfo is None:
            when = when.replace(tzinfo=timezone.utc)
        return cls(
            file_name=str(data.get("fileName", "")),
            group=group,
            tags=[str(t) for t in data.get("tags", [])],
            destination_name=str(data.get("destinationName", "")),
            date=when,
        )


class OrganizerError(Exception):
    pass


class OutsideWatchedFolderError(OrganizerError):
    pass


class RecordNotFoundError(OrganizerError):
    pass


def _normalized(path: Path) -> str:
    try:
        resolved = str(path.resolve())
    except OSError:
        resolved = str(path)
    # Windows paths compare case-insensitively.
    return resolved.rstrip("\\/").lower()


class Organizer:
    """Port of the Swift Organizer. ``now`` is injectable for tests."""

    def __init__(
        self,
        watched_folders: list[Path],
        settle_seconds: int,
        home_directory: Path | None = None,
        desktop_folder: Path | None = None,
        history_file: Path | None = None,
    ) -> None:
        self.watched_folders = list(watched_folders)
        self.settle_seconds = settle_seconds
        self.home_directory = home_directory or Path.home()
        self.desktop_folder = desktop_folder or (self.home_directory / "Desktop")
        self.history_file = history_file or default_history_file()
        self._seen: dict[str, tuple[int, float]] = {}
        self._lock = threading.Lock()
        self.history: list[MoveRecord] = self._load_history()
        self.on_move = None  # Callable[[MoveRecord], None] | None

    # -- history -----------------------------------------------------------

    def _load_history(self) -> list[MoveRecord]:
        try:
            data = json.loads(self.history_file.read_text(encoding="utf-8"))
            if not isinstance(data, list):
                return []
            return [MoveRecord.from_json(item) for item in data if isinstance(item, dict)]
        except (OSError, ValueError):
            return []

    def _save_history(self) -> None:
        with self._lock:
            snapshot = list(self.history[-200:])
        try:
            self.history_file.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.history_file.with_suffix(".json.tmp")
            tmp.write_text(
                json.dumps([r.to_json() for r in snapshot], indent=2), encoding="utf-8"
            )
            tmp.replace(self.history_file)
        except OSError:
            pass

    def create_standard_folders(self) -> None:
        for folder in (
            self.home_directory / "Pictures",
            self.home_directory / "Pictures" / "Screenshot",
            self.home_directory / "Music",
            self.home_directory / "Videos",
        ):
            try:
                folder.mkdir(parents=True, exist_ok=True)
            except OSError:
                pass

    # -- candidates ----------------------------------------------------------

    @staticmethod
    def _size_and_mtime(path: Path) -> tuple[int, float] | None:
        try:
            stat = path.stat()
        except OSError:
            return None
        return (stat.st_size, stat.st_mtime)

    def candidate_files(self) -> list[Path]:
        """Surface-level regular files directly inside watched folders."""
        result: list[Path] = []
        for root in self.watched_folders:
            is_desktop = _normalized(root) == _normalized(self.desktop_folder)
            try:
                entries = list(root.iterdir())
            except OSError:
                continue
            for url in entries:
                if url.name.startswith("."):
                    continue
                if Classifier.is_partial_download(url.name):
                    continue
                if is_desktop and not Classifier.is_screenshot_name(url.name):
                    continue
                try:
                    if not url.is_file():
                        continue
                except OSError:
                    continue
                dest = self.destination_folder(
                    Classifier.group_for_file_name(url.name), root
                )
                if _normalized(dest) == _normalized(url.parent):
                    continue
                result.append(url)
        return sorted(result, key=lambda p: str(p))

    def is_settled(self, url: Path, now: float | None = None) -> bool:
        current = self._size_and_mtime(url)
        if current is None:
            return False
        if now is None:
            now = time.time()
        key = _normalized(url)
        with self._lock:
            previous = self._seen.get(key)
            if previous is not None and previous[0] == current[0]:
                return (
                    now - previous[1] >= self.settle_seconds
                    and now - current[1] >= self.settle_seconds
                )
            self._seen[key] = (current[0], now)
            return False

    def forget(self, url: Path) -> None:
        with self._lock:
            self._seen.pop(_normalized(url), None)

    # -- destinations ---------------------------------------------------------

    def destination_folder(self, group: MediaGroup, root: Path) -> Path:
        home = self.home_directory
        if group is MediaGroup.IMAGES:
            return home / "Pictures"
        if group is MediaGroup.SCREENSHOTS:
            return home / "Pictures" / "Screenshot"
        if group is MediaGroup.VIDEOS:
            return home / "Videos"
        if group is MediaGroup.MUSIC:
            return home / "Music"
        if group is MediaGroup.DOCUMENTS:
            return home / "Documents"
        return root / group.folder_name

    def _source_watched_root(self, file_url: Path) -> Path | None:
        normalized_file = _normalized(file_url)
        for root in self.watched_folders:
            if normalized_file.startswith(_normalized(root) + "\\") or normalized_file.startswith(
                _normalized(root) + "/"
            ):
                return root
        return None

    def _source_root(self, url: Path) -> Path:
        watched = self._source_watched_root(url)
        if watched is not None:
            return watched
        return url.parent.parent

    def _perform_move(self, file_url: Path, group: MediaGroup, root: Path) -> tuple[Path, bool]:
        folder = self.destination_folder(group, root)
        if _normalized(folder) == _normalized(file_url.parent):
            self.forget(file_url)
            return (file_url, False)
        folder.mkdir(parents=True, exist_ok=True)
        destination = folder / file_url.name
        if destination.exists():
            stem = file_url.stem
            ext = file_url.suffix
            counter = 2
            while destination.exists():
                new_name = f"{stem} {counter}{ext}" if ext else f"{stem} {counter}"
                destination = folder / new_name
                counter += 1
        # shutil.move handles cross-drive moves (Downloads -> Pictures on
        # another volume), which os.rename cannot do on Windows.
        shutil.move(str(file_url), str(destination))
        self.forget(file_url)
        return (destination, True)

    # -- moves -----------------------------------------------------------------

    def move(
        self,
        file_url: Path,
        group: MediaGroup,
        tags: list[str] | None = None,
        now: datetime | None = None,
    ) -> Path:
        root = self._source_watched_root(file_url)
        if root is None:
            raise OutsideWatchedFolderError(str(file_url))
        destination, moved = self._perform_move(file_url, group, root)
        if not moved:
            return file_url
        record = MoveRecord(
            file_name=file_url.name,
            group=group,
            tags=list(tags or []),
            destination_name=destination.name,
            date=now or datetime.now(timezone.utc),
        )
        with self._lock:
            self.history.append(record)
        self._save_history()
        self._notify_move(record)
        return destination

    def _notify_move(self, record: MoveRecord) -> None:
        # A faulty UI/console callback must never fail a completed move.
        if self.on_move is None:
            return
        try:
            self.on_move(record)
        except Exception:
            pass

    @staticmethod
    def _parent_folder_name(group: MediaGroup) -> str:
        return {
            MediaGroup.IMAGES: "Pictures",
            MediaGroup.SCREENSHOTS: "Screenshot",
            MediaGroup.VIDEOS: "Videos",
            MediaGroup.MUSIC: "Music",
            MediaGroup.DOCUMENTS: "Documents",
        }.get(group, group.folder_name)

    def _find_record_index(self, dest_url: Path) -> int | None:
        parent_name = dest_url.parent.name
        with self._lock:
            for index in range(len(self.history) - 1, -1, -1):
                record = self.history[index]
                if (
                    record.destination_name == dest_url.name
                    and self._parent_folder_name(record.group) == parent_name
                ):
                    return index
        return None

    def correct_move(
        self, dest_url: Path, group: MediaGroup, tags: list[str]
    ) -> MoveRecord:
        index = self._find_record_index(dest_url)
        if index is None:
            raise RecordNotFoundError(str(dest_url))
        with self._lock:
            original = self.history[index]
        root = self._source_root(dest_url)
        new_dest, _ = self._perform_move(dest_url, group, root)
        updated = MoveRecord(
            file_name=original.file_name,
            group=group,
            tags=list(tags),
            destination_name=new_dest.name,
            date=original.date,
        )
        with self._lock:
            if index < len(self.history):
                self.history[index] = updated
        self._save_history()
        self._notify_move(updated)
        return updated

    def update_tags(self, dest_url: Path, tags: list[str]) -> MoveRecord | None:
        index = self._find_record_index(dest_url)
        if index is None:
            return None
        with self._lock:
            old = self.history[index]
            updated = MoveRecord(
                file_name=old.file_name,
                group=old.group,
                tags=list(tags),
                destination_name=old.destination_name,
                date=old.date,
            )
            self.history[index] = updated
        self._save_history()
        self._notify_move(updated)
        return updated
