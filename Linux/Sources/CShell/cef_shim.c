// CEF's C API behind the plain interface in cef_shim.h.
//
// Reference counting, the rules CEF's C API keeps (see libcef_dll/ctocpp):
// - a CEF object handed to one of our callbacks comes with a reference we
//   must release;
// - a CEF object a CEF function returns is ours to release;
// - a struct of ours handed to a CEF function, or returned from a getter,
//   gives CEF one reference, so we add one first.
// Every handler of a browser lives inside its ShellBrowser and counts on the
// ShellBrowser's one count, which frees it when CEF and Swift are both done.

#include "cef_shim.h"

#include <glib.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "include/cef_api_hash.h"
#include "include/capi/cef_app_capi.h"
#include "include/capi/cef_browser_capi.h"
#include "include/capi/cef_browser_process_handler_capi.h"
#include "include/capi/cef_client_capi.h"
#include "include/capi/cef_display_handler_capi.h"
#include "include/capi/cef_frame_capi.h"
#include "include/capi/cef_life_span_handler_capi.h"
#include "include/capi/cef_load_handler_capi.h"
#include "include/capi/cef_process_message_capi.h"
#include "include/capi/cef_render_handler_capi.h"
#include "include/capi/cef_render_process_handler_capi.h"
#include "include/capi/cef_request_context_capi.h"
#include "include/capi/cef_v8_capi.h"
#include "include/capi/cef_values_capi.h"

#include "shell_internal.h"

// ---------------------------------------------------------------------------
// Strings

void str_set(cef_string_t* s, const char* utf8) {
  if (!utf8) utf8 = "";
  cef_string_utf8_to_utf16(utf8, strlen(utf8), s);
}

char* str_dup(const cef_string_t* s) {
  if (!s || !s->str || s->length == 0) return strdup("");
  cef_string_utf8_t out = {0};
  cef_string_utf16_to_utf8(s->str, s->length, &out);
  char* r = strndup(out.str ? out.str : "", out.length);
  cef_string_utf8_clear(&out);
  return r;
}

char* str_take(cef_string_userfree_t s) {
  char* r = str_dup(s);
  if (s) cef_string_userfree_free(s);
  return r;
}

// ---------------------------------------------------------------------------
// Objects that live for the whole process (the app and its handlers). Their
// counts never reach zero, so add and release only keep the books.

static void CEF_CALLBACK forever_add(cef_base_ref_counted_t* self) { (void)self; }
static int CEF_CALLBACK forever_release(cef_base_ref_counted_t* self) {
  (void)self;
  return 0;
}
static int CEF_CALLBACK forever_one(cef_base_ref_counted_t* self) {
  (void)self;
  return 0;
}
static int CEF_CALLBACK forever_some(cef_base_ref_counted_t* self) {
  (void)self;
  return 1;
}

void forever(cef_base_ref_counted_t* base, size_t size) {
  memset(base, 0, size);
  base->size = size;
  base->add_ref = forever_add;
  base->release = forever_release;
  base->has_one_ref = forever_one;
  base->has_at_least_one_ref = forever_some;
}

static void browser_retain(ShellBrowser* b) { atomic_fetch_add(&b->refs, 1); }

static int browser_drop(ShellBrowser* b) {
  if (atomic_fetch_sub(&b->refs, 1) == 1) {
    free(b->pending_url);
    free(b);
    return 1;
  }
  return 0;
}

// Each embedded handler's base forwards to its ShellBrowser's count.
#define SHARED_BASE(field, type)                                             \
  static void CEF_CALLBACK field##_add(cef_base_ref_counted_t* self) {       \
    browser_retain(container_of((type*)self, ShellBrowser, field));          \
  }                                                                          \
  static int CEF_CALLBACK field##_release(cef_base_ref_counted_t* self) {    \
    return browser_drop(container_of((type*)self, ShellBrowser, field));     \
  }                                                                          \
  static int CEF_CALLBACK field##_one(cef_base_ref_counted_t* self) {        \
    return atomic_load(&container_of((type*)self, ShellBrowser, field)->refs) \
           == 1;                                                             \
  }                                                                          \
  static int CEF_CALLBACK field##_some(cef_base_ref_counted_t* self) {       \
    return atomic_load(&container_of((type*)self, ShellBrowser, field)->refs) \
           >= 1;                                                             \
  }                                                                          \
  static void field##_base(ShellBrowser* b) {                                \
    memset(&b->field, 0, sizeof(type));                                      \
    b->field.base.size = sizeof(type);                                       \
    b->field.base.add_ref = field##_add;                                     \
    b->field.base.release = field##_release;                                 \
    b->field.base.has_one_ref = field##_one;                                 \
    b->field.base.has_at_least_one_ref = field##_some;                       \
  }

