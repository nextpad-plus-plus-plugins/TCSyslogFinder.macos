// TCSyslogFinder — macOS port
// Original Windows plugin: "TC Syslog Finder" by bsagarzazu (GPL-2.0, 2026).
// https://github.com/bsagarzazu/npp-tc-syslog-finder
//
// Finds and opens the newest Siemens Teamcenter syslog file (default pattern
// "tcserver*.syslog") in a chosen folder, jumping to the end of the file so you
// can watch it grow. The whole search/open/clean logic is ported verbatim from
// the Windows source; only the platform layer changes:
//
//   • COM IFileDialog folder picker  → NSOpenPanel (canChooseDirectories=YES)
//   • ShellExecute "explore"         → -[NSWorkspace activateFileViewerSelectingURLs:]
//   • ShellExecute "open" (url)      → -[NSWorkspace openURL:]
//   • FindFirstFile newest-by-mtime  → std::filesystem + NSFileManager mtimes
//   • Get/WritePrivateProfileString  → a hand-rolled INI reader/writer over a
//                                      file in NPPM_GETPLUGINSCONFIGDIR
//   • MessageBox                     → NSAlert
//   • SetTimer(0ms) scroll-to-end    → dispatch_after (NPPM_DOOPEN is async)
//
// HOST LIMITATION (documented, not worked around): the Windows plugin enables
// Notepad++'s "Monitoring (tail -f)" mode via NPPM_MENUCOMMAND(IDM_VIEW_MONITORING).
// The macOS host's NPPM_MENUCOMMAND only honours a tiny IDM whitelist
// (New/Open/Save/Close/CloseAll — NppPluginManager.mm); IDM_VIEW_MONITORING is
// not reachable, and the host's -[MainWindowController toggleMonitoring:] /
// EditorView.monitoringMode are private (no plugin message exposes them). So we
// faithfully reproduce everything EXCEPT auto-toggling monitoring: the file is
// opened and scrolled to the end. The user can press the host's "Monitoring
// (tail -f)" toolbar button to start tailing. (No host change — playbook rule 1.)

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <cstring>
#include <string>
#include <vector>
#include <algorithm>
#include <filesystem>

namespace fs = std::filesystem;

// ── plugin identity ──────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "TC Syslog Finder";
static const int nbFunc = 9;
static const char *kRepoURL = "https://github.com/bsagarzazu/npp-tc-syslog-finder";

// INI keys / defaults (mirror the Windows TCSyslogFinder.ini "[Settings]" block).
static const char *kIniFileName        = "TCSyslogFinder.ini";
static const char *kKeyPath            = "SyslogPath";
static const char *kKeySyslogPattern   = "SyslogFilePattern";
static const char *kKeyCleanupPattern  = "CleanupFilePattern";
static const char *kKeyThreshold       = "CleanupThreshold";
static const char *kDefSyslogPattern   = "tcserver*.syslog";
static const char *kDefCleanupPattern  = "tcserver*.syslog";
static const char *kDefThreshold       = "7";

namespace {

NppData  nppData;
FuncItem funcItem[nbFunc];

// Shortcut structs: kept (so the Windows intent is documented) but left UNBOUND.
// On macOS the host ignores FuncItem._pShKey (NppPluginManager.mm:478 // TODO),
// so a default shortcut would not bind anyway — see PORTING_PLAYBOOK "Known host
// facts". Alt+Shift+L/F/C on Windows; users can add host menu shortcuts via
// shortcuts.xml <InternalCommands> keyed by the Obj-C selector if desired.

// Cached config (loaded lazily, refreshed on every command — matches Windows).
std::string gIniPath;
std::string gSyslogPath;
std::string gSyslogPattern;
std::string gCleanupPattern;
std::string gThreshold;

// ── small helpers ────────────────────────────────────────────────────────────
intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

NppHandle curSci() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 1) ? nppData._scintillaSecondHandle
                        : nppData._scintillaMainHandle;   // which==0 or -1 → main
}

std::string nsToStd(NSString *s) { return s ? std::string([s UTF8String]) : std::string(); }
NSString   *toNS(const std::string &s) { return [NSString stringWithUTF8String:s.c_str()]; }

