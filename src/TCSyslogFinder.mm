// TCSyslogFinder — macOS port
// Original Windows plugin: "TC Syslog Finder" v1.2.0 by bsagarzazu (GPL-2.0, 2026).
// https://github.com/bsagarzazu/npp-tc-syslog-finder
//
// Finds and opens the newest Siemens Teamcenter syslog file (default pattern
// "tcserver*.syslog") in a chosen folder, enables the host's Monitoring
// (tail -f) mode and jumps to the end of the file so you can watch it grow.
// Also: highlight log lines containing a configured prefix colored by their
// detected level, open the syslog / TC logs root folders in Finder, and clean
// syslogs older than a threshold. The whole search/open/highlight/clean logic
// is ported verbatim from the Windows source; only the platform layer changes:
//
//   • COM IFileDialog folder picker  → NSOpenPanel (canChooseDirectories=YES)
//   • ShellExecute "explore"         → -[NSWorkspace openURL:] on the dir URL
//   • ShellExecute "open" (url)      → -[NSWorkspace openURL:]
//   • FindFirstFile newest-by-mtime  → std::filesystem directory scan
//   • Get/WritePrivateProfileString  → a hand-rolled INI reader/writer over a
//                                      file in NPPM_GETPLUGINSCONFIGDIR
//   • MessageBox                     → NSAlert
//   • SetTimer(0ms) monitor+scroll   → dispatch_after (NPPM_DOOPEN is async)
//   • WideCharToMultiByte for the    → not needed: the INI is read as UTF-8,
//     prefix → UTF-8 target search     which is what Scintilla searches
//
// Monitoring: the Windows plugin toggles IDM_VIEW_MONITORING via
// NPPM_MENUCOMMAND. The macOS host resolves that same command id (44097)
// through NppCommandDispatch (PR #434) to toggleMonitoring:, so the port now
// has full parity here. (Earlier revisions of this port predate PR #434 and
// documented this as impossible — that limitation is gone.)
//
// Shortcuts: Windows binds Alt+Shift+L/P/F/R/C. The macOS host wires
// FuncItem._pShKey only when the chord carries Command or Control (an
// Option-only chord would shadow typed characters), so the port binds
// ⌘⌥⇧L/P/F/R/C — the Windows chords plus Command.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <cstring>
#include <cstdlib>
#include <string>
#include <vector>
#include <set>
#include <algorithm>
#include <filesystem>

namespace fs = std::filesystem;

// ── plugin identity ──────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "TC Syslog Finder";
static const int nbFunc = 12;
static const char *kRepoURL = "https://github.com/bsagarzazu/npp-tc-syslog-finder";

// IDM_VIEW_MONITORING (menuCmdID.h: IDM(40000) + 4000 + 97). The host maps it
// to toggleMonitoring: in NppCommandDispatch.mm — same toggle semantics as the
// Windows menu command.
static const int kIdmViewMonitoring = 44097;

// INI keys / defaults (mirror the Windows TCSyslogFinder.ini "[Settings]"
// block exactly — key names, defaults and order — so a config copied between
// platforms still works).
static const char *kIniFileName        = "TCSyslogFinder.ini";
static const char *kKeyRootPath        = "LogsRootPath";
static const char *kKeyPath            = "SyslogPath";
static const char *kKeySyslogPattern   = "SyslogFilePattern";
static const char *kKeyCustomPrefix    = "CustomPrefix";
static const char *kKeyCleanupPattern  = "CleanupFilePattern";
static const char *kKeyThreshold       = "CleanupThreshold";
static const char *kKeyDebugColor      = "DebugColor";
static const char *kKeyInfoColor       = "InfoColor";
static const char *kKeyWarningColor    = "WarningColor";
static const char *kKeyErrorColor      = "ErrorColor";
static const char *kKeyOtherColor      = "OtherColor";
static const char *kDefSyslogPattern   = "tcserver*.syslog";
static const char *kDefCleanupPattern  = "tcserver*.syslog";
static const char *kDefThreshold       = "7";
static const char *kDefDebugColor      = "#91A0AE";
static const char *kDefInfoColor       = "#7FAFD4";
static const char *kDefWarningColor    = "#D6B66C";
static const char *kDefErrorColor      = "#D17C7C";
static const char *kDefOtherColor      = "#A6A6A6";

