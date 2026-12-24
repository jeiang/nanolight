// The bytes and events every system's file hands back (nl_native.h).
#include "nl_native.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct Blob {
    int64_t code;
    size_t len;
    struct Blob *next;
    uint8_t bytes[];
} Blob;

static uint64_t blob(int64_t code, const void *bytes, size_t len) {
    Blob *b = malloc(sizeof(Blob) + len);
    if (!b) return 0;
    b->code = code;
    b->len = len;
    b->next = NULL;
    if (len > 0) memcpy(b->bytes, bytes, len);
    return (uint64_t)(uintptr_t)b;
}

uint64_t nl_blob_len(uint64_t h) { return ((Blob *)(uintptr_t)h)->len; }
int64_t nl_blob_code(uint64_t h) { return ((Blob *)(uintptr_t)h)->code; }
void nl_blob_take(uint64_t h, uint8_t *into, size_t n) {
    Blob *b = (Blob *)(uintptr_t)h;
    if (n > 0) memcpy(into, b->bytes, n < b->len ? n : b->len);
    free(b);
}

uint64_t nl_icon(void) {
    static const uint8_t png[] = {
#embed "../../icon-256.png"
    };
    return blob(0, png, sizeof png);
}

// A request out, and its answer once `fetch_done` was called, on any thread.
typedef struct { _Atomic uint64_t answer; } Fetch;

static void fetch_done(Fetch *f, uint64_t answer) { atomic_store(&f->answer, answer); }

uint64_t nl_fetched(uint64_t h) {
    Fetch *f = (Fetch *)(uintptr_t)h;
    uint64_t answer = atomic_load(&f->answer);
    if (answer) free(f);
    return answer;
}

// blood's ui: wakes the window `host`, from any thread.
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
// A kind of our own, which ui passes over.
#define NL_WAKE_KIND 0x4e4c

// Held for a few instructions at a time.
static atomic_flag events_held = ATOMIC_FLAG_INIT;
static void events_lock(void) { while (atomic_flag_test_and_set_explicit(&events_held, memory_order_acquire)) {} }
static void events_unlock(void) { atomic_flag_clear_explicit(&events_held, memory_order_release); }
static Blob *events_first, *events_last;
static uint64_t wake_host;

void nl_wake(uint64_t host) {
    events_lock();
    wake_host = host;
    events_unlock();
}

static void happened(int64_t kind, const void *bytes, size_t len) {
    Blob *b = (Blob *)(uintptr_t)blob(kind, bytes, len);
    if (!b) return;
    events_lock();
    if (events_last) events_last->next = b; else events_first = b;
    events_last = b;
    events_unlock();
    nl_ring();
}

void nl_ring(void) {
    events_lock();
    uint64_t host = wake_host;
    events_unlock();
    if (host) blood_ui_post_event(host, NL_WAKE_KIND, 0, 0, 0);
}

uint64_t nl_next_event(void) {
    events_lock();
    Blob *b = events_first;
    if (b) {
        events_first = b->next;
        if (!events_first) events_last = NULL;
    }
    events_unlock();
    return (uint64_t)(uintptr_t)b;
}
