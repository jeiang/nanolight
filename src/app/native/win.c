// The Windows side of nl_native.h. Its messages come to a window of its own on
// the main thread, whose queue ui empties.
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <stdbool.h>
#include <stdio.h>
#include <wchar.h>
#include <winhttp.h>
#include "pc.h"

// A program without a console window, which starts at main all the same.
#ifdef _MSC_VER
#pragma comment(linker, "/SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup")
#endif

// ----- text -----

// A NUL-ended copy in UTF-16, to be freed.
static wchar_t *wide(const uint8_t *text, size_t len) {
    int n = len > 0 ? MultiByteToWideChar(CP_UTF8, 0, (const char *)text, (int)len, NULL, 0) : 0;
    wchar_t *w = calloc((size_t)n + 1, sizeof(wchar_t));
    if (w && n > 0) MultiByteToWideChar(CP_UTF8, 0, (const char *)text, (int)len, w, n);
    return w;
}

// `n` units as UTF-8, to be freed; `len` is its length.
static char *utf8(const wchar_t *w, int n, int *len) {
    *len = n > 0 ? WideCharToMultiByte(CP_UTF8, 0, w, n, NULL, 0, NULL, NULL) : 0;
    char *s = calloc((size_t)*len + 1, 1);
    if (s && *len > 0) WideCharToMultiByte(CP_UTF8, 0, w, n, s, *len, NULL, NULL);
    return s;
}

// ----- the web -----

typedef struct {
    Fetch *to;
    wchar_t *url, *headers;
    bool put;
    uint8_t *body;
    size_t body_len;
    int timeout_ms;
} Request;

static uint64_t web_error(void) {
    char why[256];
    DWORD code = GetLastError();
    DWORD n = FormatMessageA(FORMAT_MESSAGE_FROM_HMODULE | FORMAT_MESSAGE_IGNORE_INSERTS, GetModuleHandleW(L"winhttp.dll"),
                             code, 0, why, sizeof why, NULL);
    while (n > 0 && (why[n - 1] == '\n' || why[n - 1] == '\r')) n--;
    if (n == 0) n = (DWORD)snprintf(why, sizeof why, "no answer (error %lu)", code);
    return blob(0, why, n);
}

static uint64_t answer_of(HINTERNET request) {
    DWORD status = 0, size = sizeof status;
    if (!WinHttpReceiveResponse(request, NULL)
        || !WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, NULL, &status, &size, NULL)) {
        return web_error();
    }
    uint8_t *all = NULL;
    size_t len = 0, cap = 0;
    for (DWORD got = 1; got > 0; len += got) {
        if (cap - len < 65536) {
            cap = cap * 2 + 131072;
            uint8_t *grown = cap <= 64u << 20 ? realloc(all, cap) : NULL;
            if (!grown) {
                free(all);
                return blob(0, "the answer is too large", 23);
            }
            all = grown;
        }
        if (!WinHttpReadData(request, all + len, 65536, &got)) {
            free(all);
            return web_error();
        }
    }
    uint64_t b = blob(status, all, len);
    free(all);
    return b;
}

static DWORD WINAPI fetching(void *arg) {
    Request *r = arg;
    wchar_t host[256];
    URL_COMPONENTS u = { .dwStructSize = sizeof u, .lpszHostName = host, .dwHostNameLength = 256, .dwUrlPathLength = 1 };
    uint64_t b = 0;
    HINTERNET session = NULL, connection = NULL, request = NULL;
    if (!WinHttpCrackUrl(r->url, 0, 0, &u)) {
        b = blob(0, "not an address", 14);
    } else {
        // The path runs to the end of the address: its query with it.
        const wchar_t *path = u.dwUrlPathLength > 0 ? u.lpszUrlPath : L"/";
        session = WinHttpOpen(L"Nanolight", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, NULL, NULL, 0);
        if (session) WinHttpSetTimeouts(session, r->timeout_ms, r->timeout_ms, r->timeout_ms, r->timeout_ms);
        connection = session ? WinHttpConnect(session, host, u.nPort, 0) : NULL;
        request = connection ? WinHttpOpenRequest(connection, r->put ? L"PUT" : L"GET", path, NULL, NULL, NULL,
                                                  u.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0) : NULL;
        bool sent = request && WinHttpSendRequest(request, r->headers, (DWORD)-1, r->body, (DWORD)r->body_len, (DWORD)r->body_len, 0);
        b = sent ? answer_of(request) : web_error();
    }
    if (request) WinHttpCloseHandle(request);
    if (connection) WinHttpCloseHandle(connection);
    if (session) WinHttpCloseHandle(session);
    fetch_done(r->to, b);
    free(r->url);
    free(r->headers);
    free(r->body);
    free(r);
    return 0;
}