namespace {

NppData  nppData;
FuncItem funcItem[nbFunc];

// Default shortcuts: the Windows Alt+Shift chords with Command added (the
// host only binds chords carrying Cmd or Ctrl; see file header).
ShortcutKey skSyslog    = { /*ctrl*/false, /*alt*/true, /*shift*/true, /*cmd*/true, 'L' };
ShortcutKey skHighlight = { false, true, true, true, 'P' };
ShortcutKey skFolder    = { false, true, true, true, 'F' };
ShortcutKey skRoot      = { false, true, true, true, 'R' };
ShortcutKey skClean     = { false, true, true, true, 'C' };

// Cached config (loaded lazily, refreshed on every command — matches Windows).
std::string gIniPath;
std::string gRootPath;
std::string gSyslogPath;
std::string gSyslogPattern;
std::string gCustomPrefix;
std::string gCleanupPattern;
std::string gThreshold;
std::string gDebugColor;
std::string gInfoColor;
std::string gWarningColor;
std::string gErrorColor;
std::string gOtherColor;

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

intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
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

// Persist every key (simple full-rewrite; the config is tiny). Key order
// mirrors the Windows first-run save sequence.
void iniWriteAll() {
    @autoreleasepool {
        std::string out = "[Settings]\n";
        out += std::string(kKeyRootPath)       + "=" + gRootPath       + "\n";
        out += std::string(kKeyPath)           + "=" + gSyslogPath     + "\n";
        out += std::string(kKeySyslogPattern)  + "=" + gSyslogPattern  + "\n";
        out += std::string(kKeyCustomPrefix)   + "=" + gCustomPrefix   + "\n";
        out += std::string(kKeyCleanupPattern) + "=" + gCleanupPattern + "\n";
        out += std::string(kKeyThreshold)      + "=" + gThreshold      + "\n";
        out += std::string(kKeyDebugColor)     + "=" + gDebugColor     + "\n";
        out += std::string(kKeyInfoColor)      + "=" + gInfoColor      + "\n";
        out += std::string(kKeyWarningColor)   + "=" + gWarningColor   + "\n";
        out += std::string(kKeyErrorColor)     + "=" + gErrorColor     + "\n";
        out += std::string(kKeyOtherColor)     + "=" + gOtherColor     + "\n";
        [toNS(out) writeToFile:toNS(gIniPath) atomically:YES
                      encoding:NSUTF8StringEncoding error:nil];
    }
}

// Load config from the INI; on first run seed from the environment and
// materialise the file, exactly like the Windows loadConfig():
//   LogsRootPath ← $SIEMENS_LOGGING_ROOT, and SyslogPath ← the guessed
//   <root>/Teamcenter/ServerManagers/TcCluster/PoolA/TcServer when that
//   directory exists.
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

        gRootPath       = iniGet(kKeyRootPath,       "");
        gSyslogPath     = iniGet(kKeyPath,           "");
        gSyslogPattern  = iniGet(kKeySyslogPattern,  kDefSyslogPattern);
        gCustomPrefix   = iniGet(kKeyCustomPrefix,   "");
        gCleanupPattern = iniGet(kKeyCleanupPattern, kDefCleanupPattern);
        gThreshold      = iniGet(kKeyThreshold,      kDefThreshold);
        gDebugColor     = iniGet(kKeyDebugColor,     kDefDebugColor);
        gInfoColor      = iniGet(kKeyInfoColor,      kDefInfoColor);
        gWarningColor   = iniGet(kKeyWarningColor,   kDefWarningColor);
        gErrorColor     = iniGet(kKeyErrorColor,     kDefErrorColor);
        gOtherColor     = iniGet(kKeyOtherColor,     kDefOtherColor);

