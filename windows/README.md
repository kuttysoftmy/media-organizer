# Media Organizer — Windows

Windows port of the macOS menu-bar app in `../Sources`. Downloads
folder-la pudhu files vandha, type-wise group folders-ku auto-move pannum.

System tray-la chinna folder icon varum (taskbar tray, hidden icons
arrow click panna theriyum). Icon double-click / right-click menu:
status panel (recent moves, Scan Now, Settings, Quit). Dock/taskbar
icon illa — macOS `LSUIElement` accessory app maari dhaan.

## Install (release zip)

1. `MediaOrganizer-v<version>-windows-x64.zip`-a GitHub Releases-la
   irundhu download panni unzip pannu.
2. Unzip folder-la:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install_windows.ps1
   ```

   Default install: `%LOCALAPPDATA%\Programs\MediaOrganizer`,
   Start Menu + Desktop shortcuts create aagum.
   Startup-la auto-run venum na `-AddToStartup` add pannu.
   Shortcut venaam na `-NoDesktopShortcut`.

3. Desktop-la "Media Organizer" shortcut double-click pannu.

Uninstall:

```powershell
powershell -ExecutionPolicy Bypass -File .\install_windows.ps1 -Uninstall
# settings/history-um delete panna: -Uninstall -PurgeData
```

## First launch mukkiyam

Auto-move mode default ON (macOS maari). App open panna, Downloads-la
already irukka unchanged files-um (settle time apram) group
folders-ku move aagum. Vendama na Settings-la Downloads checkbox off pannu.

Settings/history: `%APPDATA%\MediaOrganizer\settings.json` +
`history.json` (macOS `UserDefaults` + `Library/Application Support`
maari). Uninstall-la data keep aagum; `-PurgeData` kudutha dhaan delete.

## Groups

Images, screenshots, videos, music and documents user profile
folders-ku pogum. Archives, Apps, Code, Other source folder-kulla
(Downloads) subfolder.

| Group | Destination | Files |
|---|---|---|
| Images | `%USERPROFILE%\Pictures` | jpg png gif webp heic svg avif ... |
| Screenshots | `%USERPROFILE%\Pictures\Screenshot` | Screenshot / Screen Shot peru ulla files |
| Videos | `%USERPROFILE%\Videos` | mp4 mov mkv avi webm ... |
| Music | `%USERPROFILE%\Music` | mp3 wav flac aac ogg ... |
| Documents | `%USERPROFILE%\Documents` | pdf doc docx xls pptx txt md epub csv ... |
| Archives | `Downloads\Archives` | zip tar gz 7z rar ... |
| Apps | `Downloads\Apps` | dmg pkg iso exe msi ... |
| Code | `Downloads\Code` | swift py js json sh ps1 bat cmd cs ... |
| Other | `Downloads\Other` | ellame vera |

Windows addition: `ps1`, `bat`, `cmd`, `cs` Code group-la add
panniyachu. Matha extension table macOS app-oda exact-ae.

Name conflict na `photo 2.jpg` nu rename aagum, overwrite illa.
Launch-la `Pictures`, `Pictures\Screenshot`, `Music`, `Videos` folders
create aagum (illana).

Desktop-la irukka screenshots-um auto-move aagum. Desktop watcher
screenshots mattum dhaan thodum, vera Desktop files-a touch pannaadhu.
Windows screenshot peru `Screenshot ...` / `Screen Shot ...` na
rendume match aagum (Snipping Tool / Win+Shift+S names-um).

Safety: hidden files (`.` prefix), `.crdownload`/`.part` maari partial
downloads, subfolder ulla files ellam skip. File settleSeconds
(default 3s) size same-a irundha mattum dhaan move.

## AI settings

Settings window-la Provider pick pannu:

- **Off (rules only)** — extension rules mattum, internet thevai illa.
- **Ollama (local)** — `http://localhost:11434`, model blank na first
  Ollama model use pannum. AI fail aana rules fallback.
- **Custom URL** — OpenAI-compatible base URL + model + optional API key.
  Example: EasyCLIProxyAPI oda local URL, `.../v1` varaikkum kudukanum,
  app `/chat/completions` serkum.

AI ku default filename mattum dhaan pogum. "Send image content to AI"
ON panna dhaan image bytes pogum (Custom URL na image PC-a vittu veliya pogum).

Fetch Models button provider models list fetch panni selector-la kaattum.
Vision models-uku `• vision` tag varum. Model blank na, image-send ON
bodhu best vision model auto-pick aagum (qwen-vl preferred). Rules
files-a instant move pannum; AI background-la tags/correction mattum seiyum.

Test Connection button server reach aagudha nu kaatum.

## CLI

Tray app dhaan main mode, aana CLI flags-um irukku:

```powershell
MediaOrganizer.exe --version     # version print panni exit
MediaOrganizer.exe --scan-now    # one forced scan, apram exit
MediaOrganizer.exe --watch       # console watcher (no GUI, Ctrl+C quit)
MediaOrganizer.exe --settings    # Settings window-oda launch
MediaOrganizer.exe --no-tray     # tray icon illaama GUI mattum
```

## Run from source (no build)

Python 3.11+ venum. Core (organizer/watcher/AI/settings) stdlib mattum;
tray icon-ku mattum `pystray` + `Pillow`:

```powershell
cd windows
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python -m media_organizer            # tray + GUI
python -m media_organizer --scan-now # one-time scan
```

## Build

```powershell
powershell -ExecutionPolicy Bypass -File windows\build_windows.ps1
```

Output: `windows\dist\MediaOrganizer.exe` (single file) +
`windows\dist\MediaOrganizer-v<version>-windows-x64.zip`
(exe + `install_windows.ps1` + this README) + `SHA256SUMS.txt`.
Build venv `windows\.venv-build`-la create aagum.

## Tests

```powershell
python -m unittest discover -s windows/tests -v
```

## macOS ↔ Windows mapping

| macOS | Windows |
|---|---|
| Menu bar `NSStatusItem` folder icon | System tray icon (`pystray`) |
| Popover panel | Status window (tray click) |
| Settings `NSWindow` | Settings window (Tkinter/ttk) |
| `UserDefaults` | `%APPDATA%\MediaOrganizer\settings.json` |
| `~/Library/Application Support/MediaOrganizer/history.json` | `%APPDATA%\MediaOrganizer\history.json` |
| `build_app.sh` → `MediaOrganizer.app` | `build_windows.ps1` → `MediaOrganizer.exe` + release zip |
| Swift (AppKit/Foundation) | Python 3 stdlib core, PyInstaller single-file exe |

Powered by [KuttySoft](https://kuttysoft.com)
