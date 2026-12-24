// What only a Mac has (nl_native.h), answered with nothing on a PC.
#include "blob.h"

uint64_t nl_pref_get(const uint8_t *key, size_t key_len) { return 0; }
uint32_t nl_pref_set(const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len) { return 0; }
void nl_pref_remove(const uint8_t *key, size_t key_len) {}
void nl_screen(float *into, size_t n) {}
uint32_t nl_idle_s(void) { return 0; }
void nl_page_load(const uint8_t *url, size_t url_len, float top, float bottom) {}
void nl_page_show(void) {}
void nl_page_hide(void) {}
uint32_t nl_record(uint32_t on) { return 0; }
uint64_t nl_system_keys(void) { return 0; }
void nl_system_key_off(uint32_t id) {}
void nl_tray(uint32_t shown, const uint8_t *symbol, size_t symbol_len, const uint8_t *menu, size_t menu_len) {}
uint64_t nl_app_names(const uint8_t *paths, size_t paths_len) { return 0; }
uint64_t nl_running(void) { return 0; }
void nl_quit_app(const uint8_t *bundle, size_t bundle_len) {}