void alert(NSAlertStyle style, const char *title, const std::string &msg) {
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = style;
        a.messageText = [NSString stringWithUTF8String:title];
        a.informativeText = toNS(msg);
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

// Trim ASCII whitespace (mirrors GetPrivateProfileString's leading/trailing trim).
std::string trim(const std::string &s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return "";
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

// ── INI read / write (faithful to Get/WritePrivateProfileString, [Settings]) ──
// Format kept Windows-compatible (key=value lines under a [Settings] header) so
// the file the user edits via "Edit Settings" reads naturally and so a config
// copied between platforms still works.
std::string iniGet(const std::string &key, const std::string &def) {
    @autoreleasepool {
        NSString *content = [NSString stringWithContentsOfFile:toNS(gIniPath)
                                                      encoding:NSUTF8StringEncoding error:nil];
        if (!content) return def;
        bool inSection = false;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:
                               [NSCharacterSet newlineCharacterSet]]) {
            std::string line = trim(nsToStd(raw));
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line.front() == '[' && line.back() == ']') {
                inSection = (trim(line.substr(1, line.size() - 2)) == "Settings");
                continue;
            }
            if (!inSection) continue;
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            if (trim(line.substr(0, eq)) == key) return trim(line.substr(eq + 1));
        }
        return def;
    }
}

// Persist all four keys (simple full-rewrite; the config is tiny). Mirrors the
// Windows behaviour where every saved value lands under [Settings].
void iniWriteAll() {
    @autoreleasepool {
        std::string out = "[Settings]\n";
        out += std::string(kKeyPath)           + "=" + gSyslogPath     + "\n";
        out += std::string(kKeySyslogPattern)  + "=" + gSyslogPattern  + "\n";
        out += std::string(kKeyCleanupPattern) + "=" + gCleanupPattern + "\n";
        out += std::string(kKeyThreshold)      + "=" + gThreshold      + "\n";
        [toNS(out) writeToFile:toNS(gIniPath) atomically:YES
                      encoding:NSUTF8StringEncoding error:nil];
    }
}

// Load config from the INI; seed from env + defaults like the Windows loadConfig().
void loadConfig() {
    @autoreleasepool {
        if (gIniPath.empty()) {
            char buf[2048] = {0};
            npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(buf), (intptr_t)buf);
            std::string dir = buf[0] ? buf
                : (nsToStd(NSHomeDirectory()) + "/Library/Application Support/Nextpad++/plugins/Config");
            [[NSFileManager defaultManager] createDirectoryAtPath:toNS(dir)
                                      withIntermediateDirectories:YES attributes:nil error:nil];
            gIniPath = dir + "/" + kIniFileName;
        }

        bool existed = [[NSFileManager defaultManager] fileExistsAtPath:toNS(gIniPath)];

        gSyslogPath     = iniGet(kKeyPath, "");
        if (gSyslogPath.empty()) {
            // Windows fell back to %SIEMENS_LOGGING_ROOT%.
            if (const char *env = getenv("SIEMENS_LOGGING_ROOT")) gSyslogPath = env;
        }
        gSyslogPattern  = iniGet(kKeySyslogPattern,  kDefSyslogPattern);
        gCleanupPattern = iniGet(kKeyCleanupPattern, kDefCleanupPattern);
        gThreshold      = iniGet(kKeyThreshold,      kDefThreshold);

        // First run: materialise the INI so "Edit Settings" has something to open.
        if (!existed) iniWriteAll();
    }
}

// ── glob matching (replaces FindFirstFile's "pattern.*" semantics) ────────────
// Supports the * and ? wildcards used by the syslog patterns (e.g. tcserver*.syslog).
// Case-insensitive, matching Windows file-system globbing.
bool globMatch(const std::string &pat, const std::string &name) {
    size_t p = 0, n = 0, star = std::string::npos, mark = 0;
    auto lc = [](char c) { return (char)tolower((unsigned char)c); };
    while (n < name.size()) {
        if (p < pat.size() && (pat[p] == '?' || lc(pat[p]) == lc(name[n]))) { ++p; ++n; }
        else if (p < pat.size() && pat[p] == '*') { star = p++; mark = n; }
        else if (star != std::string::npos) { p = star + 1; n = ++mark; }
        else return false;
    }
    while (p < pat.size() && pat[p] == '*') ++p;
    return p == pat.size();
}

