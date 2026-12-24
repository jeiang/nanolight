// The Linux side of nl_native.h. X11 is asked over a connection of this file's
// own, and Wayland's clipboard over another: ui keeps its connections to
// itself. What waits for an answer waits on a thread of its own.
#define _GNU_SOURCE
#include "pc.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <fontconfig/fontconfig.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xcb/xcb.h>
#include <xcb/xcbext.h>

static int64_t now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static const char *env(const char *name) {
    const char *v = getenv(name);
    return v && *v ? v : NULL;
}

// XDG_SESSION_TYPE's word, else whichever display is there.
static bool wayland(void) {
    const char *kind = env("XDG_SESSION_TYPE");
    if (kind && !strcmp(kind, "wayland")) return true;
    if (kind && !strcmp(kind, "x11")) return false;
    return env("WAYLAND_DISPLAY") != NULL;
}

static bool on_thread(void *(*run)(void *), void *arg) {
    pthread_t t;
    if (pthread_create(&t, NULL, run, arg) != 0) return false;
    pthread_detach(t);
    return true;
}

typedef struct {
    uint8_t *bytes;
    size_t len, cap;
} Buf;

static bool buf_add(Buf *b, const void *bytes, size_t n) {
    if (b->len + n > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < b->len + n) cap *= 2;
        uint8_t *grown = realloc(b->bytes, cap);
        if (!grown) return false;
        b->bytes = grown;
        b->cap = cap;
    }
    if (n > 0) memcpy(b->bytes + b->len, bytes, n);
    b->len += n;
    return true;
}

static void buf_free(Buf *b) {
    free(b->bytes);
    *b = (Buf){ 0 };
}

// ----- the web -----

// libcurl as it is on this computer: its numbers are its public ABI.
typedef struct {
    int (*curl_global_init)(long);
    void *(*curl_easy_init)(void);
    int (*curl_easy_setopt)(void *, int, ...);
    int (*curl_easy_perform)(void *);
    int (*curl_easy_getinfo)(void *, int, ...);
    void (*curl_easy_cleanup)(void *);
    void *(*curl_slist_append)(void *, const char *);
    void (*curl_slist_free_all)(void *);
    const char *(*curl_easy_strerror)(int);
} Curl;

enum {
    CURL_WRITEDATA = 10001, CURL_URL = 10002, CURL_POSTFIELDS = 10015, CURL_HTTPHEADER = 10023,
    CURL_CUSTOMREQUEST = 10036, CURL_WRITEFUNCTION = 20011, CURL_TIMEOUT = 13, CURL_FOLLOWLOCATION = 52,
    CURL_POSTFIELDSIZE = 60, CURL_NOSIGNAL = 99, CURL_STATUS = 0x200002, CURL_INIT_ALL = 3,
};
static const size_t answer_max = 64 << 20;

static const Curl *curl(void) {
    static Curl c;
    static bool tried, ok;
    if (tried) return ok ? &c : NULL;
    tried = true;
    void *lib = dlopen("libcurl.so.4", RTLD_NOW);
    if (!lib) lib = dlopen("libcurl-gnutls.so.4", RTLD_NOW);
    if (!lib) return NULL;
#define FIND(f) if (!(c.f = (__typeof__(c.f))dlsym(lib, #f))) return NULL;
    FIND(curl_global_init) FIND(curl_easy_init) FIND(curl_easy_setopt) FIND(curl_easy_perform)
    FIND(curl_easy_getinfo) FIND(curl_easy_cleanup) FIND(curl_slist_append) FIND(curl_slist_free_all)
    FIND(curl_easy_strerror)
#undef FIND
    return (ok = c.curl_global_init(CURL_INIT_ALL) == 0) ? &c : NULL;
}

typedef struct {
    Fetch *to;
    const Curl *c;
    char *url;
    void *headers;
    Buf body, answer;
    bool put;
    uint64_t timeout_s;
} Request;

static size_t answer_came(const char *bytes, size_t one, size_t n, void *into) {
    Buf *b = into;
    return b->len + n <= answer_max && buf_add(b, bytes, n) ? n : 0;
}

static void *fetching(void *arg) {
    Request *r = arg;
    const Curl *c = r->c;
    void *h = c->curl_easy_init();
    long status = 0;
    const char *why = "no memory";
    if (h) {
        c->curl_easy_setopt(h, CURL_URL, r->url);
        c->curl_easy_setopt(h, CURL_NOSIGNAL, 1L);
        c->curl_easy_setopt(h, CURL_FOLLOWLOCATION, 1L);
        c->curl_easy_setopt(h, CURL_TIMEOUT, (long)r->timeout_s);
        c->curl_easy_setopt(h, CURL_HTTPHEADER, r->headers);
        c->curl_easy_setopt(h, CURL_WRITEFUNCTION, answer_came);
        c->curl_easy_setopt(h, CURL_WRITEDATA, &r->answer);
        if (r->put) {
            c->curl_easy_setopt(h, CURL_CUSTOMREQUEST, "PUT");
            c->curl_easy_setopt(h, CURL_POSTFIELDSIZE, (long)r->body.len);
            c->curl_easy_setopt(h, CURL_POSTFIELDS, r->body.bytes);
        }
        int failed = c->curl_easy_perform(h);
        if (failed) why = c->curl_easy_strerror(failed);
        else c->curl_easy_getinfo(h, CURL_STATUS, &status);
        c->curl_easy_cleanup(h);
    }
    fetch_done(r->to, status ? blob(status, r->answer.bytes, r->answer.len) : blob(0, why, strlen(why)));
    c->curl_slist_free_all(r->headers);
    buf_free(&r->body);
    buf_free(&r->answer);
    free(r->url);
    free(r);
    return NULL;
}

uint64_t nl_fetch(const uint8_t *url, size_t url_len, uint32_t put, const uint8_t *headers, size_t headers_len,
                  const uint8_t *body, size_t body_len, uint64_t timeout_s) {
    // Any thread may ask first.
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    const Curl *c = curl();
    pthread_mutex_unlock(&lock);
    Fetch *f = calloc(1, sizeof(Fetch));
    Request *r = calloc(1, sizeof(Request));
    static const char none[] = "libcurl is not installed";
    if (!c) {
        free(r);
        fetch_done(f, blob(0, none, sizeof none - 1));
        return (uint64_t)(uintptr_t)f;
    }
    *r = (Request){ .to = f, .c = c, .url = strndup((const char *)url, url_len), .put = put != 0, .timeout_s = timeout_s };
    buf_add(&r->body, body, body_len);
    char *lines = strndup((const char *)headers, headers_len), *rest = NULL;
    for (char *l = strtok_r(lines, "\n", &rest); l; l = strtok_r(NULL, "\n", &rest)) {
        r->headers = c->curl_slist_append(r->headers, l);
    }
    free(lines);
    if (!on_thread(fetching, r)) fetching(r);
    return (uint64_t)(uintptr_t)f;
}

// ----- one copy at a time -----

// $XDG_RUNTIME_DIR/nanolight.sock, else /tmp/nanolight-<uid>.sock: the copy
// that runs listens there, and another one writes it a line.
static bool socket_address(struct sockaddr_un *a) {
    *a = (struct sockaddr_un){ .sun_family = AF_UNIX };
    const char *dir = getenv("XDG_RUNTIME_DIR");
    int n = dir ? snprintf(a->sun_path, sizeof a->sun_path, "%s/nanolight.sock", dir)
                : snprintf(a->sun_path, sizeof a->sun_path, "/tmp/nanolight-%u.sock", (unsigned)getuid());
    return n > 0 && (size_t)n < sizeof a->sun_path;
}

