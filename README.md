# TC Syslog Finder (macOS port)

> **macOS port** of [bsagarzazu/npp-tc-syslog-finder](https://github.com/bsagarzazu/npp-tc-syslog-finder)
> for **Nextpad++** (the macOS port of Notepad++). The search/open/clean logic is
> ported verbatim; the platform layer is reimplemented in Cocoa.
>
> **Platform mapping**
> - Folder picker: Windows COM `IFileDialog` → macOS `NSOpenPanel` (directories).
> - "Open Syslog Folder": Windows Explorer → macOS **Finder** (`NSWorkspace`).
> - File search (`FindFirstFile`) → `std::filesystem` + `NSFileManager` mtimes.
> - Config (`Get/WritePrivateProfileString` INI) → an INI file under the host's
>   plugin config dir (`NPPM_GETPLUGINSCONFIGDIR`).
>
> **Shortcuts** (Alt+Shift+L/F/C on Windows) are **not pre-bound** — the macOS
> host ignores plugin-supplied shortcuts. Use the menu items, or bind host menu
> shortcuts via `shortcuts.xml` if you want keys.
>
> **Known limitation:** the Windows plugin auto-enables Notepad++'s
> *Monitoring (tail -f)* mode. The macOS host exposes no plugin API for that, so
> the ported "Open Latest TC Syslog" opens the newest syslog and **jumps to the
> end of the file**; press the host's **Monitoring (tail -f)** toolbar button to
> start tailing.

A Notepad++ plugin to open the latest Teamcenter syslog instantly. 

### Why?
Every time you start a new Teamcenter session —which happens a lot during debugging— you need to find and open a different syslog file. Whether you check it in Teamcenter's *Help > About > Log File* or keep the syslog folder open, it feels like a tedious waste of time. I wanted to make my daily work more efficient.

This plugin replaces that whole process with a single shortcut.

### Shortcuts
* `Alt + Shift + L`: Open the latest syslog at the end of the file, with monitoring mode activated.
* `Alt + Shift + F`: Open the logs folder in Windows Explorer.
* `Alt + Shift + C`: Delete syslogs older than 7 days.

### Installation

#### Plugins Admin (Recommended)
TC Syslog Finder is an official Notepad++ plugin since `v8.9.5`. You can install it directly from the editor:
1. Open Notepad++.
2. Go to **Plugins > Plugins Admin...**
3. Search for **TC Syslog Finder**
4. Check it and click **Install**.

#### Manual Installation
1. Download `TCSyslogFinder.dll` from [Releases](https://github.com/bsagarzazu/npp-tc-syslog-finder/releases/).
2. Create the folder: `C:\Program Files\Notepad++\plugins\TCSyslogFinder\`
3. Drop the DLL inside and restart Notepad++.

### Configuration
Go to **Plugins > TC Syslog Finder > Set TC Syslog Path** and select your logs directory once. Use **Edit Settings** to change the search pattern if needed (default is `tcserver*.syslog`).

---
License: GPL-2.0