uint64_t nl_fetch(const uint8_t *url, size_t url_len, uint32_t put, const uint8_t *headers, size_t headers_len,
                  const uint8_t *body, size_t body_len, uint64_t timeout_s) {
    Fetch *f = calloc(1, sizeof(Fetch));
    Request *r = calloc(1, sizeof(Request));
    *r = (Request){ .to = f, .url = wide(url, url_len), .put = put != 0, .body = malloc(body_len + 1), .body_len = body_len,
                    .timeout_ms = (int)timeout_s * 1000 };
    memcpy(r->body, body, body_len);
    // One line after another, as HTTP ends them.
    char *lines = calloc(headers_len * 2 + 1, 1);
    size_t n = 0;
    for (size_t i = 0; i < headers_len; i++) {
        if (headers[i] == '\n') lines[n++] = '\r';
        lines[n++] = (char)headers[i];
    }
    r->headers = wide((const uint8_t *)lines, n);
    free(lines);
    HANDLE t = CreateThread(NULL, 0, fetching, r, 0, NULL);
    if (t) CloseHandle(t); else fetching(r);
    return (uint64_t)(uintptr_t)f;
}

// ----- its messages: the key, other copies, the clipboard -----

enum { ASKED_TO_TOGGLE = WM_APP + 1, ASKED_TO_QUIT = WM_APP + 2, KEY_ID = 1, TRY_ID = 2, PASTE_TIMER = 1, PASTE_DELAY_MS = 150 };
static const wchar_t messages_class[] = L"NanolightMessages";
static HWND messages;
// The clipboard's number as last written here: what Nanolight writes itself is
// not told.
static DWORD clip_written;

static LRESULT CALLBACK message(HWND w, UINT kind, WPARAM a, LPARAM b) {
    switch (kind) {
    case WM_HOTKEY: happened(NL_HOTKEY, NULL, 0); return 0;
    case ASKED_TO_TOGGLE: happened(NL_TOGGLE, NULL, 0); return 0;
    case ASKED_TO_QUIT: happened(NL_QUIT, NULL, 0); return 0;
    case WM_CLIPBOARDUPDATE:
        if (GetClipboardSequenceNumber() != clip_written) happened(NL_COPIED, NULL, 0);
        return 0;
    case WM_TIMER: {
        KillTimer(w, a);
        // A window that runs as administrator passes these over.
        static const WORD keys[4][2] = { { VK_CONTROL, 0 }, { 'V', 0 }, { 'V', KEYEVENTF_KEYUP }, { VK_CONTROL, KEYEVENTF_KEYUP } };
        INPUT in[4] = { 0 };
        for (int i = 0; i < 4; i++) in[i] = (INPUT){ .type = INPUT_KEYBOARD, .ki = { .wVk = keys[i][0], .dwFlags = keys[i][1] } };
        SendInput(4, in, sizeof(INPUT));
        return 0;
    }
    default: return DefWindowProcW(w, kind, a, b);
    }
}

static HWND messages_window(void) {
    if (messages) return messages;
    WNDCLASSEXW c = { .cbSize = sizeof c, .lpfnWndProc = message, .hInstance = GetModuleHandleW(NULL), .lpszClassName = messages_class };
    RegisterClassExW(&c);
    messages = CreateWindowExW(0, messages_class, NULL, 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, c.hInstance, NULL);
    return messages;
}

static HWND other_copy(void) {
    HWND w = FindWindowExW(HWND_MESSAGE, NULL, messages_class, NULL);
    return w && w == messages ? FindWindowExW(HWND_MESSAGE, w, messages_class, NULL) : w;
}

uint32_t nl_send_toggle(void) {
    HWND w = other_copy();
    return w && PostMessageW(w, ASKED_TO_TOGGLE, 0, 0);
}