SHARED_BASE(client, cef_client_t)
SHARED_BASE(render, cef_render_handler_t)
SHARED_BASE(display, cef_display_handler_t)
SHARED_BASE(load, cef_load_handler_t)
SHARED_BASE(life, cef_life_span_handler_t)

#define OWNER(self, field) container_of(self, ShellBrowser, field)

// --- render handler --------------------------------------------------------

static void view_size(ShellBrowser* b, int* w, int* h, float* scale) {
  *w = 800;
  *h = 600;
  *scale = 1;
  if (b->cbs.view_size) b->cbs.view_size(b->cbs.context, w, h, scale);
  if (*w < 1) *w = 1;
  if (*h < 1) *h = 1;
  if (*scale <= 0) *scale = 1;
}

static void CEF_CALLBACK render_get_view_rect(cef_render_handler_t* self,
                                              cef_browser_t* browser,
                                              cef_rect_t* rect) {
  ShellBrowser* b = OWNER(self, render);
  float scale;
  rect->x = rect->y = 0;
  view_size(b, &rect->width, &rect->height, &scale);
  RELEASE(browser);
}

static int CEF_CALLBACK render_get_screen_info(cef_render_handler_t* self,
                                               cef_browser_t* browser,
                                               cef_screen_info_t* info) {
  ShellBrowser* b = OWNER(self, render);
  int w, h;
  float scale;
  view_size(b, &w, &h, &scale);
  info->device_scale_factor = scale;
  info->depth = 24;
  info->depth_per_component = 8;
  info->rect = (cef_rect_t){0, 0, w, h};
  info->available_rect = info->rect;
  RELEASE(browser);
  return 1;
}

static int CEF_CALLBACK render_get_screen_point(cef_render_handler_t* self,
                                                cef_browser_t* browser, int x,
                                                int y, int* sx, int* sy) {
  (void)self;
  // Wayland never says where a window is; the view's own point is the best
  // there is, and CEF only uses it to place its own popups, which we draw.
  *sx = x;
  *sy = y;
  RELEASE(browser);
  return 1;
}

static void CEF_CALLBACK render_on_popup_show(cef_render_handler_t* self,
                                              cef_browser_t* browser,
                                              int show) {
  ShellBrowser* b = OWNER(self, render);
  if (!show && b->cbs.popup) b->cbs.popup(b->cbs.context, 0, 0, 0, 0, 0);
  RELEASE(browser);
}

static void CEF_CALLBACK render_on_popup_size(cef_render_handler_t* self,
                                              cef_browser_t* browser,
                                              const cef_rect_t* r) {
  ShellBrowser* b = OWNER(self, render);
  if (b->cbs.popup)
    b->cbs.popup(b->cbs.context, 1, r->x, r->y, r->width, r->height);
  RELEASE(browser);
}

static void CEF_CALLBACK render_on_paint(cef_render_handler_t* self,
                                         cef_browser_t* browser,
                                         cef_paint_element_type_t type,
                                         size_t ndirty,
                                         cef_rect_t const* dirty,
                                         const void* buffer, int w, int h) {
  (void)ndirty;
  (void)dirty;
  ShellBrowser* b = OWNER(self, render);
  if (b->cbs.paint)
    b->cbs.paint(b->cbs.context, type == PET_POPUP, buffer, w, h, w * 4);
  RELEASE(browser);
}

#define FOURCC(a, b, c, d) \
  ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))

static void CEF_CALLBACK render_on_accelerated_paint(
    cef_render_handler_t* self, cef_browser_t* browser,
    cef_paint_element_type_t type, size_t ndirty, cef_rect_t const* dirty,
    const cef_accelerated_paint_info_t* info) {
  (void)ndirty;
  (void)dirty;
  ShellBrowser* b = OWNER(self, render);
  if (b->cbs.paint_dmabuf && info && info->plane_count > 0) {
    int fds[kAcceleratedPaintMaxPlanes];
    uint32_t strides[kAcceleratedPaintMaxPlanes];
    uint64_t offsets[kAcceleratedPaintMaxPlanes];
    int n = info->plane_count;
    if (n > kAcceleratedPaintMaxPlanes) n = kAcceleratedPaintMaxPlanes;
    for (int i = 0; i < n; i++) {
      fds[i] = info->planes[i].fd;
      strides[i] = info->planes[i].stride;
      offsets[i] = info->planes[i].offset;
    }
    // DRM names the bytes in memory order backwards: BGRA bytes are
    // ARGB8888, RGBA bytes are ABGR8888.
    uint32_t fourcc = info->format == CEF_COLOR_TYPE_RGBA_8888
                          ? FOURCC('A', 'B', '2', '4')
                          : FOURCC('A', 'R', '2', '4');
    b->cbs.paint_dmabuf(b->cbs.context, type == PET_POPUP,
                        info->extra.coded_size.width,
                        info->extra.coded_size.height, fourcc, info->modifier,
                        n, fds, strides, offsets);
  }
  RELEASE(browser);
}