        if (!existed) {
            if (const char *env = getenv("SIEMENS_LOGGING_ROOT")) {
                gRootPath = env;
                std::string guessed = gRootPath +
                    "/Teamcenter/ServerManagers/TcCluster/PoolA/TcServer";
                BOOL isDir = NO;
                if ([[NSFileManager defaultManager] fileExistsAtPath:toNS(guessed)
                                                         isDirectory:&isDir] && isDir)
                    gSyslogPath = guessed;
            }
            iniWriteAll();
        }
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

// ── prefix-by-level highlighting (Windows v1.2.0 parity) ─────────────────────

enum class LogLevel { Debug, Info, Warning, Error, Other };

const int logLevelCount = 5;
int logLevelIndicatorIds[logLevelCount] = { -1, -1, -1, -1, -1 };

// Buffer ids are the host's opaque NPPM_GETCURRENTBUFFERID values. They are
// stored and compared as raw integers ONLY — never bridged back to an object
// (the id may already be dangling after NPPN_FILECLOSED).
std::set<uintptr_t> highlightedBufferIds;

// "#RRGGBB" → Scintilla colour (0xBBGGRR packed little-endian, same layout the
// Windows RGB() macro produces). Returns false for anything malformed.
bool parseRgbColor(const std::string &text, int *color) {
    if (text.size() != 7 || text[0] != '#') return false;
    int digits[6];
    for (int i = 0; i < 6; ++i) {
        char ch = text[i + 1];
        if (ch >= '0' && ch <= '9')      digits[i] = ch - '0';
        else if (ch >= 'A' && ch <= 'F') digits[i] = ch - 'A' + 10;
        else if (ch >= 'a' && ch <= 'f') digits[i] = ch - 'a' + 10;
        else return false;
    }
    int r = digits[0] * 16 + digits[1];
    int g = digits[2] * 16 + digits[3];
    int b = digits[4] * 16 + digits[5];
    *color = r | (g << 8) | (b << 16);
    return true;
}

bool isLevelWordCharacter(char ch) {
    return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
           (ch >= '0' && ch <= '9') || ch == '_';
}

// Whole-word, case-insensitive token scan over the raw line bytes (ASCII
// tokens; multi-byte UTF-8 lead/trail bytes are non-word chars, so boundaries
// behave the same as the Windows byte-wise original).
bool containsLevelToken(const char *line, size_t lineLength, const char *token) {
    size_t tokenLength = strlen(token);
    if (tokenLength > lineLength) return false;

    for (size_t i = 0; i + tokenLength <= lineLength; ++i) {
        if (i > 0 && isLevelWordCharacter(line[i - 1])) continue;
        if (i + tokenLength < lineLength && isLevelWordCharacter(line[i + tokenLength])) continue;

        size_t j = 0;
        while (j < tokenLength) {
            char ch = line[i + j];
            if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 'a' + 'A');
            if (ch != token[j]) break;
            ++j;
        }
        if (j == tokenLength) return true;
    }
    return false;
}

LogLevel classifyLogLevel(const char *line, size_t lineLength) {
    if (containsLevelToken(line, lineLength, "ERROR") ||
        containsLevelToken(line, lineLength, "FATAL") ||
        containsLevelToken(line, lineLength, "CRITICAL"))
        return LogLevel::Error;

    if (containsLevelToken(line, lineLength, "WARNING") ||
        containsLevelToken(line, lineLength, "WARN"))
        return LogLevel::Warning;

    if (containsLevelToken(line, lineLength, "INFO"))
        return LogLevel::Info;

    if (containsLevelToken(line, lineLength, "DEBUG") ||
        containsLevelToken(line, lineLength, "TRACE"))
        return LogLevel::Debug;

    return LogLevel::Other;
}

void clearPrefixLineHighlights(NppHandle curScintilla, intptr_t docLength) {
    for (int i = 0; i < logLevelCount; ++i) {
        if (logLevelIndicatorIds[i] < 0) continue;
        sci(curScintilla, SCI_SETINDICATORCURRENT, logLevelIndicatorIds[i], 0);
        sci(curScintilla, SCI_INDICATORCLEARRANGE, 0, docLength);
    }
}