uint32_t nl_claim(void) {
    uint32_t older = 0;
    HWND w = other_copy();
    if (w && PostMessageW(w, ASKED_TO_QUIT, 0, 0)) {
        older = 2;
        for (int i = 0; older == 2 && i < 40; i++) {
            Sleep(50);
            if (!other_copy()) older = 1;
        }
    }
    messages_window();
    return older;
}

// Opening its own row starts a new copy, which takes over.
uint32_t nl_is_self(const uint8_t *path, size_t path_len) { return 0; }

static UINT held(uint32_t mods) {
    return MOD_NOREPEAT | (mods & NL_SHIFT ? MOD_SHIFT : 0) | (mods & NL_CTRL ? MOD_CONTROL : 0) | (mods & NL_ALT ? MOD_ALT : 0);
}

static UINT registered;

void nl_hotkey_off(void) {
    if (registered) UnregisterHotKey(messages_window(), KEY_ID);
    registered = 0;
}

uint32_t nl_hotkey(uint32_t code, uint32_t mods) {
    nl_hotkey_off();
    if (!RegisterHotKey(messages_window(), KEY_ID, held(mods), VK_SPACE)) return 0;
    registered = held(mods);
    return 1;
}

uint32_t nl_hotkey_taken(uint32_t code, uint32_t mods) {
    if (registered == held(mods)) return 0;
    if (!RegisterHotKey(messages_window(), TRY_ID, held(mods), VK_SPACE)) return 1;
    UnregisterHotKey(messages_window(), TRY_ID);
    return 0;
}

// ----- the panel's window -----

static HWND panel;

static BOOL CALLBACK is_panel(HWND w, LPARAM into) {
    wchar_t title[16] = L"";
    GetWindowTextW(w, title, 16);
    if (wcscmp(title, L"Nanolight")) return TRUE;
    panel = w;
    return FALSE;
}

void nl_opening(const uint8_t *font, size_t font_len) {}
void nl_prepare(void) { EnumThreadWindows(GetCurrentThreadId(), is_panel, 0); }
uint32_t nl_scale(void) { return 1000; }
void nl_showing(void) {}
// Its key lets it to the front.
void nl_shown(void) { if (panel) SetForegroundWindow(panel); }
uint64_t nl_cjk_font(void) { return 0; }

uint32_t nl_dark(void) {
    DWORD light = 1, size = sizeof light;
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", L"AppsUseLightTheme",
                 RRF_RT_REG_DWORD, NULL, &light, &size);
    return light == 0;
}

// ----- this and other programs -----

uint32_t nl_login(uint32_t set) {
    static const wchar_t run[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run", name[] = L"Nanolight";
    if (set == 1) {
        // Quoted, for the spaces in a path.
        wchar_t program[1100] = L"\"";
        DWORD n = GetModuleFileNameW(NULL, program + 1, 1024);
        if (n == 0 || n >= 1024) return 0;
        program[n + 1] = L'"';
        RegSetKeyValueW(HKEY_CURRENT_USER, run, name, REG_SZ, program, (n + 3) * sizeof(wchar_t));
    } else if (set == 0) {
        RegDeleteKeyValueW(HKEY_CURRENT_USER, run, name);
    }
    return RegGetValueW(HKEY_CURRENT_USER, run, name, RRF_RT_REG_SZ, NULL, NULL, NULL) == ERROR_SUCCESS;
}

void nl_open_path(const uint8_t *path, size_t path_len) {
    wchar_t *w = wide(path, path_len);
    if (w) ShellExecuteW(NULL, L"open", w, NULL, NULL, SW_SHOWNORMAL);
    free(w);
}

void nl_open_url(const uint8_t *url, size_t url_len) { nl_open_path(url, url_len); }

// The shell's own icon, never a thumbnail. Not on the main thread.
uint64_t nl_picture(const uint8_t *path, size_t path_len, uint32_t px) {
    static const GUID factory_id = { 0xbcc18b79, 0xba16, 0x442f, { 0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b } };
    // "ms-settings:" and the like are no file's.
    if (!memchr(path, '\\', path_len)) return 0;
    bool com = SUCCEEDED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED));
    wchar_t *w = wide(path, path_len);
    IShellItemImageFactory *f = NULL;
    HBITMAP bitmap = NULL;
    uint64_t b = 0;
    if (w && SUCCEEDED(SHCreateItemFromParsingName(w, NULL, &factory_id, (void **)&f))) {
        f->lpVtbl->GetImage(f, (SIZE){ (LONG)px, (LONG)px }, SIIGBF_ICONONLY, &bitmap);
        f->lpVtbl->Release(f);
    }
    uint8_t *rgba = bitmap ? malloc((size_t)px * px * 4) : NULL;
    if (rgba) {
        // Rows from the top, premultiplied BGRA.
        BITMAPINFO info = { .bmiHeader = { .biSize = sizeof(BITMAPINFOHEADER), .biWidth = (LONG)px, .biHeight = -(LONG)px, .biPlanes = 1, .biBitCount = 32 } };
        HDC dc = GetDC(NULL);
        if (GetDIBits(dc, bitmap, 0, px, rgba, &info, DIB_RGB_COLORS) == (int)px) {
            for (uint8_t *p = rgba; p < rgba + (size_t)px * px * 4; p += 4) {
                uint8_t blue = p[0], a = p[3];
                p[0] = p[2];
                p[2] = blue;
                for (int i = 0; a > 0 && a < 255 && i < 3; i++) p[i] = (uint8_t)(p[i] >= a ? 255 : p[i] * 255 / a);
            }
            b = blob(px, rgba, (size_t)px * px * 4);
        }
        ReleaseDC(NULL, dc);
    }
    free(rgba);
    if (bitmap) DeleteObject(bitmap);
    free(w);
    if (com) CoUninitialize();
    return b;
}