// --- display handler -------------------------------------------------------

static void CEF_CALLBACK display_on_address_change(cef_display_handler_t* self,
                                                   cef_browser_t* browser,
                                                   cef_frame_t* frame,
                                                   const cef_string_t* url) {
  ShellBrowser* b = OWNER(self, display);
  if (frame && frame->is_main(frame) && b->cbs.address) {
    char* s = str_dup(url);
    b->cbs.address(b->cbs.context, s);
    free(s);
  }
  RELEASE(frame);
  RELEASE(browser);
}

static void CEF_CALLBACK display_on_title_change(cef_display_handler_t* self,
                                                 cef_browser_t* browser,
                                                 const cef_string_t* title) {
  ShellBrowser* b = OWNER(self, display);
  if (b->cbs.title) {
    char* s = str_dup(title);
    b->cbs.title(b->cbs.context, s);
    free(s);
  }
  RELEASE(browser);
}

static int CEF_CALLBACK display_on_cursor_change(
    cef_display_handler_t* self, cef_browser_t* browser,
    cef_cursor_handle_t cursor, cef_cursor_type_t type,
    const cef_cursor_info_t* custom) {
  (void)cursor;
  (void)custom;
  ShellBrowser* b = OWNER(self, display);
  if (b->cbs.cursor) b->cbs.cursor(b->cbs.context, (int)type);
  RELEASE(browser);
  return 1;  // handled: there is no native window for CEF to set it on
}

// --- load handler ----------------------------------------------------------

static void CEF_CALLBACK load_on_loading_state_change(cef_load_handler_t* self,
                                                      cef_browser_t* browser,
                                                      int loading, int back,
                                                      int forward) {
  ShellBrowser* b = OWNER(self, load);
  if (b->cbs.loading) b->cbs.loading(b->cbs.context, loading, back, forward);
  RELEASE(browser);
}

// --- life span handler -----------------------------------------------------

static int CEF_CALLBACK life_on_before_popup(
    cef_life_span_handler_t* self, cef_browser_t* browser, cef_frame_t* frame,
    int popup_id, const cef_string_t* target_url,
    const cef_string_t* target_frame_name,
    cef_window_open_disposition_t disposition, int user_gesture,
    const cef_popup_features_t* features, cef_window_info_t* window_info,
    cef_client_t** client, cef_browser_settings_t* settings,
    cef_dictionary_value_t** extra_info, int* no_js_access) {
  (void)popup_id;
  (void)target_frame_name;
  (void)user_gesture;
  (void)features;
  (void)window_info;
  (void)client;
  (void)settings;
  (void)extra_info;
  (void)no_js_access;
  ShellBrowser* b = OWNER(self, life);
  if (b->cbs.open) {
    char* url = str_dup(target_url);
    int fg = disposition != CEF_WOD_NEW_BACKGROUND_TAB;
    b->cbs.open(b->cbs.context, url, fg);
    free(url);
  }
  RELEASE(frame);
  RELEASE(browser);
  return 1;  // Search opens it as a tab of its own; CEF makes no window
}

static void CEF_CALLBACK life_on_after_created(cef_life_span_handler_t* self,
                                               cef_browser_t* browser) {
  ShellBrowser* b = OWNER(self, life);
  b->browser = browser;  // keep the reference we were given
  browser_retain(b);     // held until on_before_close
  if (b->cbs.created) b->cbs.created(b->cbs.context);
  if (b->pending_url) {
    char* url = b->pending_url;
    b->pending_url = NULL;
    shell_browser_load(b, url);
    free(url);
  }
}

static void CEF_CALLBACK life_on_before_close(cef_life_span_handler_t* self,
                                              cef_browser_t* browser) {
  ShellBrowser* b = OWNER(self, life);
  RELEASE(browser);
  if (b->browser) {
    cef_browser_t* kept = b->browser;
    b->browser = NULL;
    RELEASE(kept);
  }
  if (b->cbs.closed) b->cbs.closed(b->cbs.context);
  memset(&b->cbs, 0, sizeof b->cbs);
  browser_drop(b);
}

// --- client ----------------------------------------------------------------

