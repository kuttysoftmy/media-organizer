# Media Organizer

Mac menu bar app. Downloads folder-la pudhu files vandha, type-wise
group folders-ku auto-move pannum.

## Open panna

```bash
open /Users/kiss/media-organizer/MediaOrganizer.app
```

Illa Finder-la double-click pannu. Top menu bar-la chinna folder icon varum
(Dock icon illa, CaffeinateBar maari). Icon click panna panel: recent moves,
Scan Now, Settings, Quit.

## First launch mukkiyam

Auto-move mode default ON. App open panna, Downloads-la already irukka
unchanged files-um (settle time apram) group folders-ku move aagum.
Vendama na Settings-la Downloads checkbox off pannu.

## Groups

Images, screenshots, videos, music and documents user profile folders-ku
pogum. Archives, Apps, Code, Other source folder-kulla (Downloads) subfolder.

| Group | Destination | Files |
|---|---|---|
| Images | `~/Pictures` | jpg png gif webp heic svg avif ... |
| Screenshots | `~/Pictures/Screenshot` | Screenshot / Screen Shot peru ulla files |
| Videos | `~/Videos` | mp4 mov mkv avi webm ... |
| Music | `~/Music` | mp3 wav flac aac ogg ... |
| Documents | `~/Documents` | pdf doc docx xls pptx txt md epub csv ... |
| Archives | `Downloads/Archives` | zip tar gz 7z rar ... |
| Apps | `Downloads/Apps` | dmg pkg iso exe ... |
| Code | `Downloads/Code` | swift py js json sh ... |
| Other | `Downloads/Other` | ellame vera |

Name conflict na `photo 2.jpg` nu rename aagum, overwrite illa.
Launch-la `Pictures`, `Pictures/Screenshot`, `Music`, `Videos` folders
create aagum (illana).

Desktop-la irukka screenshots-um auto-move aagum. Desktop watcher
screenshots mattum dhaan thodum, vera Desktop files-a touch pannaadhu.

Safety: hidden files, `.crdownload`/`.part` maari partial downloads,
subfolder ulla files ellam skip. File settleSeconds (default 3s) size
same-a irundha mattum dhaan move.

## AI settings

Settings window-la Provider pick pannu:

- **Off (rules only)** — extension rules mattum, internet thevai illa.
- **Ollama (local)** — `http://localhost:11434`, model blank na first
  Ollama model use pannum. AI fail aana rules fallback.
- **Custom URL** — OpenAI-compatible base URL + model + optional API key.
  Example: EasyCLIProxyAPI oda local URL, `.../v1` varaikkum kudukanum,
  app `/chat/completions` serkum.

AI ku default filename mattum dhaan pogum. "Send image content to AI"
ON panna dhaan image bytes pogum (Custom URL na image Mac-a vittu veliya pogum).

Fetch Models button provider models list fetch panni selector-la kaattum.
Vision models-uku `• vision` tag varum. Model blank na, image-send ON bodhu
best vision model auto-pick aagum (qwen-vl preferred). Rules files-a
instant move pannum; AI background-la tags/correction mattum seiyum.

Test Connection button server reach aagudha nu kaatum.

## Build

```bash
./build_app.sh
```

## Windows

Windows port `windows/` folder-la irukku. Same rules, same groups,
same AI providers — system tray icon, Settings window, single-file
`MediaOrganizer.exe`. Release zip-la `install_windows.ps1` irukkum;
details [`windows/README.md`](windows/README.md)-la.

```powershell
powershell -ExecutionPolicy Bypass -File windows\build_windows.ps1
powershell -ExecutionPolicy Bypass -File windows\install_windows.ps1 -AddToStartup
```

Powered by [KuttySoft](https://kuttysoft.com)