// Enumerate files in dir matching pattern; return absolute paths + their mtimes.
struct Entry { std::string path; fs::file_time_type mtime; };
std::vector<Entry> findMatches(const std::string &dir, const std::string &pattern) {
    std::vector<Entry> out;
    std::error_code ec;
    fs::directory_iterator it(dir, ec), end;
    if (ec) return out;
    for (; it != end; it.increment(ec)) {
        if (ec) break;
        const fs::directory_entry &de = *it;
        std::error_code fec;
        if (!de.is_regular_file(fec) || fec) continue;
        std::string name = de.path().filename().string();
        if (!globMatch(pattern, name)) continue;
        std::error_code tec;
        auto t = fs::last_write_time(de.path(), tec);
        if (tec) continue;
        out.push_back({de.path().string(), t});
    }
    return out;
}

// ── commands ─────────────────────────────────────────────────────────────────

// 0. Open Latest TC Syslog  (Alt+Shift+L on Windows)
void openLatestSyslog() {
    @autoreleasepool {
        loadConfig();

        if (gSyslogPath.empty()) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "Path not set. Use 'Set TC Syslog Path'.");
            return;
        }

        std::vector<Entry> matches = findMatches(gSyslogPath, gSyslogPattern);
        if (matches.empty()) {
            alert(NSAlertStyleWarning, "TC Syslog Finder", "No syslog files found.");
            return;
        }

        // Newest by last-write time (== Windows CompareFileTime loop).
        auto newest = std::max_element(matches.begin(), matches.end(),
            [](const Entry &a, const Entry &b) { return a.mtime < b.mtime; });
        std::string latest = newest->path;

        if (npp(NPPM_DOOPEN, 0, (intptr_t)latest.c_str())) {
            // NPPM_DOOPEN is async on macOS (dispatches the open to the main
            // queue and returns before the buffer exists). Defer the
            // scroll-to-end so it runs after the file is actually loaded and
            // active. The Windows port used a 0 ms SetTimer for the same reason.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NppHandle sci = curSci();
                if (!sci) return;
                // Jump to the very end of the document and reveal it. (Host
                // monitoring/tail mode can't be auto-enabled — see file header.)
                nppData._sendMessage(sci, SCI_DOCUMENTEND, 0, 0);
                intptr_t nLines = nppData._sendMessage(sci, SCI_GETLINECOUNT, 0, 0);
                if (nLines > 0) {
                    intptr_t last = nLines - 1;
                    nppData._sendMessage(sci, SCI_ENSUREVISIBLE, (uintptr_t)last, 0);
                    nppData._sendMessage(sci, SCI_GOTOLINE,      (uintptr_t)last, 0);
                    nppData._sendMessage(sci, SCI_SCROLLCARET,   0, 0);
                }
            });
        }
    }
}

// 1. Open Syslog Folder  (Alt+Shift+F on Windows → Explorer; here → Finder)
void openSyslogFolder() {
    @autoreleasepool {
        loadConfig();
        if (gSyslogPath.empty()) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "Path not set. Use 'Set TC Syslog Path'.");
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:toNS(gSyslogPath) isDirectory:YES];
        // ShellExecute(..,"explore",folder,..) opens the folder in Explorer; the
        // Finder analogue is to open the directory URL (a new Finder window
        // showing its contents). Fall back to revealing it if the open fails
        // (e.g. the path no longer exists).
        if (![[NSWorkspace sharedWorkspace] openURL:url]) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        }
    }
}