#define GETTER(name, field, type)                                     \
  static type* CEF_CALLBACK client_get_##name(cef_client_t* self) {   \
    ShellBrowser* b = OWNER(self, client);                            \
    b->field.base.add_ref(&b->field.base);                            \
    return &b->field;                                                 \
  }

GETTER(render_handler, render, cef_render_handler_t)
GETTER(display_handler, display, cef_display_handler_t)
GETTER(load_handler, load, cef_load_handler_t)
GETTER(life_span_handler, life, cef_life_span_handler_t)

static cef_request_handler_t* CEF_CALLBACK client_get_request_handler(cef_client_t* self) {
  (void)self;
  return ext_request_handler();
}

static int CEF_CALLBACK client_on_process_message_received(
    cef_client_t* self, cef_browser_t* browser, cef_frame_t* frame,
    cef_process_id_t source, cef_process_message_t* message) {
  ShellBrowser* b = OWNER(self, client);
  int handled = 0;
  char* name = str_take(message->get_name(message));
  // The browser process decides who may speak, not the renderer: only a
  // browser Search made trusted gets its messages through.
  if (source == PID_RENDERER && b->trusted && strcmp(name, "search.post") == 0 &&
      b->cbs.message) {
    cef_list_value_t* args = message->get_argument_list(message);
    if (args && args->get_size(args) >= 2) {
      char* what = str_take(args->get_string(args, 0));
      char* json = str_take(args->get_string(args, 1));
      b->cbs.message(b->cbs.context, what, json);
      free(what);
      free(json);
    }
    RELEASE(args);
    handled = 1;
  } else if (source == PID_RENDERER && strncmp(name, "ext.", 4) == 0) {
    handled = ext_browser_message(b, frame, message);
  }
  free(name);
  RELEASE(message);
  RELEASE(frame);
  RELEASE(browser);
  return handled;
}

// ---------------------------------------------------------------------------
// The renderer side: `window.search.post(name, json)` for trusted browsers.
// Runs in CEF's renderer processes, which run this same executable.

static GHashTable* trusted_browsers;  // renderer process: browser id -> 1

static cef_v8_handler_t post_handler;

static int CEF_CALLBACK post_execute(cef_v8_handler_t* self,
                                     const cef_string_t* name,
                                     cef_v8_value_t* object, size_t argc,
                                     cef_v8_value_t* const* argv,
                                     cef_v8_value_t** retval,
                                     cef_string_t* exception) {
  (void)self;
  (void)name;
  RELEASE(object);
  if (argc < 1 || !argv[0]->is_string(argv[0])) {
    str_set(exception, "search.post(name, json)");
    for (size_t i = 0; i < argc; i++) RELEASE(argv[i]);
    return 1;
  }
  cef_v8_context_t* ctx = cef_v8_context_get_current_context();
  cef_frame_t* frame = ctx ? ctx->get_frame(ctx) : NULL;
  if (frame) {
    cef_string_t msg_name = {0};
    str_set(&msg_name, "search.post");
    cef_process_message_t* msg = cef_process_message_create(&msg_name);
    cef_string_clear(&msg_name);
    cef_list_value_t* args = msg->get_argument_list(msg);
    cef_string_userfree_t what = argv[0]->get_string_value(argv[0]);
    args->set_string(args, 0, what);
    if (what) cef_string_userfree_free(what);
    if (argc >= 2 && argv[1]->is_string(argv[1])) {
      cef_string_userfree_t json = argv[1]->get_string_value(argv[1]);
      args->set_string(args, 1, json);
      if (json) cef_string_userfree_free(json);
    } else {
      cef_string_t empty = {0};
      str_set(&empty, "null");
      args->set_string(args, 1, &empty);
      cef_string_clear(&empty);
    }
    RELEASE(args);
    frame->send_process_message(frame, PID_BROWSER, msg);  // takes msg
    RELEASE(frame);
  }
  RELEASE(ctx);
  for (size_t i = 0; i < argc; i++) RELEASE(argv[i]);
  *retval = cef_v8_value_create_undefined();
  return 1;
}

static void CEF_CALLBACK rph_on_browser_created(
    cef_render_process_handler_t* self, cef_browser_t* browser,
    cef_dictionary_value_t* extra) {
  (void)self;
  if (extra) {
    cef_string_t key = {0};
    str_set(&key, "trusted");
    if (extra->get_bool(extra, &key)) {
      if (!trusted_browsers) trusted_browsers = g_hash_table_new(NULL, NULL);
      g_hash_table_insert(trusted_browsers,
                          GINT_TO_POINTER(browser->get_identifier(browser)),
                          GINT_TO_POINTER(1));
    }
    cef_string_clear(&key);
  }
  ext_renderer_browser_created(browser, extra);
  RELEASE(extra);
  RELEASE(browser);
}

