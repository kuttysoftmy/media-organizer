"""Windows entry point: system-tray status window + Settings window.

Tray behaviour mirrors the macOS menu-bar app: a folder icon in the
system tray (notification area), a small status panel with recent
moves / Scan Now / Settings / Quit, and a Settings window with the
same fields. Tkinter and pystray are imported lazily so the core
(organizer / watcher / AI) stays importable and testable head-less,
and ``--scan-now`` / ``--watch`` work without a display.
"""

from __future__ import annotations

import argparse
import ctypes
import queue
import sys
import threading
import webbrowser

from . import __version__
from .ai_client import ModelCatalog, client_for
from .settings import AIProvider, Settings
from .watcher import WatcherService

KUTTYSOFT_URL = "https://kuttysoft.com"
_MUTEX_HANDLE = None


def strip_vision_marker(value: str) -> str:
    """Combo items carry a '• vision' marker; the stored name must not."""
    cleaned = value.strip()
    marker = "• vision"
    if cleaned.endswith(marker):
        cleaned = cleaned[: -len(marker)].strip()
    return cleaned


def provider_label(provider: AIProvider) -> str:
    return {
        AIProvider.OFF: "Off (rules only)",
        AIProvider.OLLAMA: "Ollama",
        AIProvider.CUSTOM: "Custom URL",
    }[provider]


def make_tray_image(size: int = 64):
    """Draw a simple folder icon with Pillow (None when Pillow missing)."""
    try:
        from PIL import Image, ImageDraw
    except Exception:
        return None
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    body = (size * 0.12, size * 0.32, size * 0.88, size * 0.82)
    tab = (size * 0.12, size * 0.20, size * 0.46, size * 0.36)
    draw.rounded_rectangle(tab, radius=size * 0.06, fill=(245, 197, 66, 255))
    draw.rounded_rectangle(body, radius=size * 0.08, fill=(250, 208, 90, 255))
    draw.rectangle(
        (body[0], size * 0.40, body[2], size * 0.48), fill=(232, 176, 48, 255)
    )
    return image


def _single_instance_mutex():
    """Windows named mutex: second GUI/watch launch exits quietly."""
    global _MUTEX_HANDLE
    if sys.platform != "win32":
        return True
    try:
        kernel32 = ctypes.windll.kernel32
        handle = kernel32.CreateMutexW(None, False, r"Local\MediaOrganizer.Windows")
        if not handle:
            return True
        if kernel32.GetLastError() == 183:  # ERROR_ALREADY_EXISTS
            kernel32.CloseHandle(handle)
            return False
        _MUTEX_HANDLE = handle
        return True
    except Exception:
        return True


def _hide_console() -> None:
    if sys.platform != "win32":
        return
    try:
        console = ctypes.windll.kernel32.GetConsoleWindow()
        if console:
            ctypes.windll.user32.ShowWindow(console, 0)  # SW_HIDE
    except Exception:
        pass