// ----- the clipboard -----

uint32_t nl_clip_watch(uint32_t on) {
    static bool watching;
    if (watching) RemoveClipboardFormatListener(messages_window());
    watching = on && AddClipboardFormatListener(messages_window());
    return watching ? NL_WATCHING : NL_NOT_WATCHING;
}

// Another program holds it open for a moment after it copies. One who writes
// gives a window, which becomes its owner.
static bool clip_open(HWND owner) {
    for (int i = 0; i < 8; i++) {
        if (OpenClipboard(owner)) return true;
        Sleep(10);
    }
    return false;
}

// Whether it asks not to be kept: by a format that says so, or by one that
// holds a 0.
static bool clip_private(void) {
    if (IsClipboardFormatAvailable(RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing"))) return true;
    UINT history = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory");
    if (!IsClipboardFormatAvailable(history) || !clip_open(NULL)) return false;
    HANDLE h = GetClipboardData(history);
    const DWORD *may = h && GlobalSize(h) >= sizeof(DWORD) ? GlobalLock(h) : NULL;
    bool no = may && *may == 0;
    if (may) GlobalUnlock(h);
    CloseClipboard();
    return no;
}

// The name of the window's program: "chrome.exe".
static bool program_of(HWND w, char *into, int size) {
    DWORD pid = 0;
    into[0] = 0;
    if (!w || !GetWindowThreadProcessId(w, &pid)) return false;
    HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    wchar_t path[1024];
    DWORD n = 1024;
    if (p && QueryFullProcessImageNameW(p, 0, path, &n)) {
        const wchar_t *name = wcsrchr(path, L'\\');
        WideCharToMultiByte(CP_UTF8, 0, name ? name + 1 : path, -1, into, size, NULL, NULL);
    }
    if (p) CloseHandle(p);
    return into[0] != 0;
}

uint64_t nl_clip_source(void) {
    char name[256];
    if (!program_of(GetClipboardOwner(), name, sizeof name)) program_of(GetForegroundWindow(), name, sizeof name);
    return blob(clip_private(), name, strlen(name));
}

static uint64_t copied_files(HDROP drop, size_t max) {
    UINT n = DragQueryFileW(drop, 0xFFFFFFFF, NULL, 0);
    size_t units = 0, at = 0;
    for (UINT i = 0; i < n; i++) units += DragQueryFileW(drop, i, NULL, 0) + 1;
    wchar_t *all = calloc(units + 1, sizeof(wchar_t));
    for (UINT i = 0; all && i < n; i++) {
        if (at > 0) all[at++] = L'\n';
        at += DragQueryFileW(drop, i, all + at, (UINT)(units + 1 - at));
    }
    int len = 0;
    char *s = all ? utf8(all, (int)at, &len) : NULL;
    uint64_t b = !s ? 0 : (size_t)len > max ? blob(NL_TOO_LARGE, NULL, 0) : blob(NL_FILES, s, (size_t)len);
    free(s);
    free(all);
    return b;
}

uint64_t nl_clip_read(uint64_t max_text, uint64_t max_files, uint64_t max_image) {
    if (!clip_open(NULL)) return blob(NL_NOTHING, NULL, 0);
    uint64_t b = 0;
    HANDLE h = GetClipboardData(CF_HDROP);
    if (h) b = copied_files(h, max_files);
    if (!b && (h = GetClipboardData(CF_UNICODETEXT))) {
        const wchar_t *text = GlobalLock(h);
        size_t n = text ? wcsnlen(text, GlobalSize(h) / sizeof(wchar_t)) : 0;
        int len = 0;
        // A unit is a byte of UTF-8 at least.
        char *s = text && n <= max_text ? utf8(text, (int)n, &len) : NULL;
        b = s && (size_t)len <= max_text ? blob(NL_TEXT, s, (size_t)len) : blob(NL_TOO_LARGE, NULL, 0);
        free(s);
        if (text) GlobalUnlock(h);
    }
    if (!b && ((h = GetClipboardData(CF_DIBV5)) || (h = GetClipboardData(CF_DIB)))) {
        // Its pixels as they are: a PNG of them is a fraction as large.
        const void *pixels = GlobalLock(h);
        size_t n = GlobalSize(h);
        b = pixels && n <= max_image * 8 ? blob(NL_DIB, pixels, n) : blob(NL_TOO_LARGE, NULL, 0);
        if (pixels) GlobalUnlock(h);
    }
    CloseClipboard();
    return b ? b : blob(NL_NOTHING, NULL, 0);
}

// The paths, one a line, as the shell takes files: a header, then each path and
// a NUL, and one more.
static HGLOBAL dropped(const uint8_t *paths, size_t len) {
    wchar_t *w = wide(paths, len);
    size_t n = w ? wcslen(w) : 0;
    HGLOBAL h = GlobalAlloc(GHND, sizeof(DROPFILES) + (n + 2) * sizeof(wchar_t));
    DROPFILES *d = h ? GlobalLock(h) : NULL;
    if (d) {
        d->pFiles = sizeof(DROPFILES);
        d->fWide = TRUE;
        wchar_t *to = (wchar_t *)(d + 1);
        for (size_t i = 0; i < n; i++) {
            if (w[i] != L'\n') *to++ = w[i];
            else if (i > 0 && w[i - 1] != L'\n') *to++ = 0;
        }
        GlobalUnlock(h);
    }
    free(w);
    return h;
}

uint32_t nl_clip_write(uint32_t kind, const uint8_t *bytes, size_t len) {
    HGLOBAL h = NULL;
    UINT format = kind == NL_TEXT ? CF_UNICODETEXT : kind == NL_FILES ? CF_HDROP : CF_DIB;
    if (kind == NL_FILES) {
        h = dropped(bytes, len);
    } else {
        wchar_t *w = kind == NL_TEXT ? wide(bytes, len) : NULL;
        size_t size = w ? (wcslen(w) + 1) * sizeof(wchar_t) : len;
        h = kind == NL_TEXT && !w ? NULL : GlobalAlloc(GMEM_MOVEABLE, size);
        void *to = h ? GlobalLock(h) : NULL;
        if (to) {
            memcpy(to, w ? (const void *)w : bytes, size);
            GlobalUnlock(h);
        }
        free(w);
    }
    if (!h) return 0;
    bool ok = clip_open(messages_window());
    if (ok) {
        // The block is the clipboard's once it took it.
        ok = EmptyClipboard() && SetClipboardData(format, h);
        CloseClipboard();
        clip_written = GetClipboardSequenceNumber();
    }
    if (!ok) GlobalFree(h);
    return ok;
}

static HWND front;

void nl_note_front(void) {
    HWND w = GetForegroundWindow();
    DWORD pid = 0;
    if (w && GetWindowThreadProcessId(w, &pid) && pid != GetCurrentProcessId()) front = w;
}

// A window that runs as administrator passes the keys over; nothing says so.
uint32_t nl_keys_allowed(void) { return 1; }

void nl_paste(void) {
    if (front) SetForegroundWindow(front);
    SetTimer(messages_window(), PASTE_TIMER, PASTE_DELAY_MS, NULL);
}