void markPrefixLinesByLevel(const std::string &customPrefix) {
    NppHandle curScintilla = curSci();
    if (!curScintilla) return;

    uintptr_t bufferId = (uintptr_t)npp(NPPM_GETCURRENTBUFFERID, 0, 0);
    if (bufferId == 0) return;

    // Second invocation on a highlighted buffer clears the highlights.
    std::set<uintptr_t>::iterator highlightedBuffer = highlightedBufferIds.find(bufferId);
    if (highlightedBuffer != highlightedBufferIds.end()) {
        intptr_t docLength = sci(curScintilla, SCI_GETLENGTH, 0, 0);
        clearPrefixLineHighlights(curScintilla, docLength);
        highlightedBufferIds.erase(highlightedBuffer);
        return;
    }

    if (customPrefix.empty()) {
        alert(NSAlertStyleWarning, "TC Syslog Finder",
              "Custom prefix not set. Use 'Edit Settings' to set it.");
        return;
    }

    int colors[logLevelCount];
    const std::string *colorValues[logLevelCount] = {
        &gDebugColor, &gInfoColor, &gWarningColor, &gErrorColor, &gOtherColor
    };
    for (int i = 0; i < logLevelCount; ++i) {
        if (!parseRgbColor(*colorValues[i], &colors[i])) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "A lint color is invalid. Use the #RRGGBB format in the settings.");
            return;
        }
    }

    // Reserve plugin-owned indicators once instead of assuming an ID is free.
    if (logLevelIndicatorIds[0] < 0) {
        int firstIndicatorId = 0;
        if (!npp(NPPM_ALLOCATEINDICATOR, logLevelCount, (intptr_t)&firstIndicatorId)) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "Unable to allocate indicators for log highlighting.");
            return;
        }
        for (int i = 0; i < logLevelCount; ++i)
            logLevelIndicatorIds[i] = firstIndicatorId + i;
    }

    // The INI is UTF-8 and Scintilla searches UTF-8 bytes — no conversion
    // needed (the Windows original converts from TCHAR here).
    const intptr_t prefixByteLength = (intptr_t)customPrefix.size();
    const intptr_t docLength = sci(curScintilla, SCI_GETLENGTH, 0, 0);
    const intptr_t lineCount = sci(curScintilla, SCI_GETLINECOUNT, 0, 0);

    intptr_t previousIndicatorId = sci(curScintilla, SCI_GETINDICATORCURRENT, 0, 0);
    intptr_t previousSearchFlags = sci(curScintilla, SCI_GETSEARCHFLAGS, 0, 0);
    intptr_t previousTargetStart = sci(curScintilla, SCI_GETTARGETSTART, 0, 0);
    intptr_t previousTargetEnd   = sci(curScintilla, SCI_GETTARGETEND, 0, 0);

    // Configure the indicators on the CURRENT view (this host has one
    // Scintilla view per tab, so definitions are per-tab and must be applied
    // at use time — which this does on every run, like the Windows original)
    // and clear any previous highlights from this plugin.
    for (int i = 0; i < logLevelCount; ++i) {
        sci(curScintilla, SCI_INDICSETSTYLE, logLevelIndicatorIds[i], INDIC_FULLBOX);
        sci(curScintilla, SCI_INDICSETFORE,  logLevelIndicatorIds[i], colors[i]);
        sci(curScintilla, SCI_INDICSETALPHA, logLevelIndicatorIds[i], 55);
    }
    clearPrefixLineHighlights(curScintilla, docLength);

    // Without SCFIND_MATCHCASE, the prefix search is case-insensitive.
    sci(curScintilla, SCI_SETSEARCHFLAGS, SCFIND_NONE, 0);

    std::vector<char> lineText;
    for (intptr_t lineNumber = 0; lineNumber < lineCount; ++lineNumber) {
        intptr_t lineStart = sci(curScintilla, SCI_POSITIONFROMLINE, lineNumber, 0);
        intptr_t lineEnd   = sci(curScintilla, SCI_GETLINEENDPOSITION, lineNumber, 0);

        sci(curScintilla, SCI_SETTARGETRANGE, lineStart, lineEnd);
        intptr_t foundPos = sci(curScintilla, SCI_SEARCHINTARGET,
                                (uintptr_t)prefixByteLength, (intptr_t)customPrefix.c_str());
        if (foundPos < 0) continue;

        intptr_t lineBufferLength = sci(curScintilla, SCI_LINELENGTH, lineNumber, 0);
        lineText.assign((size_t)lineBufferLength + 1, '\0');
        intptr_t bytesRead = sci(curScintilla, SCI_GETLINE, lineNumber, (intptr_t)&lineText[0]);

        LogLevel level = classifyLogLevel(&lineText[0], (size_t)bytesRead);
        int indicatorId = logLevelIndicatorIds[(int)level];

        sci(curScintilla, SCI_SETINDICATORCURRENT, indicatorId, 0);
        sci(curScintilla, SCI_INDICATORFILLRANGE, lineStart, lineEnd - lineStart);
    }

    // Leave Scintilla's search settings as they were before highlighting.
    sci(curScintilla, SCI_SETSEARCHFLAGS, previousSearchFlags, 0);
    sci(curScintilla, SCI_SETTARGETRANGE, previousTargetStart, previousTargetEnd);
    sci(curScintilla, SCI_SETINDICATORCURRENT, previousIndicatorId, 0);
    highlightedBufferIds.insert(bufferId);
}