static void CEF_CALLBACK rph_on_browser_destroyed(
    cef_render_process_handler_t* self, cef_browser_t* browser) {
  (void)self;
  if (trusted_browsers)
    g_hash_table_remove(trusted_browsers,
                        GINT_TO_POINTER(browser->get_identifier(browser)));
  ext_renderer_browser_destroyed(browser);
  RELEASE(browser);
}

static void CEF_CALLBACK rph_on_context_created(
    cef_render_process_handler_t* self, cef_browser_t* browser,
    cef_frame_t* frame, cef_v8_context_t* context) {
  (void)self;
  int trusted = trusted_browsers &&
                g_hash_table_contains(
                    trusted_browsers,
                    GINT_TO_POINTER(browser->get_identifier(browser)));
  if (trusted && frame->is_main(frame)) {
    cef_v8_value_t* global = context->get_global(context);
    cef_v8_value_t* search = cef_v8_value_create_object(NULL, NULL);
    cef_string_t post = {0}, key = {0};
    str_set(&post, "post");
    str_set(&key, "search");
    post_handler.base.add_ref(&post_handler.base);
    cef_v8_value_t* fn = cef_v8_value_create_function(&post, &post_handler);
    search->set_value_bykey(search, &post, fn, V8_PROPERTY_ATTRIBUTE_READONLY);
    global->set_value_bykey(global, &key, search, V8_PROPERTY_ATTRIBUTE_READONLY);
    cef_string_clear(&post);
    cef_string_clear(&key);
    RELEASE(global);
  }
  ext_renderer_context_created(browser, frame, context);
  RELEASE(context);
  RELEASE(frame);
  RELEASE(browser);
}

static void CEF_CALLBACK rph_on_context_released(
    cef_render_process_handler_t* self, cef_browser_t* browser,
    cef_frame_t* frame, cef_v8_context_t* context) {
  (void)self;
  ext_renderer_context_released(browser, frame, context);
  RELEASE(context);
  RELEASE(frame);
  RELEASE(browser);
}

static int CEF_CALLBACK rph_on_process_message_received(
    cef_render_process_handler_t* self, cef_browser_t* browser,
    cef_frame_t* frame, cef_process_id_t source, cef_process_message_t* message) {
  (void)self;
  int handled = source == PID_BROWSER && ext_renderer_message(browser, frame, message);
  RELEASE(message);
  RELEASE(frame);
  RELEASE(browser);
  return handled;
}

// ---------------------------------------------------------------------------
// The app

static cef_app_t app;
static cef_browser_process_handler_t bph;
static cef_render_process_handler_t rph;
static int use_gpu;
static int default_frame_rate = 60;

static void CEF_CALLBACK app_on_before_command_line_processing(
    cef_app_t* self, const cef_string_t* process_type,
    cef_command_line_t* cl) {
  (void)self;
  // Only the browser process: the switches reach the helpers from it.
  if (process_type && process_type->length == 0) {
    cef_string_t sw = {0};
    // 0: software. 1: GPU, frames shared as dmabufs. 2: GPU, frames read back.
    if (use_gpu == 0) {
      str_set(&sw, "disable-gpu");
      cl->append_switch(cl, &sw);
      str_set(&sw, "disable-gpu-compositing");
      cl->append_switch(cl, &sw);
    }
    // No Google services: no sign-in, no sync, no field trials fetched.
    str_set(&sw, "disable-component-update");
    cl->append_switch(cl, &sw);
    str_set(&sw, "disable-background-networking");
    cl->append_switch(cl, &sw);
    cef_string_clear(&sw);
  }
  RELEASE(cl);
}

static void CEF_CALLBACK app_on_register_custom_schemes(
    cef_app_t* self, cef_scheme_registrar_t* registrar) {
  (void)self;
  ext_register_schemes(registrar);  // scoped, not counted: nothing to release
}

static cef_browser_process_handler_t* CEF_CALLBACK
app_get_browser_process_handler(cef_app_t* self) {
  (void)self;
  return &bph;
}

static cef_render_process_handler_t* CEF_CALLBACK
app_get_render_process_handler(cef_app_t* self) {
  (void)self;
  return &rph;
}

// CEF's message loop, run from GLib's. CEF says when it next wants a turn
// (from any thread); a slow timer covers anything it doesn't announce.
static gboolean pump(gpointer data) {
  (void)data;
  cef_do_message_loop_work();
  return G_SOURCE_REMOVE;
}

static gboolean pump_tick(gpointer data) {
  (void)data;
  cef_do_message_loop_work();
  return G_SOURCE_CONTINUE;
}

