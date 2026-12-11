# TC Syslog Finder (macOS port)

> **macOS port** of [bsagarzazu/npp-tc-syslog-finder](https://github.com/bsagarzazu/npp-tc-syslog-finder)
> for **Nextpad++** (the macOS port of Notepad++). Feature parity with the
> Windows plugin **v1.2.0**. The search/open/highlight/clean logic is ported
> verbatim; the platform layer is reimplemented in Cocoa.
>
> **Platform mapping**
> - Folder picker: Windows COM `IFileDialog` → macOS `NSOpenPanel` (directories).
> - "Open … Folder": Windows Explorer → macOS **Finder** (`NSWorkspace`).
> - File search (`FindFirstFile`) → `std::filesystem` + case-insensitive glob.
> - Config (`Get/WritePrivateProfileString` INI) → a Windows-compatible INI
>   file under the host's plugin config dir (`NPPM_GETPLUGINSCONFIGDIR`).
> - Monitoring (tail -f): toggled through `NPPM_MENUCOMMAND(IDM_VIEW_MONITORING)`,
>   which the macOS host resolves to its own Monitoring command — same
>   behavior as Windows.
>
> **Shortcuts:** Windows binds Alt+Shift+L/P/F/R/C. The macOS host only wires
> plugin shortcuts that carry ⌘ or ⌃, so this port binds **⌘⌥⇧L / ⌘⌥⇧P /
> ⌘⌥⇧F / ⌘⌥⇧R / ⌘⌥⇧C** (the Windows chords plus Command). They can be
> remapped in the Shortcut Mapper.

A Notepad++ plugin to open the latest Teamcenter syslog instantly.

### Why?
Every time you start a new Teamcenter session —which happens a lot during debugging— you need to find and open a different syslog file. Whether you check it in Teamcenter's *Help > About > Log File* or keep the syslog folder open, it feels like a tedious waste of time. This plugin replaces that whole process with a single shortcut.

### Commands
* **Open Latest TC Syslog** (⌘⌥⇧L): open the newest syslog at the end of the file, with monitoring (tail -f) mode activated.
* **Highlight Lines Containing Prefix by Level** (⌘⌥⇧P): highlight full lines in the active document that contain the configured custom prefix, colored by detected log level (ERROR/FATAL/CRITICAL, WARNING/WARN, INFO, DEBUG/TRACE, other — five configurable `#RRGGBB` colors). Run it again to clear the highlights.
* **Open Syslog Folder** (⌘⌥⇧F): open the syslogs folder in Finder.
* **Open TC Logs Root Folder** (⌘⌥⇧R): open the Teamcenter logs root folder in Finder. Detected automatically from `SIEMENS_LOGGING_ROOT` on first run.
* **Clean Old Syslogs** (⌘⌥⇧C): delete syslogs older than 7 days (threshold configurable).
* **Set TC Syslog Path** / **Edit Settings**: pick the logs directory; fine-tune search patterns, paths, the cleanup threshold, the highlight prefix and colors in the INI (opened right in the editor).

### Configuration
Go to **Plugins > TC Syslog Finder > Set TC Syslog Path** and select your logs directory once. Use **Edit Settings** to edit `TCSyslogFinder.ini` (same keys and defaults as the Windows plugin, so a config copied between platforms works):

```
[Settings]
LogsRootPath=
SyslogPath=
SyslogFilePattern=tcserver*.syslog
CustomPrefix=
CleanupFilePattern=tcserver*.syslog
CleanupThreshold=7
DebugColor=#91A0AE
InfoColor=#7FAFD4
WarningColor=#D6B66C
ErrorColor=#D17C7C
OtherColor=#A6A6A6
```

On first run, if `SIEMENS_LOGGING_ROOT` is set in the environment, `LogsRootPath` is seeded from it and `SyslogPath` is guessed as `$SIEMENS_LOGGING_ROOT/Teamcenter/ServerManagers/TcCluster/PoolA/TcServer` when that directory exists.

### Build (macOS)
```
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
make -C build
```
Produces a universal (arm64 + x86_64) `TCSyslogFinder.dylib`, minimum macOS 11.0.

---
License: GPL-2.0
