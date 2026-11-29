// What cef_shim.c and ext_shim.c share. Not for Swift.
#ifndef SEARCH_SHELL_INTERNAL_H
#define SEARCH_SHELL_INTERNAL_H

#include <stdatomic.h>
#include <string.h>

#include "cef_shim.h"
#include "ext_shim.h"
#include "include/capi/cef_app_capi.h"
#include "include/capi/cef_browser_capi.h"
#include "include/capi/cef_client_capi.h"
#include "include/capi/cef_display_handler_capi.h"
#include "include/capi/cef_life_span_handler_capi.h"
#include "include/capi/cef_load_handler_capi.h"
#include "include/capi/cef_render_handler_capi.h"
#include "include/capi/cef_render_process_handler_capi.h"
#include "include/capi/cef_request_handler_capi.h"
#include "include/capi/cef_scheme_capi.h"
#include "include/capi/cef_values_capi.h"

#define container_of(ptr, type, member) \
  ((type*)((char*)(ptr) - offsetof(type, member)))

#define RELEASE(obj)                       \
  do {                                     \
    if (obj) (obj)->base.release(&(obj)->base); \
  } while (0)

void str_set(cef_string_t* s, const char* utf8);
char* str_dup(const cef_string_t* s);
char* str_take(cef_string_userfree_t s);
/// A struct that lives as long as the process: its count never reaches 0.
void forever(cef_base_ref_counted_t* base, size_t size);

// ---------------------------------------------------------------------------
// The browser object

struct ShellBrowser {
  atomic_int refs;
  ShellBrowserCallbacks cbs;
  int transparent, trusted, private_session;
  int swift_released;
  cef_browser_t* browser;  // ours once on_after_created runs
  char* pending_url;       // a load asked for before the browser existed
  ShellExtMessageFn ext_listener;  // ext_shim.c
  void* ext_context;

  cef_client_t client;
  cef_render_handler_t render;
  cef_display_handler_t display;
  cef_load_handler_t load;
  cef_life_span_handler_t life;
};


// ext_shim.c, called from cef_shim.c's handlers.
void ext_register_schemes(cef_scheme_registrar_t* registrar);
cef_request_handler_t* ext_request_handler(void);  // with a reference for the caller
int ext_browser_message(ShellBrowser* b, cef_frame_t* frame,
                        cef_process_message_t* message);
void ext_renderer_browser_created(cef_browser_t* browser,
                                  cef_dictionary_value_t* extra);
void ext_renderer_browser_destroyed(cef_browser_t* browser);
void ext_renderer_context_created(cef_browser_t* browser, cef_frame_t* frame,
                                  cef_v8_context_t* context);
void ext_renderer_context_released(cef_browser_t* browser, cef_frame_t* frame,
                                   cef_v8_context_t* context);
int ext_renderer_message(cef_browser_t* browser, cef_frame_t* frame,
                         cef_process_message_t* message);

/// shell_browser_new with extra info for the renderer (may be NULL).
ShellBrowser* shell_browser_create(const char* url, ShellBrowserCallbacks cbs,
                                   int transparent, int trusted,
                                   int private_session,
                                   cef_dictionary_value_t* extra);

#endif
