"""Port-parity tests for the Windows organizer core.

Run from the repo root:
    python -m unittest discover -s windows/tests -v
"""

import os
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from media_organizer.ai_client import (  # noqa: E402
    AIClientError,
    CustomURLClient,
    ModelCatalog,
    OllamaClient,
    SuggestionParser,
)
from media_organizer.app import strip_vision_marker  # noqa: E402
from media_organizer.organizer import (  # noqa: E402
    Classifier,
    MediaGroup,
    Organizer,
)
from media_organizer.settings import AIProvider, Settings  # noqa: E402


class ClassifierTests(unittest.TestCase):
    def test_extension_table(self):
        cases = {
            "a.jpg": MediaGroup.IMAGES,
            "a.PNG": MediaGroup.IMAGES,
            "a.mp4": MediaGroup.VIDEOS,
            "a.mkv": MediaGroup.VIDEOS,
            "a.mp3": MediaGroup.MUSIC,
            "a.flac": MediaGroup.MUSIC,
            "a.pdf": MediaGroup.DOCUMENTS,
            "a.docx": MediaGroup.DOCUMENTS,
            "a.zip": MediaGroup.ARCHIVES,
            "a.tar.gz": MediaGroup.ARCHIVES,
            "a.exe": MediaGroup.APPS,
            "a.msi": MediaGroup.APPS,
            "a.dmg": MediaGroup.APPS,
            "a.py": MediaGroup.CODE,
            "a.ps1": MediaGroup.CODE,
            "a.xyzunknown": MediaGroup.OTHER,
            "noext": MediaGroup.OTHER,
        }
        for name, expected in cases.items():
            self.assertIs(Classifier.group_for_file_name(name), expected, name)

    def test_screenshot_names_win_over_extension(self):
        self.assertIs(
            Classifier.group_for_file_name("Screenshot 2026-01-01.png"),
            MediaGroup.SCREENSHOTS,
        )
        self.assertIs(
            Classifier.group_for_file_name("Screen Shot 2026-01-01.png"),
            MediaGroup.SCREENSHOTS,
        )
        self.assertTrue(Classifier.is_screenshot_name("my-screenshot.png"))
        self.assertFalse(Classifier.is_screenshot_name("photo.png"))

    def test_partial_downloads(self):
        for name in ("a.crdownload", "a.part", "a.partial", "a.download", "a.aria2"):
            self.assertTrue(Classifier.is_partial_download(name), name)
        self.assertFalse(Classifier.is_partial_download("a.pdf"))


class AiNameTests(unittest.TestCase):
    def test_aliases(self):
        self.assertIs(MediaGroup.from_ai_name("Screenshots"), MediaGroup.SCREENSHOTS)
        self.assertIs(MediaGroup.from_ai_name(" screenshot "), MediaGroup.SCREENSHOTS)
        self.assertIs(MediaGroup.from_ai_name("photo"), MediaGroup.IMAGES)
        self.assertIs(MediaGroup.from_ai_name("installer"), MediaGroup.APPS)
        self.assertIsNone(MediaGroup.from_ai_name("nonsense"))


class OrganizerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.downloads = self.home / "Downloads"
        self.desktop = self.home / "Desktop"
        self.downloads.mkdir()
        self.desktop.mkdir()
        self.organizer = Organizer(
            watched_folders=[self.downloads, self.desktop],
            settle_seconds=3,
            home_directory=self.home,
            desktop_folder=self.desktop,
            history_file=self.home / "AppData" / "history.json",
        )

    def tearDown(self):
        self.tmp.cleanup()

    def _write(self, folder: Path, name: str, content: bytes = b"data") -> Path:
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        path.write_bytes(content)
        return path

    def test_destination_mapping(self):
        cases = {
            MediaGroup.IMAGES: self.home / "Pictures",
            MediaGroup.SCREENSHOTS: self.home / "Pictures" / "Screenshot",
            MediaGroup.VIDEOS: self.home / "Videos",
            MediaGroup.MUSIC: self.home / "Music",
            MediaGroup.DOCUMENTS: self.home / "Documents",
            MediaGroup.ARCHIVES: self.downloads / "Archives",
            MediaGroup.APPS: self.downloads / "Apps",
            MediaGroup.CODE: self.downloads / "Code",
            MediaGroup.OTHER: self.downloads / "Other",
        }
        for group, expected in cases.items():
            self.assertEqual(
                self.organizer.destination_folder(group, self.downloads), expected, group
            )

    def test_candidate_files_surface_only_and_skips(self):
        self._write(self.downloads, "photo.jpg")
        self._write(self.downloads, ".hidden.jpg")
        self._write(self.downloads, "big.crdownload")
        sub = self.downloads / "FirefoxPortable"
        self._write(sub, "inner.jpg")
        names = [p.name for p in self.organizer.candidate_files()]
        self.assertEqual(names, ["photo.jpg"])

    def test_desktop_only_screenshots(self):
        self._write(self.desktop, "Screenshot 2026-01-01.png")
        self._write(self.desktop, "notes.txt")
        self._write(self.desktop, "photo.png")
        names = [p.name for p in self.organizer.candidate_files()]
        self.assertEqual(names, ["Screenshot 2026-01-01.png"])

    def test_already_in_place_not_candidate(self):
        docs = self.home / "Documents"
        self._write(docs, "report.pdf")
        watcher = Organizer(
            watched_folders=[docs],
            settle_seconds=3,
            home_directory=self.home,
            history_file=self.home / "h.json",
        )
        self.assertEqual(watcher.candidate_files(), [])

    def test_move_and_never_overwrite(self):
        first = self._write(self.downloads, "photo.jpg", b"one")
        dest = self.organizer.move(first, MediaGroup.IMAGES)
        self.assertEqual(dest, self.home / "Pictures" / "photo.jpg")
        second = self._write(self.downloads, "photo.jpg", b"two")
        dest2 = self.organizer.move(second, MediaGroup.IMAGES)
        self.assertEqual(dest2, self.home / "Pictures" / "photo 2.jpg")
        self.assertEqual((self.home / "Pictures" / "photo.jpg").read_bytes(), b"one")
        self.assertEqual(len(self.organizer.history), 2)

    def test_archive_stays_in_source_subfolder(self):
        src = self._write(self.downloads, "backup.zip")
        dest = self.organizer.move(src, MediaGroup.ARCHIVES)
        self.assertEqual(dest, self.downloads / "Archives" / "backup.zip")

    def test_settled_requires_unchanged_window(self):
        path = self._write(self.downloads, "song.mp3")
        old = time.time() - 100
        os.utime(path, (old, old))
        self.assertFalse(self.organizer.is_settled(path, now=time.time()))
        self.assertFalse(self.organizer.is_settled(path, now=time.time() + 1))
        self.assertTrue(self.organizer.is_settled(path, now=time.time() + 3))

    def test_history_persists_and_tags_update(self):
        src = self._write(self.downloads, "clip.mp4")
        dest = self.organizer.move(src, MediaGroup.VIDEOS)
        reloaded = Organizer(
            watched_folders=[self.downloads],
            settle_seconds=3,
            home_directory=self.home,
            history_file=self.organizer.history_file,
        )
        self.assertEqual(len(reloaded.history), 1)
        updated = reloaded.update_tags(dest, ["family"])
        self.assertEqual(updated.tags, ["family"])
        self.assertEqual(reloaded.history[0].tags, ["family"])

    def test_correct_move_relocates_and_rewrites_record(self):
        src = self._write(self.downloads, "mystery.bin")
        dest = self.organizer.move(src, MediaGroup.OTHER)
        self.assertEqual(dest, self.downloads / "Other" / "mystery.bin")
        fixed = self.organizer.correct_move(dest, MediaGroup.VIDEOS, ["clip"])
        self.assertEqual(fixed.group, MediaGroup.VIDEOS)
        self.assertTrue((self.home / "Videos" / "mystery.bin").exists())
        self.assertEqual(len(self.organizer.history), 1)

    def test_faulty_on_move_callback_does_not_fail_move(self):
        def boom(_record):
            raise UnicodeEncodeError("cp1252", "x", 0, 1, "cannot encode")

        self.organizer.on_move = boom
        src = self._write(self.downloads, "photo.jpg")
        dest = self.organizer.move(src, MediaGroup.IMAGES)
        self.assertTrue(dest.exists())
        self.assertEqual(len(self.organizer.history), 1)

    def test_create_standard_folders(self):
        self.organizer.create_standard_folders()
        for rel in ("Pictures", "Pictures/Screenshot", "Music", "Videos"):
            self.assertTrue((self.home / rel).is_dir(), rel)