static void CEF_CALLBACK bph_on_schedule_message_pump_work(
    cef_browser_process_handler_t* self, int64_t delay_ms) {
  (void)self;
  if (delay_ms <= 0)
    g_idle_add_full(G_PRIORITY_DEFAULT, pump, NULL, NULL);
  else
    g_timeout_add_full(G_PRIORITY_DEFAULT, (guint)delay_ms, pump, NULL, NULL);
}

static void app_setup(void) {
  static int done;
  if (done) return;
  done = 1;
  forever(&app.base, sizeof app);
  app.on_before_command_line_processing = app_on_before_command_line_processing;
  app.get_browser_process_handler = app_get_browser_process_handler;
  app.get_render_process_handler = app_get_render_process_handler;
  app.on_register_custom_schemes = app_on_register_custom_schemes;
  forever(&bph.base, sizeof bph);
  bph.on_schedule_message_pump_work = bph_on_schedule_message_pump_work;
  forever(&rph.base, sizeof rph);
  rph.on_browser_created = rph_on_browser_created;
  rph.on_browser_destroyed = rph_on_browser_destroyed;
  rph.on_context_created = rph_on_context_created;
  rph.on_context_released = rph_on_context_released;
  rph.on_process_message_received = rph_on_process_message_received;
  forever(&post_handler.base, sizeof post_handler);
  post_handler.execute = post_execute;
}

int shell_cef_execute(int argc, char** argv) {
  cef_api_hash(CEF_API_VERSION, 0);
  app_setup();
  cef_main_args_t args = {argc, argv};
  return cef_execute_process(&args, &app, NULL);
}

// Chromium's own GLib work source, which libcef attaches to the default
// main context (an unnamed idle source at G_PRIORITY_DEFAULT_IDLE) whether
// or not anything is for it to do. With our external pump driving CEF, it
// has nothing to run, but reports itself ready every time round, so the main
// loop never sleeps: it polls with a zero timeout ~130,000 times a second
// and one core sits at 100% doing it, drawing or not. CEF's work is pumped
// by on_schedule_message_pump_work and a 30 Hz tick instead.
static void drop_chromium_glib_source(void) {
  if (g_getenv("SEARCH_KEEP_GLIB_SOURCE")) return;
  GMainContext* ctx = g_main_context_default();
  for (guint id = 1; id < 400; id++) {
    GSource* src = g_main_context_find_source_by_id(ctx, id);
    if (src && !g_source_is_destroyed(src) && !g_source_get_name(src) &&
        g_source_get_priority(src) == G_PRIORITY_DEFAULT_IDLE) {
      g_source_destroy(src);
    }
  }
}

int shell_cef_initialize(int argc, char** argv, const char* resources,
                         const char* locales, const char* cache, int gpu) {
  use_gpu = gpu;
  cef_main_args_t args = {argc, argv};
  cef_settings_t s;
  memset(&s, 0, sizeof s);
  s.size = sizeof s;
  s.no_sandbox = 1;
  s.external_message_pump = 1;
  s.windowless_rendering_enabled = 1;
  s.persist_session_cookies = 1;
  s.log_severity = LOGSEVERITY_WARNING;
  char exe[4096];
  ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
  if (n > 0) {
    exe[n] = 0;
    str_set(&s.browser_subprocess_path, exe);
  }
  str_set(&s.resources_dir_path, resources);
  str_set(&s.locales_dir_path, locales);
  str_set(&s.root_cache_path, cache);
  char* profile = g_build_filename(cache, "Default", NULL);
  str_set(&s.cache_path, profile);
  g_free(profile);
  int ok = cef_initialize(&args, &s, &app, NULL);
  cef_string_clear(&s.browser_subprocess_path);
  cef_string_clear(&s.resources_dir_path);
  cef_string_clear(&s.locales_dir_path);
  cef_string_clear(&s.root_cache_path);
  cef_string_clear(&s.cache_path);
  if (ok) {
    g_timeout_add(1000 / 30, pump_tick, NULL);
    drop_chromium_glib_source();
  }
  return ok;
}

void shell_cef_shutdown(void) { cef_shutdown(); }

// ---------------------------------------------------------------------------
// Browsers

ShellBrowser* shell_browser_new(const char* url, ShellBrowserCallbacks cbs,
                                int transparent, int trusted,
                                int private_session) {
  return shell_browser_create(url, cbs, transparent, trusted, private_session, NULL);
}