class GuiApp:
    """Tk status window + settings window, fed by a thread-safe queue."""

    def __init__(self, settings: Settings, watcher: WatcherService, use_tray: bool) -> None:
        import tkinter as tk
        import tkinter.ttk as ttk

        self.tk = tk
        self.ttk = ttk
        self.settings = settings
        self.watcher = watcher
        self.use_tray = use_tray
        self.events: queue.Queue = queue.Queue()
        self._status_message = ""
        self._tray_icon = None
        self._settings_window = None
        self._widgets: dict = {}

        self.root = tk.Tk()
        self.root.title("Media Organizer")
        self.root.geometry("372x392")
        self.root.minsize(372, 392)

        watcher.on_move = lambda record: self.events.put(("refresh", None))
        watcher.on_status = lambda msg: self.events.put(("status", msg))

        self._build_status_window()
        self._build_settings_window()
        self._wire_settings_callbacks()

        self.root.protocol("WM_DELETE_WINDOW", self._hide_status)
        self.root.after(100, self._poll_events)

    # -- status window (mirrors the macOS popover panel) -----------------------

    def _build_status_window(self) -> None:
        tk, ttk = self.tk, self.ttk
        frame = ttk.Frame(self.root, padding=16)
        frame.pack(fill="both", expand=True)
        ttk.Label(frame, text="Media Organizer", font=("Segoe UI", 14, "bold")).pack(
            anchor="w"
        )
        self._status_label = tk.Label(
            frame, text="", justify="left", anchor="nw", font=("Segoe UI", 9),
            fg="#555555",
        )
        self._status_label.pack(fill="x", pady=(10, 6))
        ttk.Separator(frame).pack(fill="x", pady=4)
        ttk.Label(
            frame, text="Recent moves", font=("Segoe UI", 9, "bold")
        ).pack(anchor="w", pady=(6, 2))
        self._recent_label = tk.Label(
            frame, text="", justify="left", anchor="nw", font=("Segoe UI", 9)
        )
        self._recent_label.pack(fill="both", expand=True)
        link = tk.Label(
            frame, text="Powered by KuttySoft", fg="#0563c1",
            font=("Segoe UI", 9, "underline"), cursor="hand2",
        )
        link.pack(pady=(6, 8))
        link.bind("<Button-1>", lambda _e: webbrowser.open(KUTTYSOFT_URL))
        buttons = ttk.Frame(frame)
        buttons.pack(fill="x")
        ttk.Button(buttons, text="Scan Now", command=self._scan_now).pack(
            side="left", expand=True, fill="x", padx=(0, 4)
        )
        ttk.Button(buttons, text="Settings", command=self.show_settings).pack(
            side="left", expand=True, fill="x", padx=4
        )
        ttk.Button(buttons, text="Quit", command=self.quit).pack(
            side="left", expand=True, fill="x", padx=(4, 0)
        )

    def refresh_status(self) -> None:
        folders = ", ".join(p.name for p in self.settings.watched_folders()) or "onnum illa"
        text = (
            f"Watching: {folders}\n"
            "Moves to: Pictures, Pictures/Screenshot, Videos, Music, Documents\n"
            f"AI: {provider_label(self.settings.provider)}"
        )
        try:
            pending = len(self.watcher.organizer.candidate_files())
        except Exception:
            pending = 0
        if pending > 0:
            text += f"\nWaiting: {pending} files"
        if self.watcher.last_ai_error:
            text += f"\nAI error: {self.watcher.last_ai_error}"
        elif self._status_message:
            text += f"\n{self._status_message}"
        self._status_label.configure(text=text)

        recent = list(self.watcher.organizer.history[-8:])[::-1]
        if not recent:
            self._recent_label.configure(
                text="Move history illa. File vandha inga theriyum."
            )
        else:
            lines = []
            for record in recent:
                line = f"{record.file_name} → {record.group.folder_name}"
                if record.tags:
                    line += "  [" + ", ".join(record.tags) + "]"
                lines.append(line)
            self._recent_label.configure(text="\n".join(lines))

    def _hide_status(self) -> None:
        # Closing the panel hides it to the tray; Quit really exits.
        self.root.withdraw()

    def show_status(self) -> None:
        self.refresh_status()
        self.root.deiconify()
        self.root.lift()
        self.root.focus_force()

    def _scan_now(self) -> None:
        threading.Thread(target=self._scan_worker, daemon=True).start()
        self.root.after(800, self.refresh_status)

    def _scan_worker(self) -> None:
        try:
            self.watcher.scan_once(force=True)
        except Exception as exc:
            self.events.put(("status", f"Scan fail: {exc}"))

    # -- settings window ---------------------------------------------------------

    def _build_settings_window(self) -> None:
        tk, ttk = self.tk, self.ttk
        win = tk.Toplevel(self.root)
        win.title("Media Organizer Settings")
        win.geometry("560x620")
        win.minsize(560, 620)
        self._settings_window = win
        w = self._widgets

        outer = ttk.Frame(win, padding=16)
        outer.pack(fill="both", expand=True)

        def section(text: str) -> None:
            ttk.Label(outer, text=text, font=("Segoe UI", 10, "bold")).pack(
                anchor="w", pady=(10, 4)
            )

        def check(text: str, var) -> None:
            ttk.Checkbutton(outer, text=text, variable=var).pack(anchor="w")

        def row(label: str, widget, **pack_kw) -> None:
            row_frame = ttk.Frame(outer)
            row_frame.pack(fill="x", pady=2)
            ttk.Label(row_frame, text=label, width=14, anchor="e").pack(side="left")
            widget.pack(side="left", fill="x", expand=True, **pack_kw)

        section("Watched folders (auto-move)")
        w["watch_downloads"] = tk.BooleanVar(value=True)
        w["watch_documents"] = tk.BooleanVar(value=False)
        w["watch_desktop"] = tk.BooleanVar(value=True)
        check("Downloads", w["watch_downloads"])
        check("Documents", w["watch_documents"])
        check("Desktop (screenshots only)", w["watch_desktop"])

        settle_frame = ttk.Frame(outer)
        settle_frame.pack(fill="x", pady=(6, 2))
        ttk.Label(settle_frame, text="Settle time:", width=14, anchor="e").pack(side="left")
        w["settle"] = tk.DoubleVar(value=3)
        w["settle_value"] = tk.StringVar(value="3s")
        ttk.Scale(
            settle_frame, from_=3, to=30, variable=w["settle"],
            command=lambda _v: w["settle_value"].set(f"{int(w['settle'].get())}s"),
        ).pack(side="left", fill="x", expand=True)
        ttk.Label(settle_frame, textvariable=w["settle_value"], width=5).pack(side="left")

        section("AI provider")
        w["provider"] = tk.StringVar()
        provider_combo = ttk.Combobox(
            outer, textvariable=w["provider"], state="readonly",
            values=[p.label for p in AIProvider],
        )
        row("Provider:", provider_combo)

        w["ollama_url"] = tk.StringVar()
        row("Ollama URL:", ttk.Entry(outer, textvariable=w["ollama_url"]))
        w["ollama_model"] = tk.StringVar()
        row("Ollama model:", ttk.Combobox(outer, textvariable=w["ollama_model"]))
        w["custom_url"] = tk.StringVar()
        row(
            "Custom URL:",
            ttk.Entry(outer, textvariable=w["custom_url"]),
        )
        w["custom_model"] = tk.StringVar()
        row("Custom model:", ttk.Combobox(outer, textvariable=w["custom_model"]))
        w["custom_key"] = tk.StringVar()
        row("API key:", ttk.Entry(outer, textvariable=w["custom_key"], show="*"))

        fetch_frame = ttk.Frame(outer)
        fetch_frame.pack(fill="x", pady=(6, 2))
        ttk.Button(fetch_frame, text="Fetch Models", command=self._fetch_models).pack(
            side="left"
        )
        w["fetch_status"] = tk.StringVar()
        ttk.Label(fetch_frame, textvariable=w["fetch_status"]).pack(
            side="left", padx=(8, 0)
        )

        w["vision_hint"] = tk.StringVar()
        ttk.Label(
            outer, textvariable=w["vision_hint"], wraplength=520, justify="left"
        ).pack(anchor="w", pady=(4, 2))
        self._vision_hint_label = outer.winfo_children()[-1]

        w["send_image"] = tk.BooleanVar(value=False)
        check("Send image content to AI", w["send_image"])
        ttk.Label(
            outer,
            text="Default OFF: AI filename mattum paakkum. ON na Custom URL la image veliya pogum.",
            foreground="#c00000", wraplength=520, justify="left",
        ).pack(anchor="w")

        test_frame = ttk.Frame(outer)
        test_frame.pack(fill="x", pady=(10, 2))
        ttk.Button(test_frame, text="Test Connection", command=self._test_connection).pack(
            side="left"
        )
        w["test_result"] = tk.StringVar()
        ttk.Label(test_frame, textvariable=w["test_result"], wraplength=340).pack(
            side="left", padx=(8, 0)
        )

        link = tk.Label(
            outer, text="Powered by KuttySoft", fg="#0563c1",
            font=("Segoe UI", 9, "underline"), cursor="hand2",
        )
        link.pack(anchor="e", pady=(12, 0))
        link.bind("<Button-1>", lambda _e: webbrowser.open(KUTTYSOFT_URL))

        win.protocol("WM_DELETE_WINDOW", self._close_settings)
        win.withdraw()

    def _wire_settings_callbacks(self) -> None:
        # Match macOS: any control change saves (debounced per keystroke).
        self._save_after_id = None
        for key in (
            "watch_downloads", "watch_documents", "watch_desktop", "settle",
            "provider", "ollama_url", "ollama_model", "custom_url",
            "custom_model", "custom_key", "send_image",
        ):
            self._widgets[key].trace_add("write", self._schedule_save)

    def _schedule_save(self, *_args) -> None:
        if self._save_after_id is not None:
            try:
                self.root.after_cancel(self._save_after_id)
            except Exception:
                pass
        self._save_after_id = self.root.after(400, self._save_all)

    def _load_values(self) -> None:
        w, s = self._widgets, self.settings
        w["watch_downloads"].set(s.watch_downloads)
        w["watch_documents"].set(s.watch_documents)
        w["watch_desktop"].set(s.watch_desktop)
        w["settle"].set(s.settle_seconds)
        w["settle_value"].set(f"{s.settle_seconds}s")
        w["provider"].set(s.provider.label)
        w["ollama_url"].set(s.ollama_url)
        w["ollama_model"].set(s.ollama_model)
        w["custom_url"].set(s.custom_url)
        w["custom_model"].set(s.custom_model)
        w["custom_key"].set(s.custom_api_key)
        w["send_image"].set(s.send_image_to_ai)
        self._update_vision_hint()

    def _current_model(self, provider: AIProvider) -> str:
        key = "custom_model" if provider is AIProvider.CUSTOM else "ollama_model"
        return strip_vision_marker(self._widgets[key].get())

    def _save_all(self) -> None:
        self._save_after_id = None
        w = self._widgets
        label = w["provider"].get()
        provider = next((p for p in AIProvider if p.label == label), AIProvider.OLLAMA)
        self.settings.update(
            watch_downloads=bool(w["watch_downloads"].get()),
            watch_documents=bool(w["watch_documents"].get()),
            watch_desktop=bool(w["watch_desktop"].get()),
            settle_seconds=int(w["settle"].get()),
            provider=provider,
            ollama_url=w["ollama_url"].get(),
            ollama_model=strip_vision_marker(w["ollama_model"].get()),
            custom_url=w["custom_url"].get(),
            custom_model=strip_vision_marker(w["custom_model"].get()),
            custom_api_key=w["custom_key"].get(),
            send_image_to_ai=bool(w["send_image"].get()),
        )
        self._update_vision_hint()
        self.refresh_status()

    def _update_vision_hint(self) -> None:
        w = self._widgets
        if "vision_hint" not in w:
            return
        label = w["provider"].get() if "provider" in w else ""
        provider = next((p for p in AIProvider if p.label == label), self.settings.provider)
        if provider is AIProvider.OFF:
            text, color = "AI OFF — extension rules mattum.", "#555555"
        elif not w["send_image"].get():
            text, color = "Image AI-ku anuppadhaala vision model thevai illa.", "#555555"
        else:
            model = self._current_model(provider)
            if not model:
                text, color = "Fetch Models panni vision model select pannu (• vision tag).", "#b26a00"
            elif ModelCatalog.is_vision_model(model):
                text, color = f"Vision model ok: {model}", "#1e7d32"
            else:
                text, color = f"⚠ {model} vision illa — image puriyaadhu. Vision model select pannu.", "#c00000"
        w["vision_hint"].set(text)
        try:
            self._vision_hint_label.configure(foreground=color)
        except Exception:
            pass

    def show_settings(self) -> None:
        self._save_all()
        self._load_values()
        win = self._settings_window
        win.deiconify()
        win.lift()
        win.focus_force()

    def _close_settings(self) -> None:
        # Match macOS windowWillClose: save everything on close.
        self._save_all()
        self._settings_window.withdraw()
        self.refresh_status()

    def _fetch_models(self) -> None:
        self._save_all()
        self._widgets["fetch_status"].set("Fetching...")
        client = client_for(self.settings.provider)
        if client is None:
            self._widgets["fetch_status"].set("Provider OFF.")
            return
        provider = self.settings.provider

        def worker() -> None:
            try:
                models = client.fetch_models(self.settings)
                self.events.put(("fetch_ok", (models, provider)))
            except Exception as exc:
                self.events.put(("fetch_fail", str(exc)))

        threading.Thread(target=worker, daemon=True).start()

    def _apply_fetched_models(self, models, provider: AIProvider) -> None:
        key = "custom_model" if provider is AIProvider.CUSTOM else "ollama_model"
        combo_var = self._widgets[key]
        current = strip_vision_marker(combo_var.get())
        # Rebuild the combobox items: find the widget by its variable.
        combo = self._find_combobox(self._settings_window, combo_var)
        if combo is not None:
            combo.configure(values=[m.display_name for m in models])
        if not current:
            picked = ModelCatalog.preferred(models, self.settings.send_image_to_ai)
            if picked:
                combo_var.set(picked)
                if provider is AIProvider.CUSTOM:
                    self.settings.update(custom_model=picked)
                else:
                    self.settings.update(ollama_model=picked)
        else:
            combo_var.set(current)
        vision_count = sum(1 for m in models if m.is_vision_likely)
        self._widgets["fetch_status"].set(f"{len(models)} models. Vision: {vision_count}")
        self._update_vision_hint()

    def _find_combobox(self, widget, var):
        for child in widget.winfo_children():
            if type(child).__name__ == "Combobox":
                try:
                    if str(child.cget("textvariable")) == str(var):
                        return child
                except Exception:
                    pass
            found = self._find_combobox(child, var)
            if found is not None:
                return found
        return None

    def _test_connection(self) -> None:
        self._save_all()
        self._widgets["test_result"].set("Testing...")
        client = client_for(self.settings.provider)
        if client is None:
            self._widgets["test_result"].set("Provider OFF. Rules mode dhaan.")
            return

        def worker() -> None:
            try:
                message = client.test_connection(self.settings)
                self.events.put(("test_ok", message))
            except Exception as exc:
                self.events.put(("test_fail", str(exc)))

        threading.Thread(target=worker, daemon=True).start()

    # -- event queue / tray / lifecycle -------------------------------------------

    def _poll_events(self) -> None:
        try:
            while True:
                kind, payload = self.events.get_nowait()
                if kind == "refresh":
                    self._status_message = ""
                    self.refresh_status()
                elif kind == "status":
                    self._status_message = str(payload)
                    self.refresh_status()
                elif kind == "show_status":
                    self.show_status()
                elif kind == "scan":
                    self._scan_now()
                elif kind == "settings":
                    self.show_settings()
                elif kind == "quit":
                    self.quit()
                    return
                elif kind == "fetch_ok":
                    models, provider = payload
                    self._apply_fetched_models(models, provider)
                elif kind == "fetch_fail":
                    self._widgets["fetch_status"].set(f"Fetch fail: {payload}")
                elif kind == "test_ok":
                    self._widgets["test_result"].set(str(payload))
                elif kind == "test_fail":
                    self._widgets["test_result"].set(f"Fail: {payload}")
        except queue.Empty:
            pass
        try:
            self.root.after(100, self._poll_events)
        except Exception:
            pass

    def start_tray(self) -> bool:
        """Start the notification-area icon in a daemon thread."""
        if not self.use_tray:
            return False
        image = make_tray_image()
        if image is None:
            return False
        try:
            import pystray
        except Exception:
            return False
        try:
            menu = pystray.Menu(
                pystray.MenuItem("Media Organizer", lambda: self.events.put(("show_status", None)), default=True),
                pystray.MenuItem("Scan Now", lambda: self.events.put(("scan", None))),
                pystray.MenuItem("Settings", lambda: self.events.put(("settings", None))),
                pystray.Menu.SEPARATOR,
                pystray.MenuItem("Quit", lambda: self.events.put(("quit", None))),
            )
            icon = pystray.Icon("MediaOrganizer", image, "Media Organizer", menu)
            self._tray_icon = icon
            threading.Thread(target=icon.run, daemon=True, name="moz-tray").start()
            return True
        except Exception:
            self._tray_icon = None
            return False

    def quit(self) -> None:
        try:
            self._save_all()
        except Exception:
            pass
        self.watcher.stop()
        if self._tray_icon is not None:
            try:
                self._tray_icon.stop()
            except Exception:
                pass
            self._tray_icon = None
        try:
            self.root.destroy()
        except Exception:
            pass

    def run(self, open_settings: bool = False) -> None:
        self.refresh_status()
        if self.start_tray():
            # Tray app: start hidden in the tray like the macOS accessory app.
            self.root.withdraw()
            if open_settings:
                self.show_settings()
        elif open_settings:
            self.show_settings()
        self.root.mainloop()