// ── commands ─────────────────────────────────────────────────────────────────

// 0. Open Latest TC Syslog  (⌘⌥⇧L)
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
            // monitoring toggle + scroll-to-end so they run after the file is
            // actually loaded and active — the Windows original uses a 0 ms
            // SetTimer for the same reason.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NppHandle hSci = curSci();
                if (!hSci) return;

                // Track the new content (Monitoring / tail -f), then jump to
                // the end of the file — same order as the Windows plugin.
                npp(NPPM_MENUCOMMAND, 0, kIdmViewMonitoring);

                intptr_t nLines = sci(hSci, SCI_GETLINECOUNT, 0, 0);
                intptr_t nLastLine = nLines - 1;
                if (nLastLine >= 0) {
                    sci(hSci, SCI_ENSUREVISIBLE, (uintptr_t)nLastLine, 0);
                    sci(hSci, SCI_GOTOLINE,      (uintptr_t)nLastLine, 0);
                    sci(hSci, SCI_SCROLLCARET,   0, 0);
                }
            });
        }
    }
}

// 1. Highlight Lines Containing Prefix by Level  (⌘⌥⇧P) — toggle per buffer.
void highlightLinesContainingPrefixByLevel() {
    @autoreleasepool {
        loadConfig();
        markPrefixLinesByLevel(gCustomPrefix);
    }
}

// 3. Open Syslog Folder  (⌘⌥⇧F): Explorer on Windows → Finder here.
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

// 4. Open TC Logs Root Folder  (⌘⌥⇧R)
void openRootFolder() {
    @autoreleasepool {
        loadConfig();
        if (gRootPath.empty()) {
            alert(NSAlertStyleWarning, "TC Syslog Finder",
                  "Path not set. It is usually detected automatically from "
                  "SIEMENS_LOGGING_ROOT or can be set in 'Edit Settings'.");
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:toNS(gRootPath) isDirectory:YES];
        if (![[NSWorkspace sharedWorkspace] openURL:url]) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        }
    }
}

// 5. Clean Old Syslogs  (⌘⌥⇧C): delete files older than N days.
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

// 7. Set TC Syslog Path: COM IFileDialog folder picker → NSOpenPanel(dir).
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

// 8. Edit Settings: open the INI in the editor (verbatim behaviour).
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

// 10. GitHub Repository
void openGitHubRepo() {
    @autoreleasepool {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:toNS(kRepoURL)]];
    }
}

// 11. About TC Syslog Finder
void showAbout() {
    alert(NSAlertStyleInformational, "About TC Syslog Finder",
          "TC Syslog Finder v1.0.0 (macOS port, feature parity with Windows v1.2.0)\n\n"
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

    auto set = [](int i, const char *name, PFUNCPLUGINCMD fn, ShortcutKey *sk) {
        strncpy(funcItem[i]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
        funcItem[i]._pFunc = fn;
        funcItem[i]._pShKey = sk;
        funcItem[i]._init2Check = false;
    };

    // Same items, names and order as the Windows v1.2.0 menu.
    set(0,  "Open Latest TC Syslog",                       openLatestSyslog,  &skSyslog);
    set(1,  "Highlight Lines Containing Prefix by Level",  highlightLinesContainingPrefixByLevel, &skHighlight);
    set(2,  "-",                                           nullptr,           nullptr);
    set(3,  "Open Syslog Folder",                          openSyslogFolder,  &skFolder);
    set(4,  "Open TC Logs Root Folder",                    openRootFolder,    &skRoot);
    set(5,  "Clean Old Syslogs",                           cleanOldSyslogs,   &skClean);
    set(6,  "-",                                           nullptr,           nullptr);
    set(7,  "Set TC Syslog Path",                          setSyslogPath,     nullptr);
    set(8,  "Edit Settings",                               openSettings,      nullptr);
    set(9,  "-",                                           nullptr,           nullptr);
    set(10, "GitHub Repository",                           openGitHubRepo,    nullptr);
    set(11, "About TC Syslog Finder",                      showAbout,         nullptr);
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = nbFunc; return funcItem; }

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    // A closed buffer's highlight bookkeeping must not leak (and its id must
    // never be treated as still-highlighted if the host reuses the value).
    // Same handling as the Windows plugin's NPPN_FILECLOSED case.
    if (n->nmhdr.code == NPPN_FILECLOSED)
        highlightedBufferIds.erase((uintptr_t)n->nmhdr.idFrom);
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