ShellBrowser* shell_browser_create(const char* url, ShellBrowserCallbacks cbs,
                                   int transparent, int trusted,
                                   int private_session,
                                   cef_dictionary_value_t* extra_given) {
  ShellBrowser* b = calloc(1, sizeof *b);
  atomic_init(&b->refs, 1);  // Swift's, given up by shell_browser_close
  b->cbs = cbs;
  b->transparent = transparent;
  b->trusted = trusted;
  b->private_session = private_session;

  client_base(b);
  b->client.get_render_handler = client_get_render_handler;
  b->client.get_display_handler = client_get_display_handler;
  b->client.get_load_handler = client_get_load_handler;
  b->client.get_life_span_handler = client_get_life_span_handler;
  b->client.on_process_message_received = client_on_process_message_received;
  b->client.get_request_handler = client_get_request_handler;
  render_base(b);
  b->render.get_view_rect = render_get_view_rect;
  b->render.get_screen_info = render_get_screen_info;
  b->render.get_screen_point = render_get_screen_point;
  b->render.on_popup_show = render_on_popup_show;
  b->render.on_popup_size = render_on_popup_size;
  b->render.on_paint = render_on_paint;
  if (use_gpu) b->render.on_accelerated_paint = render_on_accelerated_paint;
  display_base(b);
  b->display.on_address_change = display_on_address_change;
  b->display.on_title_change = display_on_title_change;
  b->display.on_cursor_change = display_on_cursor_change;
  load_base(b);
  b->load.on_loading_state_change = load_on_loading_state_change;
  life_base(b);
  b->life.on_before_popup = life_on_before_popup;
  b->life.on_after_created = life_on_after_created;
  b->life.on_before_close = life_on_before_close;

  cef_window_info_t wi;
  memset(&wi, 0, sizeof wi);
  wi.size = sizeof wi;
  wi.windowless_rendering_enabled = 1;
  wi.shared_texture_enabled = (use_gpu == 1);  // 2: GPU renders, frames read back
  wi.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

  cef_browser_settings_t bs;
  memset(&bs, 0, sizeof bs);
  bs.size = sizeof bs;
  bs.windowless_frame_rate = default_frame_rate;
  // Clear for Search's own interface, which draws over the glass; white
  // under ordinary pages, as every browser has it.
  bs.background_color = transparent ? 0x00000000 : 0xFFFFFFFF;

  cef_dictionary_value_t* extra = extra_given ? extra_given : cef_dictionary_value_create();
  cef_string_t key = {0};
  str_set(&key, "trusted");
  extra->set_bool(extra, &key, trusted);
  cef_string_clear(&key);

  cef_request_context_t* ctx = NULL;
  if (private_session) {
    cef_request_context_settings_t rs;
    memset(&rs, 0, sizeof rs);
    rs.size = sizeof rs;  // no cache_path: in memory only
    ctx = cef_request_context_create_context(&rs, NULL);
  }

  cef_string_t u = {0};
  str_set(&u, url);
  b->client.base.add_ref(&b->client.base);  // CEF's reference to the client
  cef_browser_host_create_browser(&wi, &b->client, &u, &bs, extra, ctx);
  cef_string_clear(&u);
  return b;
}

static cef_browser_host_t* host_of(ShellBrowser* b) {
  return b->browser ? b->browser->get_host(b->browser) : NULL;
}

#define WITH_HOST(b, ...)                  \
  do {                                     \
    cef_browser_host_t* host = host_of(b); \
    if (host) {                            \
      __VA_ARGS__;                         \
      RELEASE(host);                       \
    }                                      \
  } while (0)

void shell_browser_close(ShellBrowser* b) {
  if (!b || b->swift_released) return;
  b->swift_released = 1;
  memset(&b->cbs, 0, sizeof b->cbs);
  WITH_HOST(b, host->close_browser(host, 1));
  browser_drop(b);
}

void shell_browser_load(ShellBrowser* b, const char* url) {
  if (!b->browser) {
    free(b->pending_url);
    b->pending_url = strdup(url);
    return;
  }
  cef_frame_t* f = b->browser->get_main_frame(b->browser);
  if (f) {
    cef_string_t u = {0};
    str_set(&u, url);
    f->load_url(f, &u);
    cef_string_clear(&u);
    RELEASE(f);
  }
}

void shell_browser_back(ShellBrowser* b) {
  if (b->browser) b->browser->go_back(b->browser);
}
void shell_browser_forward(ShellBrowser* b) {
  if (b->browser) b->browser->go_forward(b->browser);
}
void shell_browser_reload(ShellBrowser* b) {
  if (b->browser) b->browser->reload(b->browser);
}
void shell_browser_stop(ShellBrowser* b) {
  if (b->browser) b->browser->stop_load(b->browser);
}