// 2. Clean Old Syslogs  (Alt+Shift+C on Windows): delete files older than N days
void cleanOldSyslogs() {
    @autoreleasepool {
        loadConfig();
        if (gSyslogPath.empty()) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "Path not set. Use 'Set TC Syslog Path'.");
            return;
        }

        int threshold = atoi(gThreshold.c_str());
        if (threshold <= 0 && gThreshold != "0") threshold = 7;

        NSAlert *q = [[NSAlert alloc] init];
        q.alertStyle = NSAlertStyleWarning;
        q.messageText = @"Clean Logs";
        q.informativeText = [NSString stringWithFormat:
            @"Delete all syslogs older than %d days?", threshold];
        [q addButtonWithTitle:@"Yes"];
        [q addButtonWithTitle:@"No"];
        if ([q runModal] != NSAlertFirstButtonReturn) return;

        std::vector<Entry> matches = findMatches(gSyslogPath, gCleanupPattern);
        auto cutoff = fs::file_time_type::clock::now() - std::chrono::hours(24 * threshold);

        int deleted = 0;
        for (const Entry &e : matches) {
            if (e.mtime < cutoff) {
                std::error_code ec;
                if (fs::remove(e.path, ec) && !ec) ++deleted;
            }
        }
        // Windows showed a bare "Old logs cleaned."; include the count for clarity.
        alert(NSAlertStyleInformational, "Success",
              "Old logs cleaned (" + std::to_string(deleted) + " deleted).");
    }
}

// 4. Set TC Syslog Path: COM IFileDialog folder picker → NSOpenPanel(dir)
void setSyslogPath() {
    @autoreleasepool {
        loadConfig();
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.title = @"Select Teamcenter syslog directory";
        panel.canChooseDirectories = YES;
        panel.canChooseFiles = NO;
        panel.allowsMultipleSelection = NO;
        panel.prompt = @"Select";
        if (!gSyslogPath.empty()) {
            NSURL *cur = [NSURL fileURLWithPath:toNS(gSyslogPath) isDirectory:YES];
            if ([[NSFileManager defaultManager] fileExistsAtPath:toNS(gSyslogPath)])
                panel.directoryURL = cur;
        }
        if ([panel runModal] == NSModalResponseOK && panel.URL) {
            gSyslogPath = nsToStd(panel.URL.path);
            iniWriteAll();
        }
    }
}

// 5. Edit Settings: open the INI in the editor (verbatim behaviour).
void openSettings() {
    @autoreleasepool {
        loadConfig();
        npp(NPPM_DOOPEN, 0, (intptr_t)gIniPath.c_str());
        alert(NSAlertStyleInformational, "TC Syslog Finder",
              "Configuration file opened.\n\n"
              "Update the settings and save the file (Cmd+S).\n"
              "Changes will apply immediately on your next search.");
    }
}

// 7. GitHub Repository
void openGitHubRepo() {
    @autoreleasepool {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:toNS(kRepoURL)]];
    }
}

// 8. About TC Syslog Finder
void showAbout() {
    alert(NSAlertStyleInformational, "About TC Syslog Finder",
          "TC Syslog Finder v1.0.0 (macOS port)\n\n"
          "Instantly find and open the latest Teamcenter syslog in Nextpad++.\n\n"
          "Author: bsagarzazu\n"
          "License: GPL-2.0");
}

} // namespace

// ── plugin exports ───────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    loadConfig();
    memset(funcItem, 0, sizeof(funcItem));

    auto set = [](int i, const char *name, PFUNCPLUGINCMD fn) {
        strncpy(funcItem[i]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
        funcItem[i]._pFunc = fn;
        funcItem[i]._pShKey = nullptr;   // host ignores plugin shortcuts (see header)
        funcItem[i]._init2Check = false;
    };

    set(0, "Open Latest TC Syslog", openLatestSyslog);
    set(1, "Open Syslog Folder",    openSyslogFolder);
    set(2, "Clean Old Syslogs",     cleanOldSyslogs);
    set(3, "-",                     nullptr);              // separator
    set(4, "Set TC Syslog Path",    setSyslogPath);
    set(5, "Edit Settings",         openSettings);
    set(6, "-",                     nullptr);              // separator
    set(7, "GitHub Repository",     openGitHubRepo);
    set(8, "About TC Syslog Finder", showAbout);
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = nbFunc; return funcItem; }

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    // No toolbar icon (the Windows plugin ships none) and no notifications to
    // act on. NPPN_SHUTDOWN needs no cleanup — config is persisted eagerly.
    (void)n;
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