class SuggestionParserTests(unittest.TestCase):
    def test_strict_json(self):
        result = SuggestionParser.parse('{"group":"Images","tags":["screenshot","hi"]}')
        self.assertTrue(result.strict)
        self.assertIs(result.group, MediaGroup.IMAGES)
        self.assertEqual(result.tags, ["screenshot", "hi"])

    def test_strict_json_with_prose_around(self):
        result = SuggestionParser.parse('Here: {"group":"Music","tags":[]} done')
        self.assertTrue(result.strict)
        self.assertIs(result.group, MediaGroup.MUSIC)

    def test_loose_pattern_is_not_strict(self):
        result = SuggestionParser.parse('"group": Videos, "tags": []')
        self.assertFalse(result.strict)
        self.assertIs(result.group, MediaGroup.VIDEOS)

    def test_tags_capped_at_six(self):
        result = SuggestionParser.parse(
            '{"group":"Other","tags":["a","b","c","d","e","f","g"]}'
        )
        self.assertEqual(len(result.tags), 6)

    def test_unparseable_raises(self):
        with self.assertRaises(AIClientError) as ctx:
            SuggestionParser.parse("no json here")
        self.assertEqual(str(ctx.exception), "AI reply parse panna mudiyala")


class ModelCatalogTests(unittest.TestCase):
    def test_vision_detection(self):
        self.assertTrue(ModelCatalog.is_vision_model("llama3.2-vision"))
        self.assertTrue(ModelCatalog.is_vision_model("qwen2.5vl:7b"))
        self.assertFalse(ModelCatalog.is_vision_model("llama3.1:8b"))

    def test_preferred_qwen_vl_first(self):
        models = ModelCatalog.make_fetched(["moondream", "llava:13b", "qwen2.5vl:7b"])
        self.assertEqual(ModelCatalog.preferred(models, True), "qwen2.5vl:7b")
        self.assertEqual(ModelCatalog.preferred(models, False), "moondream")

    def test_parse_ollama_tags_and_custom_models(self):
        ollama = OllamaClient.parse_tags(
            {"models": [{"name": "llama3.1:8b"}, {"name": "llava:7b"}]}
        )
        self.assertEqual([m.name for m in ollama], ["llama3.1:8b", "llava:7b"])
        self.assertEqual(ollama[1].display_name, "llava:7b  • vision")
        custom = CustomURLClient.parse_models({"data": [{"id": "gpt-x"}]})
        self.assertEqual(custom[0].name, "gpt-x")

    def test_custom_base_normalization(self):
        self.assertEqual(
            CustomURLClient.normalized_base("http://localhost:3000/v1/"),
            "http://localhost:3000/v1",
        )
        self.assertEqual(
            CustomURLClient.normalized_base("http://localhost:3000/v1/chat/completions"),
            "http://localhost:3000/v1",
        )


class SettingsTests(unittest.TestCase):
    def test_defaults_match_macos(self):
        settings = Settings()
        self.assertIs(settings.provider, AIProvider.OLLAMA)
        self.assertEqual(settings.ollama_url, "http://localhost:11434")
        self.assertFalse(settings.send_image_to_ai)
        self.assertTrue(settings.watch_downloads)
        self.assertFalse(settings.watch_documents)
        self.assertTrue(settings.watch_desktop)
        self.assertEqual(settings.settle_seconds, 3)

    def test_settle_clamped(self):
        self.assertEqual(Settings(settle_seconds=0).settle_seconds, 3)
        self.assertEqual(Settings(settle_seconds=99).settle_seconds, 30)
        self.assertEqual(Settings(settle_seconds=1).settle_seconds, 3)

    def test_round_trip_and_listener(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "settings.json"
            settings = Settings.load(path)
            calls = []
            settings.add_listener(lambda: calls.append(True))
            settings.update(provider=AIProvider.OFF, settle_seconds=10)
            self.assertEqual(len(calls), 1)
            loaded = Settings.load(path)
            self.assertIs(loaded.provider, AIProvider.OFF)
            self.assertEqual(loaded.settle_seconds, 10)

    def test_watched_folders_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            folders = Settings().watched_folders(home)
            self.assertEqual(
                folders, [home / "Downloads", home / "Desktop"]
            )

    def test_strip_vision_marker(self):
        self.assertEqual(strip_vision_marker("llava:7b  • vision"), "llava:7b")
        self.assertEqual(strip_vision_marker("llava:7b"), "llava:7b")


if __name__ == "__main__":
    unittest.main()