// A connection to the copy that runs, -1 when none answers.
static int running_copy(void) {
    struct sockaddr_un a;
    if (!socket_address(&a)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd >= 0 && connect(fd, (struct sockaddr *)&a, sizeof a) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool say(const char *line) {
    int fd = running_copy();
    if (fd < 0) return false;
    bool said = send(fd, line, strlen(line), MSG_NOSIGNAL) == (ssize_t)strlen(line);
    close(fd);
    return said;
}

static void *listening(void *arg) {
    int server = (int)(intptr_t)arg;
    for (;;) {
        int fd = accept4(server, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0 && errno != EINTR && errno != ECONNABORTED) return NULL;
        if (fd < 0) continue;
        // One that connects and says nothing holds up the next no longer.
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &(struct timeval){ .tv_sec = 1 }, sizeof(struct timeval));
        char line[17] = "";
        ssize_t n = read(fd, line, sizeof line - 1);
        close(fd);
        if (n > 0 && !strncmp(line, "toggle", 6)) happened(NL_TOGGLE, NULL, 0);
        if (n > 0 && !strncmp(line, "quit", 4)) happened(NL_QUIT, NULL, 0);
    }
}

uint32_t nl_send_toggle(void) { return say("toggle\n"); }

uint32_t nl_claim(void) {
    uint32_t older = 0;
    if (say("quit\n")) {
        older = 2;
        for (int64_t until = now_ms() + 2000; older == 2 && now_ms() < until;) {
            usleep(50000);
            int fd = running_copy();
            if (fd < 0) older = 1; else close(fd);
        }
    }
    // One that stays keeps the socket: unlinked, neither `--toggle` nor the
    // next copy would reach it.
    struct sockaddr_un a;
    if (older == 2 || !socket_address(&a)) return older;
    unlink(a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return older;
    if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 || listen(fd, 4) != 0
        || !on_thread(listening, (void *)(intptr_t)fd)) close(fd);
    return older;
}

// Opening its own row starts a new copy, which takes over.
uint32_t nl_is_self(const uint8_t *path, size_t path_len) { return 0; }

// ----- the clipboard, whichever way it is watched -----

// How long the app that has the clipboard may take over one answer.
enum { STEP_MS = 2000, PASTE_DELAY_MS = 150 };

// What the main thread and the watcher's share.
static struct {
    pthread_mutex_t lock;
    char source[128];  // the app a copy came from; Wayland doesn't say
    bool concealed;
    bool wanted;       // the main thread asked for the copy: at most `max` of a kind
    size_t max[4];
    uint64_t ready;    // the copy read for it, a blob
    uint32_t kind;     // an entry to put on the clipboard, 0 for none
    Buf entry;
    bool press;        // then Ctrl+V
} clip = { .lock = PTHREAD_MUTEX_INITIALIZER };

// Wakes the watcher's thread; NULL while there is none.
static void (*clip_wake)(void);
static bool clip_can_press;
static atomic_bool clip_on;

// A copy by another app: nothing of it is read before it is asked for.
static void clip_changed(const char *source) {
    pthread_mutex_lock(&clip.lock);
    snprintf(clip.source, sizeof clip.source, "%s", source);
    clip.concealed = clip.wanted = false;
    if (clip.ready) nl_blob_take(clip.ready, NULL, 0);
    clip.ready = 0;
    pthread_mutex_unlock(&clip.lock);
    if (atomic_load(&clip_on)) happened(NL_COPIED, NULL, 0);
}

uint64_t nl_clip_source(void) {
    pthread_mutex_lock(&clip.lock);
    uint64_t b = blob(clip.concealed, clip.source, strlen(clip.source));
    pthread_mutex_unlock(&clip.lock);
    return b;
}

// 0 the first time: NL_COPIED comes again once it is read.
uint64_t nl_clip_read(uint64_t max_text, uint64_t max_files, uint64_t max_image) {
    pthread_mutex_lock(&clip.lock);
    uint64_t b = clip.ready;
    clip.ready = 0;
    if (!b) {
        clip.wanted = true;
        clip.max[NL_TEXT] = max_text;
        clip.max[NL_FILES] = max_files;
        clip.max[NL_IMAGE] = max_image;
    }
    pthread_mutex_unlock(&clip.lock);
    if (!b && clip_wake) clip_wake();
    return b;
}

extern uint64_t blood_ui_clipboard_write(uint64_t host, const uint8_t *text, uint64_t len);

uint32_t nl_clip_write(uint32_t kind, const uint8_t *bytes, size_t len) {
    // Without a watcher, ui's window has it, for text.
    if (!clip_wake) return kind == NL_TEXT && blood_ui_clipboard_write(wake_host, bytes, len) == 1;
    pthread_mutex_lock(&clip.lock);
    clip.entry.len = 0;
    bool ok = buf_add(&clip.entry, bytes, len);
    clip.kind = ok ? kind : 0;
    pthread_mutex_unlock(&clip.lock);
    if (ok) clip_wake();
    return ok;
}

// The window manager, or the compositor, gives the keys back to the window
// that had them.
void nl_note_front(void) {}

uint32_t nl_keys_allowed(void) { return clip_wake && clip_can_press ? 1 : 2; }

void nl_paste(void) {
    if (!clip_wake) return;
    pthread_mutex_lock(&clip.lock);
    clip.press = true;
    pthread_mutex_unlock(&clip.lock);
    clip_wake();
}

// Offered by password managers with what must not be kept, and by this app
// with what it puts there itself.
static const char hint_type[] = "x-kde-passwordManagerHint", own_type[] = "application/x-nanolight-own";
static const char uris_type[] = "text/uri-list", png_type[] = "image/png";

// How a watcher reads the copy that is there. `read`: 1 read, 0 not, -1 more
// than `max`.
typedef struct {
    bool (*has)(const char *type);
    int (*read)(const char *type, size_t max, Buf *into);
} Offer;

static bool is_utf8(const uint8_t *s, size_t n) {
    for (size_t i = 0; i < n;) {
        uint8_t c = s[i++];
        int more = c < 0x80 ? 0 : c >= 0xC2 && c < 0xE0 ? 1 : (c & 0xF0) == 0xE0 ? 2 : c >= 0xF0 && c < 0xF5 ? 3 : -1;
        if (more < 0 || (size_t)more > n - i) return false;
        if ((c == 0xE0 && s[i] < 0xA0) || (c == 0xED && s[i] > 0x9F) || (c == 0xF0 && s[i] < 0x90) || (c == 0xF4 && s[i] > 0x8F)) return false;
        while (more-- > 0) if ((s[i++] & 0xC0) != 0x80) return false;
    }
    return true;
}

// Whether a text/uri-list names a file here.
static bool names_file(const Buf *list) {
    for (size_t at = 0; at + 8 <= list->len; at++) {
        if (at > 0 && list->bytes[at - 1] != '\n') continue;
        const char *line = (const char *)list->bytes + at;
        size_t left = list->len - at;
        if (!strncasecmp(line, "file:///", 8) || (left >= 17 && !strncasecmp(line, "file://localhost/", 17))) return true;
    }
    return false;
}

// The copy as the first of these it is offered as: files, text, an image.
// The code of the blob is its kind; 0 for none.
static uint64_t clip_gather(const Offer *o, const size_t *max, bool *concealed) {
    Buf b = { 0 };
    uint64_t got = 0;
    bool large = false;
    if (o->has(hint_type)) {
        // One that can't be read is taken for a secret.
        *concealed = o->read(hint_type, 64, &b) != 1 || (b.len >= 6 && !memcmp(b.bytes, "secret", 6));
    }
    if (!*concealed && o->has(uris_type)) {
        int r = o->read(uris_type, max[NL_FILES], &b);
        large |= r < 0;
        if (r > 0 && names_file(&b)) got = blob(NL_FILES, b.bytes, b.len);
    }
    // STRING is Latin-1: taken when it is UTF-8 too.
    static const char *const texts[] = { "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING" };
    for (size_t i = 0; !*concealed && !got && i < 4; i++) {
        if (!o->has(texts[i])) continue;
        int r = o->read(texts[i], max[NL_TEXT], &b);
        large |= r < 0;
        while (r > 0 && b.len > 0 && !b.bytes[b.len - 1]) b.len--;
        if (r > 0 && b.len > 0 && is_utf8(b.bytes, b.len)) got = blob(NL_TEXT, b.bytes, b.len);
        break;
    }
    if (!*concealed && !got && o->has(png_type)) {
        int r = o->read(png_type, max[NL_IMAGE], &b);
        large |= r < 0;
        if (r > 0 && b.len > 24 && !memcmp(b.bytes, "\x89PNG\r\n\x1a\n", 8)) got = blob(NL_IMAGE, b.bytes, b.len);
    }
    buf_free(&b);
    return got || !large ? got : blob(NL_TOO_LARGE, NULL, 0);
}

// An entry this app put on the clipboard, in the forms it is offered in; the
// watcher's thread alone has it.
enum { AS_IS, AS_URIS, AS_GNOME, FORMS };
typedef struct { const char *type; int form; } Format;
static const Format formats[4][4] = {
    [NL_TEXT] = { { "text/plain;charset=utf-8", AS_IS }, { "UTF8_STRING", AS_IS }, { "text/plain", AS_IS } },
    [NL_IMAGE] = { { png_type, AS_IS } },
    [NL_FILES] = { { uris_type, AS_URIS }, { "x-special/gnome-copied-files", AS_GNOME }, { "text/plain", AS_IS } },
};
static uint32_t owned_kind;
static Buf owned[FORMS];

static const Buf *owned_as(const char *type) {
    for (const Format *f = formats[owned_kind]; owned_kind && f->type; f++) {
        if (!strcmp(f->type, type)) return &owned[f->form];
    }
    return NULL;
}

// The paths, one a line, as file:// addresses, each after `before`.
static void add_uris(Buf *out, const Buf *paths, const char *before, const char *after) {
    for (size_t i = 0; i < paths->len; i++) {
        uint8_t c = paths->bytes[i];
        if (i == 0 || paths->bytes[i - 1] == '\n') {
            buf_add(out, before, strlen(before));
            buf_add(out, "file://", 7);
        }
        char hex[4];
        bool plain = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || strchr("/-._~", c);
        if (c == '\n') buf_add(out, after, strlen(after));
        else if (plain && c) buf_add(out, &c, 1);
        else buf_add(out, hex, (size_t)snprintf(hex, sizeof hex, "%%%02X", c));
    }
    if (paths->len > 0 && paths->bytes[paths->len - 1] != '\n') buf_add(out, after, strlen(after));
}

// The work the main thread left: what to own (true: `owned` is new), whether
// to press Ctrl+V, and whether the copy is wanted.
static bool clip_work(bool *press, bool *wanted, size_t *max) {
    pthread_mutex_lock(&clip.lock);
    bool own = clip.kind != 0;
    if (own) {
        for (int i = 0; i < FORMS; i++) buf_free(&owned[i]);
        owned_kind = clip.kind;
        owned[AS_IS] = clip.entry;
        clip.entry = (Buf){ 0 };
        clip.kind = 0;
    }
    *press = clip.press;
    *wanted = clip.wanted;
    clip.press = clip.wanted = false;
    memcpy(max, clip.max, sizeof clip.max);
    pthread_mutex_unlock(&clip.lock);
    if (own && owned_kind == NL_FILES) {
        add_uris(&owned[AS_URIS], &owned[AS_IS], "", "\r\n");
        buf_add(&owned[AS_GNOME], "copy", 4);
        add_uris(&owned[AS_GNOME], &owned[AS_IS], "\n", "");
    }
    return own;
}

static void clip_was_read(uint64_t copy, bool concealed) {
    if (!copy && !concealed) return;
    pthread_mutex_lock(&clip.lock);
    if (clip.ready) nl_blob_take(clip.ready, NULL, 0);
    clip.ready = copy;
    clip.concealed = concealed;
    pthread_mutex_unlock(&clip.lock);
    if (atomic_load(&clip_on)) happened(NL_COPIED, NULL, 0);
}

static void drain(int fd) {
    char some[64];
    while (read(fd, some, sizeof some) > 0) {}
}

// ----- X11 -----

static xcb_connection_t *x;
static xcb_window_t x_root, x_own;
static _Atomic xcb_window_t x_panel;
static xcb_atom_t active_window;
static int x_kick[2] = { -1, -1 };
static xcb_extension_t fixes = { "XFIXES", 0 }, xtest = { "XTEST", 0 };
static _Atomic uint8_t x_fixes_event;
static xcb_atom_t clipboard, targets_atom, incr, property, own_atom;
// The server's time of the last press of the panel's key: a window manager
// that keeps windows from taking the focus lets one that has it.
static _Atomic uint32_t x_pressed_at;
static xcb_timestamp_t x_copied_at;

static xcb_atom_t atom(const char *name) {
    xcb_intern_atom_reply_t *r = xcb_intern_atom_reply(x, xcb_intern_atom(x, 0, (uint16_t)strlen(name), name), NULL);
    xcb_atom_t a = r ? r->atom : XCB_ATOM_NONE;
    free(r);
    return a;
}

// A request of an extension, whose first four bytes xcb fills in.
static unsigned x_ask(xcb_extension_t *ext, uint8_t op, void *body, size_t len, bool answers) {
    struct iovec parts[3] = { { 0 }, { 0 }, { body, len } };
    return xcb_send_request(x, 0, parts + 2, &(xcb_protocol_request_t){ .count = 1, .ext = ext, .opcode = op, .isvoid = !answers });
}

// Another thread's calls may have read events off the socket: looked at now.
static void x_wake(void) { (void)!write(x_kick[1], "", 1); }

static void x_event(const xcb_generic_event_t *e);
static bool x_work(void);

static void x_poll(int ms) {
    xcb_flush(x);
    struct pollfd p[2] = { { xcb_get_file_descriptor(x), POLLIN, 0 }, { x_kick[0], POLLIN, 0 } };
    poll(p, 2, ms);
    drain(x_kick[0]);
}

static void *x_loop(void *arg) {
    while (!xcb_connection_has_error(x)) {
        for (xcb_generic_event_t *e; (e = xcb_poll_for_event(x));) {
            x_event(e);
            free(e);
        }
        if (!x_work()) x_poll(-1);
    }
    return NULL;
}

// Events the thread waits for: the others are handled meanwhile. NULL after `ms`.
static struct { xcb_window_t window; xcb_atom_t target; uint8_t state; } x_want;

static xcb_generic_event_t *x_wait(bool (*wanted)(const xcb_generic_event_t *), int ms) {
    for (int64_t until = now_ms() + ms; !xcb_connection_has_error(x);) {
        xcb_generic_event_t *e = xcb_poll_for_event(x);
        if (e && wanted(e)) return e;
        if (e) x_event(e);
        free(e);
        int64_t left = until - now_ms();
        if (left <= 0) return NULL;
        if (!e) x_poll((int)left);
    }
    return NULL;
}

static bool x_open(void) {
    static bool tried;
    if (tried) return x != NULL;
    tried = true;
    int screen = 0;
    xcb_connection_t *c = xcb_connect(NULL, &screen);
    if (xcb_connection_has_error(c) || pipe2(x_kick, O_CLOEXEC | O_NONBLOCK) != 0) {
        xcb_disconnect(c);
        return false;
    }
    x = c;
    xcb_screen_iterator_t it = xcb_setup_roots_iterator(xcb_get_setup(x));
    while (screen-- > 0) xcb_screen_next(&it);
    x_root = it.data->root;
    // Asks for the clipboard, and has it: never shown.
    x_own = xcb_generate_id(x);
    uint32_t events = XCB_EVENT_MASK_PROPERTY_CHANGE;
    xcb_create_window(x, 0, x_own, x_root, 0, 0, 1, 1, 0, XCB_WINDOW_CLASS_INPUT_ONLY, XCB_COPY_FROM_PARENT,
                      XCB_CW_EVENT_MASK, &events);
    if (!on_thread(x_loop, NULL)) {
        xcb_disconnect(x);
        x = NULL;
    }
    return x != NULL;
}

// ----- its key, on X11 -----

static xcb_keycode_t keycode(xcb_keysym_t key) {
    const xcb_setup_t *s = xcb_get_setup(x);
    uint8_t n = (uint8_t)(s->max_keycode - s->min_keycode + 1);
    xcb_get_keyboard_mapping_reply_t *r = xcb_get_keyboard_mapping_reply(x, xcb_get_keyboard_mapping(x, s->min_keycode, n), NULL);
    if (!r) return 0;
    const xcb_keysym_t *types = xcb_get_keyboard_mapping_keysyms(r);
    xcb_keycode_t code = 0;
    for (int level = 0; !code && level < r->keysyms_per_keycode; level++) {
        for (int i = 0; !code && i < n; i++) {
            if (types[i * r->keysyms_per_keycode + level] == key) code = (xcb_keycode_t)(s->min_keycode + i);
        }
    }
    free(r);
    return code;
}

// Caps Lock and Num Lock are modifiers too: the key is grabbed with each.
static const uint16_t locks[] = { 0, XCB_MOD_MASK_LOCK, XCB_MOD_MASK_2, XCB_MOD_MASK_LOCK | XCB_MOD_MASK_2 };
static int grabbed = -1;

static uint16_t x_mods(uint32_t mods) {
    return (uint16_t)((mods & NL_SHIFT ? XCB_MOD_MASK_SHIFT : 0) | (mods & NL_CTRL ? XCB_MOD_MASK_CONTROL : 0)
                      | (mods & NL_ALT ? XCB_MOD_MASK_1 : 0));
}

static void ungrab(uint16_t mods, xcb_keycode_t space) {
    for (size_t i = 0; i < 4; i++) xcb_ungrab_key(x, space, x_root, mods | locks[i]);
    xcb_flush(x);
}

// Every lock's or none: another program may hold one of them.
static bool grab(uint16_t mods, xcb_keycode_t space) {
    bool ok = space != 0;
    for (size_t i = 0; ok && i < 4; i++) {
        xcb_generic_error_t *e = xcb_request_check(x, xcb_grab_key_checked(
            x, 0, x_root, mods | locks[i], space, XCB_GRAB_MODE_ASYNC, XCB_GRAB_MODE_ASYNC));
        ok = !e;
        free(e);
    }
    if (!ok && space) ungrab(mods, space);
    x_wake();
    return ok;
}

void nl_hotkey_off(void) {
    if (grabbed >= 0) ungrab((uint16_t)grabbed, keycode(' '));
    grabbed = -1;
}

// Wayland has no such grab: there the desktop's own shortcut runs `nanolight --toggle`.
uint32_t nl_hotkey(uint32_t code, uint32_t mods) {
    nl_hotkey_off();
    if (wayland() || !x_open() || !grab(x_mods(mods), keycode(' '))) return 0;
    grabbed = x_mods(mods);
    return 1;
}

// The window manager may hold it: Alt Space is its window menu on many desktops.
uint32_t nl_hotkey_taken(uint32_t code, uint32_t mods) {
    if (grabbed == x_mods(mods) || wayland() || !x_open()) return 0;
    xcb_keycode_t space = keycode(' ');
    bool ok = grab(x_mods(mods), space);
    if (ok) ungrab(x_mods(mods), space);
    return !ok;
}

// ----- the panel's window -----

// ui's request for a layer-shell surface: its layer, the edges it hangs from
// and how far, the room it keeps, who has the keyboard, and which screen.
typedef struct {
    uint32_t layer, anchors;
    int32_t top, right, bottom, left, zone;
    uint32_t keyboard, output;
} Layer;
extern void blood_linux_stage_layer(const Layer *request, size_t n);
enum { LAYER_OVERLAY = 3, ANCHOR_TOP = 1, KEYBOARD_EXCLUSIVE = 1, TALLEST = 754 };


static bool is_panel(xcb_window_t w, xcb_atom_t pid) {
    xcb_get_property_reply_t *name = xcb_get_property_reply(x, xcb_get_property(x, 0, w, XCB_ATOM_WM_NAME, XCB_ATOM_STRING, 0, 16), NULL);
    xcb_get_property_reply_t *of = xcb_get_property_reply(x, xcb_get_property(x, 0, w, pid, XCB_ATOM_CARDINAL, 0, 1), NULL);
    bool ours = name && of && of->value_len == 1 && *(uint32_t *)xcb_get_property_value(of) == (uint32_t)getpid()
        && name->value_len == 9 && !memcmp(xcb_get_property_value(name), "Nanolight", 9);
    free(name);
    free(of);
    return ours;
}

// ui's window, unmapped so far, is still the root's child.
void nl_prepare(void) {
    blood_linux_stage_layer(NULL, 0);
    if (wayland() || !x_open()) return;
    active_window = atom("_NET_ACTIVE_WINDOW");
    xcb_atom_t pid = atom("_NET_WM_PID");
    xcb_query_tree_reply_t *t = xcb_query_tree_reply(x, xcb_query_tree(x, x_root), NULL);
    for (int i = 0; t && i < xcb_query_tree_children_length(t); i++) {
        xcb_window_t w = xcb_query_tree_children(t)[i];
        if (w != x_own && is_panel(w, pid)) x_panel = w;
    }
    free(t);
    if (x_panel) {
        // Of these hints a window manager reads one here: no title bar, no border.
        uint32_t hints[5] = { 2 };
        xcb_atom_t motif = atom("_MOTIF_WM_HINTS");
        xcb_change_property(x, XCB_PROP_MODE_REPLACE, x_panel, motif, motif, 32, 5, hints);
        uint32_t events = XCB_EVENT_MASK_PROPERTY_CHANGE;
        xcb_change_window_attributes(x, x_root, XCB_CW_EVENT_MASK, &events);
        xcb_flush(x);
    }
    x_wake();
}

// By the desktop's Xft.dpi, 96 at a scale of 1, kept in the root's resources.
uint32_t nl_scale(void) {
    if (wayland() || !x_open()) return 1000;
    xcb_get_property_reply_t *r = xcb_get_property_reply(x, xcb_get_property(
        x, 0, x_root, XCB_ATOM_RESOURCE_MANAGER, XCB_ATOM_STRING, 0, 65536), NULL);
    double dpi = 0;
    char *all = r ? strndup(xcb_get_property_value(r), (size_t)xcb_get_property_value_length(r)) : NULL;
    const char *line = all ? strstr(all, "Xft.dpi:") : NULL;
    if (line) dpi = strtod(line + 8, NULL);
    free(all);
    free(r);
    x_wake();
    return dpi > 96 && dpi <= 480 ? (uint32_t)(dpi / 96 * 1000) : 1000;
}

void nl_showing(void) {
    uint32_t at = x_pressed_at;
    if (!x_panel || !at) return;
    // Checked: there before ui, on its own connection, maps the window.
    free(xcb_request_check(x, xcb_change_property_checked(
        x, XCB_PROP_MODE_REPLACE, x_panel, atom("_NET_WM_USER_TIME"), XCB_ATOM_CARDINAL, 32, 1, &at)));
    x_wake();
}

void nl_shown(void) {
    // One opening's: a later one, from a menu, is not the key's.
    uint32_t at = atomic_exchange(&x_pressed_at, 0);
    if (!x_panel || !at) return;
    xcb_client_message_event_t m = {
        .response_type = XCB_CLIENT_MESSAGE, .format = 32, .window = x_panel, .type = active_window,
        .data.data32 = { 1, at },
    };
    xcb_send_event(x, 0, x_root, XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT | XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY, (const char *)&m);
    xcb_flush(x);
    x_wake();
}

// ui asks Fontconfig for sans-serif and monospace: here, both are `family`.
static void use_font(const uint8_t *family, size_t family_len) {
    static const char rule[] =
        "<match target='pattern'><test name='family' compare='eq'><string>%s</string></test>"
        "<edit name='family' mode='prepend' binding='strong'><string>%.*s</string></edit></match>";
    // A name that would be markup is no font's.
    if (family_len == 0 || family_len > 128 || memchr(family, '<', family_len) || memchr(family, '&', family_len)) return;
    char sans[512], mono[512], all[1100];
    snprintf(sans, sizeof sans, rule, "sans-serif", (int)family_len, family);
    snprintf(mono, sizeof mono, rule, "monospace", (int)family_len, family);
    snprintf(all, sizeof all, "<fontconfig>%s%s</fontconfig>", sans, mono);
    FcConfigParseAndLoadFromMemory(FcConfigGetCurrent(), (const FcChar8 *)all, FcFalse);
}

typedef struct { struct wl_output *output; int32_t height, scale; } Screen;
static void on_output(void *data, struct wl_registry *r, uint32_t name, const char *is, uint32_t version) {
    Screen *s = data;
    if (!s->output && !strcmp(is, "wl_output") && version >= 2) s->output = wl_registry_bind(r, name, &wl_output_interface, 2);
}
static void on_output_gone(void *data, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener outputs_listener = { on_output, on_output_gone };
static void on_geometry(void *data, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t pixels,
                        const char *make, const char *model, int32_t transform) {}
static void on_mode(void *data, struct wl_output *o, uint32_t flags, int32_t w, int32_t h, int32_t refresh) {
    if (flags & WL_OUTPUT_MODE_CURRENT) ((Screen *)data)->height = h;
}
static void on_done(void *data, struct wl_output *o) {}
static void on_scale(void *data, struct wl_output *o, int32_t scale) { ((Screen *)data)->scale = scale; }
static const struct wl_output_listener output_listener = { .geometry = on_geometry, .mode = on_mode, .done = on_done, .scale = on_scale };

// On Wayland the window hangs from the top of the screen, a fifth of the way
// down, so that the field stays where it is as the panel grows, and is given
// the keys. Without layer-shell the compositor places it.
void nl_opening(const uint8_t *font, size_t font_len) {
    use_font(font, font_len);
    struct wl_display *d = wayland() ? wl_display_connect(NULL) : NULL;
    if (!d) return;
    Screen s = { .scale = 1 };
    struct wl_registry *r = wl_display_get_registry(d);
    wl_registry_add_listener(r, &outputs_listener, &s);
    wl_display_roundtrip(d);
    if (s.output) wl_output_add_listener(s.output, &output_listener, &s);
    wl_display_roundtrip(d);
    wl_display_disconnect(d);
    int32_t height = s.height / (s.scale > 0 ? s.scale : 1), top = height / 5, room = height - TALLEST - 16;
    if (top > room) top = room > 0 ? room : 0;
    static Layer layer = { .layer = LAYER_OVERLAY, .keyboard = KEYBOARD_EXCLUSIVE, .output = UINT32_MAX };
    layer.anchors = height > 0 ? ANCHOR_TOP : 0;
    layer.top = top;
    blood_linux_stage_layer(&layer, 1);
}

uint64_t nl_cjk_font(void) {
    const FcChar32 one = 0x4E2D;
    FcPattern *p = FcPatternCreate();
    FcCharSet *has = FcCharSetCreate();
    FcCharSetAddChar(has, one);
    FcPatternAddCharSet(p, FC_CHARSET, has);
    FcCharSetDestroy(has);
    FcConfigSubstitute(NULL, p, FcMatchPattern);
    FcDefaultSubstitute(p);
    FcResult how;
    FcPattern *m = FcFontMatch(NULL, p, &how);
    FcChar8 *file;
    uint64_t b = 0;
    // The nearest there is, which may not have it either.
    if (m && FcPatternGetCharSet(m, FC_CHARSET, 0, &has) == FcResultMatch && FcCharSetHasChar(has, one)
        && FcPatternGetString(m, FC_FILE, 0, &file) == FcResultMatch) b = blob(0, file, strlen((const char *)file));
    if (m) FcPatternDestroy(m);
    FcPatternDestroy(p);
    return b;
}

// ----- the clipboard, on X11 -----

// XFIXES' word that the clipboard has a new owner.
typedef struct {
    uint8_t type, subtype;
    uint16_t sequence;
    xcb_window_t window, owner;
    xcb_atom_t selection;
    xcb_timestamp_t time, selection_time;
    uint32_t pad[2];
} NewOwner;

// The owner's name: its window's class, else its title, which is all GTK's and
// Qt's hidden windows have.
static void x_owner_name(xcb_window_t owner, char *into, size_t size) {
    static const char qt[] = "Qt Selection Owner for ";
    static const xcb_atom_t from[] = { XCB_ATOM_WM_CLASS, XCB_ATOM_WM_NAME };
    into[0] = 0;
    for (int i = 0; i < 2 && !into[0]; i++) {
        xcb_get_property_reply_t *r = xcb_get_property_reply(x, xcb_get_property(x, 0, owner, from[i], XCB_ATOM_STRING, 0, 64), NULL);
        if (!r) continue;
        // "name\0class\0", or a bare name.
        const char *name = xcb_get_property_value(r);
        size_t n = r->format == 8 ? r->value_len : 0, first = strnlen(name, n);
        if (first + 1 < n && name[first + 1]) name += first + 1, n -= first + 1;
        if (n > sizeof qt - 1 && !memcmp(name, qt, sizeof qt - 1)) name += sizeof qt - 1, n -= sizeof qt - 1;
        snprintf(into, size, "%.*s", (int)strnlen(name, n), name);
        free(r);
    }
}

// What was put in `property`, taken away; 1, 0 when nothing, -1 past `max`.
static int x_take(size_t max, Buf *into, xcb_atom_t *type) {
    xcb_get_property_reply_t *r = xcb_get_property_reply(x, xcb_get_property(
        x, 1, x_own, property, XCB_GET_PROPERTY_TYPE_ANY, 0, (uint32_t)((max + 3) / 4 + 1)), NULL);
    if (!r) return 0;
    *type = r->type;
    int got = r->bytes_after > 0 || into->len + (size_t)xcb_get_property_value_length(r) > max ? -1
        : buf_add(into, xcb_get_property_value(r), (size_t)xcb_get_property_value_length(r));
    // Not taken away by a read that left some of it.
    if (r->bytes_after > 0) xcb_delete_property(x, x_own, property);
    free(r);
    return got;
}

static bool x_converted(const xcb_generic_event_t *e) {
    const xcb_selection_notify_event_t *n = (const void *)e;
    return (e->response_type & 0x7f) == XCB_SELECTION_NOTIFY && n->selection == clipboard && n->target == x_want.target;
}

static bool x_property_event(const xcb_generic_event_t *e) {
    const xcb_property_notify_event_t *n = (const void *)e;
    return (e->response_type & 0x7f) == XCB_PROPERTY_NOTIFY && n->window == x_want.window && n->atom == x_want.target
        && n->state == x_want.state;
}

static int x_convert(xcb_atom_t target, size_t max, Buf *into) {
    into->len = 0;
    x_want.target = target;
    xcb_convert_selection(x, x_own, clipboard, target, property, x_copied_at);
    xcb_generic_event_t *e = x_wait(x_converted, STEP_MS);
    bool ok = e && ((xcb_selection_notify_event_t *)e)->property != XCB_ATOM_NONE;
    free(e);
    if (!ok) return 0;
    xcb_atom_t type = XCB_ATOM_NONE;
    int got = x_take(max, into, &type);
    if (type != incr) return got;
    // In pieces: each comes once the one before is taken away, an empty one last.
    into->len = 0;
    for (;;) {
        x_want.window = x_own, x_want.target = property, x_want.state = XCB_PROPERTY_NEW_VALUE;
        e = x_wait(x_property_event, STEP_MS);
        if (!e) return 0;
        free(e);
        size_t before = into->len;
        got = x_take(max, into, &type);
        if (got != 1 || into->len == before) return got;
    }
}

static Buf x_types;

static bool x_has(const char *type) {
    xcb_atom_t a = atom(type);
    for (size_t i = 0; i < x_types.len / sizeof a; i++) if (((xcb_atom_t *)x_types.bytes)[i] == a) return true;
    return false;
}

static int x_read(const char *type, size_t max, Buf *into) { return x_convert(atom(type), max, into); }

static void x_press_paste(void) {
    uint8_t ctrl = keycode(0xffe3), v = keycode('v');
    if (!ctrl || !v) return;
    const uint8_t keys[4][2] = { { XCB_KEY_PRESS, ctrl }, { XCB_KEY_PRESS, v }, { XCB_KEY_RELEASE, v }, { XCB_KEY_RELEASE, ctrl } };
    for (int i = 0; i < 4; i++) {
        // FakeInput: the header, the kind and the key, and no time, window or place.
        uint8_t body[36] = { [4] = keys[i][0], [5] = keys[i][1] };
        x_ask(&xtest, 2, body, sizeof body, false);
    }
    xcb_flush(x);
}

// True when there was some to do.
static bool x_work(void) {
    bool press, wanted;
    size_t max[4];
    bool own = clip_work(&press, &wanted, max);
    if (own) xcb_set_selection_owner(x, x_own, clipboard, XCB_CURRENT_TIME);
    if (press) {
        xcb_flush(x);
        usleep(PASTE_DELAY_MS * 1000);
        x_press_paste();
    }
    if (wanted) {
        bool concealed = false;
        uint64_t copy = 0;
        if (x_convert(targets_atom, 4096, &x_types) == 1) copy = clip_gather(&(Offer){ x_has, x_read }, max, &concealed);
        clip_was_read(copy, concealed);
    }
    return own || press || wanted;
}

// Another client asks for what this app put there.
static void x_requested(const xcb_selection_request_event_t *e) {
    // Too large for one request, it goes in pieces, one client at a time.
    static bool sending;
    size_t piece = (size_t)xcb_get_maximum_request_length(x) * 4 - 100;
    if (piece > 256 * 1024) piece = 256 * 1024;
    // An old client names no property.
    xcb_atom_t into = e->property ? e->property : e->target;
    const Buf *part = NULL;
    xcb_atom_t types[8] = { targets_atom, own_atom };
    uint32_t n = 2;
    for (const Format *f = formats[owned_kind]; e->selection == clipboard && owned_kind && f->type; f++) {
        types[n] = atom(f->type);
        if (types[n++] == e->target) part = &owned[f->form];
    }
    bool pieces = part && part->len > piece, ok = true;
    if (e->selection == clipboard && owned_kind && e->target == targets_atom) {
        xcb_change_property(x, XCB_PROP_MODE_REPLACE, e->requestor, into, XCB_ATOM_ATOM, 32, n, types);
    } else if (pieces && !sending) {
        uint32_t events = XCB_EVENT_MASK_PROPERTY_CHANGE, size = (uint32_t)part->len;
        xcb_change_window_attributes(x, e->requestor, XCB_CW_EVENT_MASK, &events);
        xcb_change_property(x, XCB_PROP_MODE_REPLACE, e->requestor, into, incr, 32, 1, &size);
    } else if (part && !pieces) {
        xcb_change_property(x, XCB_PROP_MODE_REPLACE, e->requestor, into, e->target, 8, (uint32_t)part->len, part->bytes);
    } else {
        ok = false;
    }
    xcb_selection_notify_event_t answer = {
        .response_type = XCB_SELECTION_NOTIFY, .time = e->time, .requestor = e->requestor, .selection = e->selection,
        .target = e->target, .property = ok ? into : XCB_ATOM_NONE,
    };
    xcb_send_event(x, 0, e->requestor, 0, (const char *)&answer);
    if (!pieces || !ok) return;
    // What the thread may be waiting for itself, further out.
    __typeof__(x_want) outer = x_want;
    sending = true;
    for (size_t at = 0;;) {
        x_want.window = e->requestor, x_want.target = into, x_want.state = XCB_PROPERTY_DELETE;
        xcb_generic_event_t *taken = x_wait(x_property_event, STEP_MS);
        if (!taken) break;
        free(taken);
        size_t some = part->len - at < piece ? part->len - at : piece;
        xcb_change_property(x, XCB_PROP_MODE_REPLACE, e->requestor, into, e->target, 8, (uint32_t)some, part->bytes + at);
        if (some == 0) break;
        at += some;
    }
    uint32_t none = 0;
    xcb_change_window_attributes(x, e->requestor, XCB_CW_EVENT_MASK, &none);
    sending = false;
    x_want = outer;
}

// The window manager's word: ui passes over a focus that comes while the
// panel's key is still held down.
static void x_active_changed(void) {
    xcb_get_property_reply_t *r = xcb_get_property_reply(x, xcb_get_property(x, 0, x_root, active_window, XCB_ATOM_WINDOW, 0, 1), NULL);
    // None for a moment, while the focus goes from one to the next.
    xcb_window_t w = r && r->value_len == 1 ? *(xcb_window_t *)xcb_get_property_value(r) : 0;
    if (w && w != x_panel) happened(NL_LOST_KEYS, NULL, 0);
    free(r);
}

static void x_event(const xcb_generic_event_t *e) {
    static xcb_timestamp_t released;
    uint8_t type = e->response_type & 0x7f;
    if (type == XCB_KEY_RELEASE) {
        released = ((const xcb_key_release_event_t *)e)->time;
    } else if (type == XCB_KEY_PRESS) {
        // Held down, it is released and pressed again at the same time.
        xcb_timestamp_t at = ((const xcb_key_press_event_t *)e)->time;
        if (at == released) return;
        x_pressed_at = at;
        happened(NL_HOTKEY, NULL, 0);
    } else if (type == XCB_PROPERTY_NOTIFY && ((const xcb_property_notify_event_t *)e)->window == x_root) {
        if (((const xcb_property_notify_event_t *)e)->atom == active_window) x_active_changed();
    } else if (type == XCB_SELECTION_REQUEST) {
        x_requested((const void *)e);
    } else if (type == XCB_SELECTION_CLEAR && ((const xcb_selection_clear_event_t *)e)->selection == clipboard) {
        owned_kind = 0;
    } else if (x_fixes_event && type == x_fixes_event) {
        const NewOwner *n = (const void *)e;
        if (n->selection != clipboard || !n->owner || n->owner == x_own) return;
        x_copied_at = n->selection_time;
        char name[128];
        x_owner_name(n->owner, name, sizeof name);
        clip_changed(name);
    }
}

static bool x_watch(void) {
    if (!x_open()) return false;
    const xcb_query_extension_reply_t *has = xcb_get_extension_data(x, &fixes), *test = xcb_get_extension_data(x, &xtest);
    if (!has || !has->present) return false;
    clipboard = atom("CLIPBOARD"), targets_atom = atom("TARGETS"), incr = atom("INCR");
    property = atom("NANOLIGHT_CLIPBOARD"), own_atom = atom(own_type);
    // Its version must be agreed on first: QueryVersion, then SelectSelectionInput
    // for the clipboard's new owners.
    uint32_t version[3] = { 0, 5, 0 }, select[4] = { 0, x_own, clipboard, 1 };
    free(xcb_wait_for_reply(x, x_ask(&fixes, 0, version, sizeof version, true), NULL));
    x_fixes_event = has->first_event;
    x_ask(&fixes, 2, select, sizeof select, false);
    clip_can_press = test && test->present;
    xcb_flush(x);
    x_wake();
    clip_wake = x_wake;
    return true;
}

// ----- the clipboard, on Wayland -----

// data-control, as libwayland wants a protocol described. ext's and wlr's say
// the same under two names, filled in once it is known which one is there.
static struct wl_interface control_manager, control_device, control_source, control_offer;
static const struct wl_interface *no_object[4];
static const struct wl_interface *a_source[] = { &control_source }, *an_offer[] = { &control_offer };
static const struct wl_interface *a_device[] = { &control_device, &wl_seat_interface };
static const struct wl_message manager_requests[] = {
    { "create_data_source", "n", a_source }, { "get_data_device", "no", a_device }, { "destroy", "", no_object },
};
static const struct wl_message device_requests[] = {
    { "set_selection", "?o", a_source }, { "destroy", "", no_object }, { "set_primary_selection", "?o", a_source },
};
static const struct wl_message device_events[] = {
    { "data_offer", "n", an_offer }, { "selection", "?o", an_offer }, { "finished", "", no_object },
    { "primary_selection", "?o", an_offer },
};
static const struct wl_message source_requests[] = { { "offer", "s", no_object }, { "destroy", "", no_object } };
static const struct wl_message source_events[] = { { "send", "sh", no_object }, { "cancelled", "", no_object } };
static const struct wl_message offer_requests[] = { { "receive", "sh", no_object }, { "destroy", "", no_object } };
static const struct wl_message offer_events[] = { { "offer", "s", no_object } };

// The virtual keyboard a paste is typed on.
static const struct wl_interface keyboard;
static const struct wl_interface *a_keyboard[] = { &wl_seat_interface, &keyboard };
static const struct wl_message keyboards_requests[] = { { "create_virtual_keyboard", "on", a_keyboard } };
static const struct wl_message keyboard_requests[] = {
    { "keymap", "uhu", no_object }, { "key", "uuu", no_object }, { "modifiers", "uuuu", no_object }, { "destroy", "", no_object },
};
static const struct wl_interface keyboards = { "zwp_virtual_keyboard_manager_v1", 1, 1, keyboards_requests, 0, NULL };
static const struct wl_interface keyboard = { "zwp_virtual_keyboard_v1", 1, 4, keyboard_requests, 0, NULL };

// Left Control and V, by evdev's codes (29 and 47) plus 8.
static const char keymap[] =
    "xkb_keymap {\n"
    "xkb_keycodes { <LCTL> = 37; <AB04> = 55; };\n"
    "xkb_types { include \"complete\" };\n"
    "xkb_compat { include \"complete\" };\n"
    "xkb_symbols { key <LCTL> { [ Control_L ] }; key <AB04> { [ v, V ] }; modifier_map Control { <LCTL> }; };\n"
    "};\n";
enum { KEY_CTRL = 29, KEY_V = 47, CTRL_HELD = 4 };

static struct wl_display *wl;
static struct wl_proxy *wl_seat_proxy, *wl_manager, *wl_device, *wl_source, *wl_keyboards, *wl_keyboard;
static uint32_t wl_seat_name, wl_ext_name, wl_wlr_name, wl_keyboards_name;
static int wl_kick[2] = { -1, -1 };
static bool wl_watching;

// A selection as it is offered: its types.
typedef struct {
    struct wl_proxy *proxy;
    char *types[64];
    int n;
} Offered;
static Offered *wl_now;

// Requests by their place in the tables above.
#define WL_SEND(proxy, op, ...) wl_proxy_marshal_flags(proxy, op, NULL, wl_proxy_get_version(proxy), 0, ##__VA_ARGS__)
#define WL_MAKE(proxy, op, made, ...) wl_proxy_marshal_flags(proxy, op, made, wl_proxy_get_version(proxy), 0, NULL, ##__VA_ARGS__)
#define WL_DESTROY(proxy) wl_proxy_marshal_flags(proxy, 1, NULL, wl_proxy_get_version(proxy), WL_MARSHAL_FLAG_DESTROY)
#define WL_LISTEN(proxy, listener, data) wl_proxy_add_listener(proxy, (void (**)(void))(uintptr_t)(listener), data)

static void wl_wake(void) { (void)!write(wl_kick[1], "", 1); }

static void on_global(void *data, struct wl_registry *r, uint32_t name, const char *is, uint32_t version) {
    if (!strcmp(is, "wl_seat") && !wl_seat_name) wl_seat_name = name;
    if (!strcmp(is, "ext_data_control_manager_v1")) wl_ext_name = name;
    if (!strcmp(is, "zwlr_data_control_manager_v1")) wl_wlr_name = name;
    if (!strcmp(is, keyboards.name)) wl_keyboards_name = name;
}
static void on_global_gone(void *data, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_listener = { on_global, on_global_gone };

static void on_type(void *data, struct wl_proxy *proxy, const char *type) {
    Offered *o = data;
    if (o->n < 64) o->types[o->n++] = strdup(type);
}
static const struct { void (*offer)(void *, struct wl_proxy *, const char *); } offer_listener = { on_type };

static void offer_drop(Offered *o) {
    if (!o) return;
    WL_DESTROY(o->proxy);
    for (int i = 0; i < o->n; i++) free(o->types[i]);
    free(o);
}

static void on_offer(void *data, struct wl_proxy *device, struct wl_proxy *proxy) {
    Offered *o = calloc(1, sizeof(Offered));
    if (!o) return;
    o->proxy = proxy;
    WL_LISTEN(proxy, &offer_listener, o);
}

static bool wl_has(const char *type) {
    for (int i = 0; wl_now && i < wl_now->n; i++) if (!strcmp(wl_now->types[i], type)) return true;
    return false;
}

static void on_selection(void *data, struct wl_proxy *device, struct wl_proxy *proxy) {
    offer_drop(wl_now);
    wl_now = proxy ? wl_proxy_get_user_data(proxy) : NULL;
    // The one that was there at the start is no copy, nor is this app's own.
    if (wl_watching && wl_now && !wl_has(own_type)) clip_changed("");
}
static void on_finished(void *data, struct wl_proxy *device) {}
static void on_primary(void *data, struct wl_proxy *device, struct wl_proxy *proxy) {
    if (proxy) offer_drop(wl_proxy_get_user_data(proxy));
}
static const struct {
    void (*data_offer)(void *, struct wl_proxy *, struct wl_proxy *);
    void (*selection)(void *, struct wl_proxy *, struct wl_proxy *);
    void (*finished)(void *, struct wl_proxy *);
    void (*primary)(void *, struct wl_proxy *, struct wl_proxy *);
} device_listener = { on_offer, on_selection, on_finished, on_primary };

static int wl_read(const char *type, size_t max, Buf *into) {
    into->len = 0;
    int p[2];
    if (!wl_now || pipe2(p, O_CLOEXEC) != 0) return 0;
    WL_SEND(wl_now->proxy, 0, type, p[1]);
    wl_display_flush(wl);
    close(p[1]);
    int got = 0;
    for (int64_t until = now_ms() + STEP_MS, left; (left = until - now_ms()) > 0;) {
        struct pollfd f = { p[0], POLLIN, 0 };
        if (poll(&f, 1, (int)left) <= 0) continue;
        uint8_t some[65536];
        ssize_t n = read(p[0], some, sizeof some);
        if (n > 0 && into->len + (size_t)n <= max && buf_add(into, some, (size_t)n)) continue;
        got = n == 0 ? 1 : n > 0 ? -1 : 0;
        break;
    }
    close(p[0]);
    return got;
}

static void on_send(void *data, struct wl_proxy *source, const char *type, int32_t fd) {
    const Buf *part = source == wl_source ? owned_as(type) : NULL;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    for (size_t at = 0; part && at < part->len;) {
        struct pollfd f = { fd, POLLOUT, 0 };
        if (poll(&f, 1, STEP_MS) <= 0) break;
        ssize_t n = write(fd, part->bytes + at, part->len - at);
        if (n < 0 && errno != EAGAIN) break;
        if (n > 0) at += (size_t)n;
    }
    close(fd);
}
static void on_cancelled(void *data, struct wl_proxy *source) {
    if (source == wl_source) {
        wl_source = NULL;
        owned_kind = 0;
    }
    WL_DESTROY(source);
}
static const struct {
    void (*send)(void *, struct wl_proxy *, const char *, int32_t);
    void (*cancelled)(void *, struct wl_proxy *);
} source_listener = { on_send, on_cancelled };

static void wl_own(void) {
    struct wl_proxy *s = WL_MAKE(wl_manager, 0, &control_source);
    if (!s) return;
    WL_LISTEN(s, &source_listener, NULL);
    for (const Format *f = formats[owned_kind]; f->type; f++) WL_SEND(s, 0, f->type);
    WL_SEND(s, 0, own_type);
    WL_SEND(wl_device, 0, s);
    if (wl_source) WL_DESTROY(wl_source);
    wl_source = s;
}

// Made with its keys the first time one is pressed.
static bool wl_has_keyboard(void) {
    if (wl_keyboard) return true;
    int fd = memfd_create("nanolight-keymap", MFD_CLOEXEC);
    if (fd < 0) return false;
    if (write(fd, keymap, sizeof keymap) == (ssize_t)sizeof keymap) {
        // The one request here that names what it makes last.
        wl_keyboard = wl_proxy_marshal_flags(wl_keyboards, 0, &keyboard, 1, 0, wl_seat_proxy, NULL);
        // 1: a keymap as text.
        if (wl_keyboard) WL_SEND(wl_keyboard, 0, 1u, fd, (uint32_t)sizeof keymap);
    }
    close(fd);
    return wl_keyboard != NULL;
}

static void wl_press_paste(void) {
    if (!wl_has_keyboard()) return;
    const uint32_t keys[4][2] = { { KEY_CTRL, 1 }, { KEY_V, 1 }, { KEY_V, 0 }, { KEY_CTRL, 0 } };
    WL_SEND(wl_keyboard, 2, (uint32_t)CTRL_HELD, 0u, 0u, 0u);
    for (int i = 0; i < 4; i++) WL_SEND(wl_keyboard, 1, (uint32_t)now_ms(), keys[i][0], keys[i][1]);
    WL_SEND(wl_keyboard, 2, 0u, 0u, 0u, 0u);
}

static void wl_work(void) {
    bool press, wanted;
    size_t max[4];
    if (clip_work(&press, &wanted, max)) wl_own();
    if (press) {
        wl_display_flush(wl);
        usleep(PASTE_DELAY_MS * 1000);
        wl_press_paste();
    }
    if (wanted) {
        bool concealed = false;
        uint64_t copy = clip_gather(&(Offer){ wl_has, wl_read }, max, &concealed);
        clip_was_read(copy, concealed);
    }
}

static void *wl_loop(void *arg) {
    // An app that closes its pipe early is no reason to end this one.
    sigset_t pipe;
    sigemptyset(&pipe);
    sigaddset(&pipe, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &pipe, NULL);
    for (;;) {
        while (wl_display_prepare_read(wl) != 0) if (wl_display_dispatch_pending(wl) < 0) return NULL;
        wl_display_flush(wl);
        struct pollfd p[2] = { { wl_display_get_fd(wl), POLLIN, 0 }, { wl_kick[0], POLLIN, 0 } };
        poll(p, 2, -1);
        if (p[0].revents) wl_display_read_events(wl); else wl_display_cancel_read(wl);
        if (wl_display_dispatch_pending(wl) < 0) return NULL;
        drain(wl_kick[0]);
        wl_work();
    }
}

static uint32_t wl_watch(void) {
    wl = wl_display_connect(NULL);
    if (!wl) return NL_NOT_WATCHING;
    struct wl_registry *r = wl_display_get_registry(wl);
    wl_registry_add_listener(r, &registry_listener, NULL);
    uint32_t how = wl_display_roundtrip(wl) < 0 ? NL_NOT_WATCHING : NL_WATCHING;
    uint32_t control = wl_ext_name ? wl_ext_name : wl_wlr_name;
    if (how == NL_WATCHING && (!control || !wl_seat_name)) how = NL_NO_DATA_CONTROL;
    if (how == NL_WATCHING) {
        static char names[4][40];
        static const char *const things[] = { "manager", "device", "source", "offer" };
        for (int i = 0; i < 4; i++) {
            snprintf(names[i], sizeof names[i], "%s_data_control_%s_v1", wl_ext_name ? "ext" : "zwlr", things[i]);
        }
        control_manager = (struct wl_interface){ names[0], 1, 3, manager_requests, 0, NULL };
        control_device = (struct wl_interface){ names[1], 1, 3, device_requests, 4, device_events };
        control_source = (struct wl_interface){ names[2], 1, 2, source_requests, 2, source_events };
        control_offer = (struct wl_interface){ names[3], 1, 2, offer_requests, 1, offer_events };
        wl_seat_proxy = wl_registry_bind(r, wl_seat_name, &wl_seat_interface, 1);
        wl_manager = wl_registry_bind(r, control, &control_manager, 1);
        if (wl_keyboards_name) wl_keyboards = wl_registry_bind(r, wl_keyboards_name, &keyboards, 1);
        wl_device = WL_MAKE(wl_manager, 1, &control_device, wl_seat_proxy);
        WL_LISTEN(wl_device, &device_listener, NULL);
        if (wl_display_roundtrip(wl) < 0 || pipe2(wl_kick, O_CLOEXEC | O_NONBLOCK) != 0) how = NL_NOT_WATCHING;
        wl_watching = true;
    }
    if (how == NL_WATCHING && on_thread(wl_loop, NULL)) {
        clip_can_press = wl_keyboards != NULL;
        clip_wake = wl_wake;
        return NL_WATCHING;
    }
    wl_display_disconnect(wl);
    wl = NULL;
    return how;
}

// Wayland's clipboard where the compositor lets it be watched, else X11's,
// which a Wayland session may have too.
uint32_t nl_clip_watch(uint32_t on) {
    atomic_store(&clip_on, on != 0);
    if (!on || clip_wake) return on ? NL_WATCHING : NL_NOT_WATCHING;
    uint32_t how = wayland() ? wl_watch() : NL_NOT_WATCHING;
    if (how != NL_WATCHING && env("DISPLAY") && x_watch()) how = NL_WATCHING;
    return how;
}

// ----- a picture -----

// gdk-pixbuf, which draws SVG too, where it is installed.
uint64_t nl_picture(const uint8_t *path, size_t path_len, uint32_t px) {
    static struct {
        void *(*gdk_pixbuf_new_from_file_at_size)(const char *, int, int, void **);
        int (*gdk_pixbuf_get_width)(const void *);
        int (*gdk_pixbuf_get_height)(const void *);
        int (*gdk_pixbuf_get_rowstride)(const void *);
        int (*gdk_pixbuf_get_n_channels)(const void *);
        const uint8_t *(*gdk_pixbuf_get_pixels)(const void *);
        void (*g_object_unref)(void *);
    } g;
    static bool tried, ok;
    if (!tried) {
        tried = true;
        void *lib = dlopen("libgdk_pixbuf-2.0.so.0", RTLD_NOW), *objects = dlopen("libgobject-2.0.so.0", RTLD_NOW);
        if (!lib || !objects) return 0;
#define FIND(from, f) if (!(g.f = (__typeof__(g.f))dlsym(from, #f))) return 0;
        FIND(lib, gdk_pixbuf_new_from_file_at_size) FIND(lib, gdk_pixbuf_get_width) FIND(lib, gdk_pixbuf_get_height)
        FIND(lib, gdk_pixbuf_get_rowstride) FIND(lib, gdk_pixbuf_get_n_channels) FIND(lib, gdk_pixbuf_get_pixels)
        FIND(objects, g_object_unref)
#undef FIND
        ok = true;
    }
    if (!ok) return 0;
    char *name = strndup((const char *)path, path_len);
    void *image = name ? g.gdk_pixbuf_new_from_file_at_size(name, (int)px, (int)px, NULL) : NULL;
    free(name);
    if (!image) return 0;
    // Its longer side is `px`: in the middle of a square, clear around it.
    int w = g.gdk_pixbuf_get_width(image), h = g.gdk_pixbuf_get_height(image);
    int stride = g.gdk_pixbuf_get_rowstride(image), n = g.gdk_pixbuf_get_n_channels(image);
    const uint8_t *from = g.gdk_pixbuf_get_pixels(image);
    uint8_t *rgba = calloc((size_t)px * px, 4);
    uint64_t b = 0;
    if (rgba && w <= (int)px && h <= (int)px) {
        for (int y = 0; y < h; y++) {
            for (int col = 0; col < w; col++) {
                uint8_t *to = rgba + (((size_t)y + (px - (uint32_t)h) / 2) * px + (size_t)col + (px - (uint32_t)w) / 2) * 4;
                memcpy(to, from + y * stride + col * n, 3);
                to[3] = n == 4 ? from[y * stride + col * n + 3] : 255;
            }
        }
        b = blob(px, rgba, (size_t)px * px * 4);
    }
    free(rgba);
    g.g_object_unref(image);
    return b;
}

// Opened by Blood, with the desktop's own commands (nl.apps); the desktop's
// colors and opening at login are its files (nl.look, nl.login).
void nl_open_url(const uint8_t *url, size_t url_len) {}
void nl_open_path(const uint8_t *path, size_t path_len) {}
uint32_t nl_dark(void) { return 0; }
uint32_t nl_login(uint32_t set) { return 0; }