void shell_browser_run_js(ShellBrowser* b, const char* script) {
  if (!b->browser) return;
  cef_frame_t* f = b->browser->get_main_frame(b->browser);
  if (f) {
    cef_string_t s = {0}, empty = {0};
    str_set(&s, script);
    f->execute_java_script(f, &s, &empty, 0);
    cef_string_clear(&s);
    RELEASE(f);
  }
}

void shell_browser_resized(ShellBrowser* b) {
  WITH_HOST(b, {
    host->notify_screen_info_changed(host);
    host->was_resized(host);
  });
}
void shell_browser_hidden(ShellBrowser* b, int hidden) {
  WITH_HOST(b, host->was_hidden(host, hidden));
}
void shell_browser_focus(ShellBrowser* b, int focused) {
  WITH_HOST(b, host->set_focus(host, focused));
}
void shell_browser_zoom(ShellBrowser* b, double level) {
  WITH_HOST(b, host->set_zoom_level(host, level));
}

void shell_browser_frame_rate(ShellBrowser* b, int fps) {
  WITH_HOST(b, host->set_windowless_frame_rate(host, fps));
}

void shell_set_default_frame_rate(int fps) {
  if (fps >= 1 && fps <= 240) default_frame_rate = fps;
}

void shell_browser_devtools(ShellBrowser* b) {
  WITH_HOST(b, {
    cef_window_info_t wi;
    memset(&wi, 0, sizeof wi);
    wi.size = sizeof wi;
    wi.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    cef_browser_settings_t bs;
    memset(&bs, 0, sizeof bs);
    bs.size = sizeof bs;
    cef_point_t at = {0, 0};
    host->show_dev_tools(host, &wi, NULL, &bs, &at);
  });
}

void shell_browser_find(ShellBrowser* b, const char* text, int forward,
                        int find_next) {
  WITH_HOST(b, {
    cef_string_t s = {0};
    str_set(&s, text);
    host->find(host, &s, forward, 0, find_next);
    cef_string_clear(&s);
  });
}
void shell_browser_find_stop(ShellBrowser* b) {
  WITH_HOST(b, host->stop_finding(host, 1));
}

void shell_browser_mouse_move(ShellBrowser* b, int x, int y, uint32_t mods,
                              int leave) {
  cef_mouse_event_t e = {x, y, mods};
  WITH_HOST(b, host->send_mouse_move_event(host, &e, leave));
}

void shell_browser_mouse_button(ShellBrowser* b, int x, int y, uint32_t mods,
                                int button, int up, int clicks) {
  cef_mouse_event_t e = {x, y, mods};
  WITH_HOST(b, host->send_mouse_click_event(host, &e,
                                            (cef_mouse_button_type_t)button,
                                            up, clicks));
}

void shell_browser_mouse_wheel(ShellBrowser* b, int x, int y, uint32_t mods,
                               int dx, int dy) {
  cef_mouse_event_t e = {x, y, mods};
  WITH_HOST(b, host->send_mouse_wheel_event(host, &e, dx, dy));
}

void shell_browser_key(ShellBrowser* b, int type, uint32_t mods,
                       int windows_key_code, int native_key_code,
                       uint16_t character, uint16_t unmodified) {
  cef_key_event_t e;
  memset(&e, 0, sizeof e);
  e.size = sizeof e;
  e.type = (cef_key_event_type_t)type;
  e.modifiers = mods;
  e.windows_key_code = windows_key_code;
  e.native_key_code = native_key_code;
  e.character = character;
  e.unmodified_character = unmodified;
  WITH_HOST(b, host->send_key_event(host, &e));
}

void shell_browser_ime_set(ShellBrowser* b, const char* text, int cursor) {
  WITH_HOST(b, {
    cef_string_t s = {0};
    str_set(&s, text);
    cef_range_t none = {UINT32_MAX, UINT32_MAX};
    cef_range_t sel = {(uint32_t)cursor, (uint32_t)cursor};
    cef_composition_underline_t line;
    memset(&line, 0, sizeof line);
    line.size = sizeof line;
    line.range = (cef_range_t){0, (uint32_t)s.length};
    line.color = 0xFF000000;
    line.background_color = 0;
    line.thick = 0;
    host->ime_set_composition(host, &s, 1, &line, &none, &sel);
    cef_string_clear(&s);
  });
}

void shell_browser_ime_commit(ShellBrowser* b, const char* text) {
  WITH_HOST(b, {
    cef_string_t s = {0};
    str_set(&s, text);
    cef_range_t none = {UINT32_MAX, UINT32_MAX};
    host->ime_commit_text(host, &s, &none, 0);
    cef_string_clear(&s);
  });
}

void shell_browser_ime_cancel(ShellBrowser* b) {
  WITH_HOST(b, host->ime_cancel_composition(host));
}