def _utf8_stdio() -> None:
    # Windows consoles often use cp1252, which cannot encode '→'.
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")  # type: ignore[attr-defined]
        except Exception:
            pass


def main(argv: list[str] | None = None) -> int:
    _utf8_stdio()
    parser = argparse.ArgumentParser(prog="MediaOrganizer", description="Media Organizer (Windows)")
    parser.add_argument("--version", action="store_true", help="print version and exit")
    parser.add_argument("--scan-now", action="store_true", help="one forced scan, then exit")
    parser.add_argument("--watch", action="store_true", help="console watcher (no GUI)")
    parser.add_argument("--settings", action="store_true", help="open the Settings window on launch")
    parser.add_argument("--no-tray", action="store_true", help="disable the system-tray icon")
    args = parser.parse_args(argv)

    if args.version:
        print(f"MediaOrganizer {__version__} (Windows)")
        return 0

    settings = Settings.load()
    watcher = WatcherService(settings)

    if args.scan_now:
        watcher.on_move = lambda record: print(
            f"{record.file_name} → {record.group.folder_name}"
        )
        watcher.on_status = print
        try:
            watcher.scan_once(force=True)
            watcher.flush_ai(timeout=35)
        finally:
            watcher._ai_pool.shutdown(wait=True)
        return 0

    if args.watch:
        if not _single_instance_mutex():
            print("Media Organizer already running.")
            return 2
        watcher.on_move = lambda record: print(
            f"{record.file_name} → {record.group.folder_name}", flush=True
        )
        watcher.on_status = lambda msg: print(msg, flush=True)
        watcher.start()
        print("Media Organizer watching... Ctrl+C to quit.")
        try:
            while True:
                threading.Event().wait(3600)
        except KeyboardInterrupt:
            pass
        finally:
            watcher.stop()
        return 0

    # GUI mode.
    if not _single_instance_mutex():
        return 2
    _hide_console()
    watcher.on_move = None
    app = GuiApp(settings, watcher, use_tray=not args.no_tray)
    # WatcherService registered settings.reload_settings as a listener in
    # __init__; GuiApp saves via Settings.update which notifies it.
    watcher.start()
    try:
        app.run(open_settings=args.settings)
    finally:
        watcher.stop()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
