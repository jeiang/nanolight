// What the app asks of the system, the same for each: mac.m, linux.c and win.c
// implement it, and src/app/native.blood calls it. Where a system has no such
// thing the function does nothing and answers 0.
//
// Text is UTF-8, without a NUL. Everything is called on the main thread but
// `nl_fetch`, `nl_fetched`, `nl_ring` and the `nl_pref_*` calls, which any may make.
#ifndef NL_NATIVE_H
#define NL_NATIVE_H
#include <stddef.h>
#include <stdint.h>

// ----- bytes handed back -----
// 0 for none, else taken once with `nl_blob_take`, which frees it.
uint64_t nl_blob_len(uint64_t blob);
int64_t nl_blob_code(uint64_t blob);
void nl_blob_take(uint64_t blob, uint8_t *into, size_t n);

// The app's own picture, as PNG.
uint64_t nl_icon(void);

// ----- what happens outside the panel -----
enum {
    NL_MENU = 1,     // a menu item was chosen: its name
    NL_ESCAPE = 2,   // Escape while a page has the keys
    NL_OPEN_OUT = 3, // ⌘↩ while a page has the keys: its address
    NL_RECORDED = 4, // a key pressed while recording: "code flags character"
    NL_HOTKEY = 5,   // the key that opens the panel
    NL_TOGGLE = 6,   // a second copy asked to show or hide the panel
    NL_QUIT = 7,     // a newer copy, or the system, asked this one to quit
    NL_COPIED = 8,   // the clipboard changed
    NL_LOST_KEYS = 9, // another window has the keys, where ui may not hear of it
};
// The ui window woken by each event, and by `nl_ring`, from any thread.
void nl_wake(uint64_t host);
void nl_ring(void);
// The oldest event: its kind and text; 0 when there is none.
uint64_t nl_next_event(void);

// ----- values kept -----
uint64_t nl_pref_get(const uint8_t *key, size_t key_len);
uint32_t nl_pref_set(const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len);
void nl_pref_remove(const uint8_t *key, size_t key_len);

// ----- the web -----
// Begins a request; `headers` are "Name: value" lines.
uint64_t nl_fetch(const uint8_t *url, size_t url_len, uint32_t put, const uint8_t *headers, size_t headers_len,
                  const uint8_t *body, size_t body_len, uint64_t timeout_s);
// 0 until its answer is there: its status and body, or 0 and why none came.
// The request is then gone.
uint64_t nl_fetched(uint64_t fetch);

// ----- the panel's window -----
// No Dock icon, and what else the app needs before its window.
void nl_prepare(void);
// The main screen: x, y, width, height in points, y up.
void nl_screen(float *into, size_t n);
uint32_t nl_dark(void);
// Seconds since a key, a click or a move anywhere on this Mac.
uint32_t nl_idle_s(void);
// How large to draw, in thousandths, where ui doesn't know the screen's own
// scale: X11's.
uint32_t nl_scale(void);
// Just before the window is shown, and once it is: a Mac's fades in, and
// Linux's is given the keys.
void nl_showing(void);
void nl_shown(void);
// Just before ui opens the window, with the font family Linux's is to draw
// with, or none.
void nl_opening(const uint8_t *font, size_t font_len);
// The file of a font with Chinese, Japanese and Korean, where ui has none to
// fall back to: Linux's.
uint64_t nl_cjk_font(void);
// A search's page between `top` and `bottom` points from the panel's edges:
// loading, unseen, until it is shown.
void nl_page_load(const uint8_t *url, size_t url_len, float top, float bottom);
void nl_page_show(void);
void nl_page_hide(void);

// ----- its key -----
// Carbon's key code and modifiers on a Mac; on a PC it is Space with these,
// whatever `code` says. 0 when it could not be registered.
enum { NL_SHIFT = 1, NL_CTRL = 2, NL_ALT = 4 };
uint32_t nl_hotkey(uint32_t code, uint32_t mods);
void nl_hotkey_off(void);
// Whether another program holds it already.
uint32_t nl_hotkey_taken(uint32_t code, uint32_t mods);
uint32_t nl_record(uint32_t on);
// "id enabled code modifiers" lines: the system's shortcuts, as it keeps them.
uint64_t nl_system_keys(void);
void nl_system_key_off(uint32_t id);

// ----- the menu bar icon -----
// "name\tflags\tkey\tlabel" lines, a "-" line between groups; flags: c checked,
// d disabled, m a check box.
void nl_tray(uint32_t shown, const uint8_t *symbol, size_t symbol_len, const uint8_t *menu, size_t menu_len);

// ----- this and other programs -----
// Asks an older copy to quit: 0 none ran, 1 it quit, 2 it stayed. From then on
// this one hears of NL_TOGGLE and NL_QUIT.
uint32_t nl_claim(void);
// Sends NL_TOGGLE to the running copy: 0 when none runs.
uint32_t nl_send_toggle(void);
// Whether the app at `path` is this one, any copy of it.
uint32_t nl_is_self(const uint8_t *path, size_t path_len);
// `set`: 1 on, 0 off, 2 only asked.
uint32_t nl_login(uint32_t set);
void nl_open_url(const uint8_t *url, size_t url_len);
void nl_open_path(const uint8_t *path, size_t path_len);
// For each path of the lines, "name\treading": as the Finder shows it, and its
// Mandarin reading in ASCII, or nothing.
uint64_t nl_app_names(const uint8_t *paths, size_t paths_len);
// The icon at `path`, or of the app there, `px` pixels square: its size, and
// RGBA. A Mac's ui draws them itself.
uint64_t nl_picture(const uint8_t *path, size_t path_len, uint32_t px);
// The running apps' bundle ids, one a line.
uint64_t nl_running(void);
void nl_quit_app(const uint8_t *bundle, size_t bundle_len);

// ----- the clipboard -----
enum { NL_NOTHING = 0, NL_TEXT = 1, NL_FILES = 2, NL_IMAGE = 3, NL_TOO_LARGE = 4, NL_DIB = 5 };
// Starts and stops telling of copies (NL_COPIED).
enum { NL_NOT_WATCHING = 0, NL_WATCHING = 1, NL_NO_DATA_CONTROL = 2 };
uint32_t nl_clip_watch(uint32_t on);
// The app the copy came from, and whether it is concealed.
uint64_t nl_clip_source(void);
// Its kind, and the text, the files' paths one a line (on Linux the
// text/uri-list that names them), or the image as PNG (on Windows as a
// device-independent bitmap, written so too). 0 when it is still to
// be read: NL_COPIED then comes again.
uint64_t nl_clip_read(uint64_t max_text, uint64_t max_files, uint64_t max_image);
uint32_t nl_clip_write(uint32_t kind, const uint8_t *bytes, size_t len);
// The app in front, unless it is this one: where a paste goes.
void nl_note_front(void);
// 0 the system does not let this app send keys, 1 it does, 2 it can't be done here.
uint32_t nl_keys_allowed(void);
// Brings back the app noted, and presses paste there a moment later.
void nl_paste(void);
#endif
