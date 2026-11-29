// See ext_shim.h. Two halves, in two kinds of process:
//
// The browser process serves chrome-extension:// from Search's files, puts
// every request through Search's filter, and passes messages between the
// renderers and Search.
//
// A renderer runs the loader (UI/ext/loader.js) in every new page context
// of a browser made with shell_browser_new_with_ext. The loader gets a
// native object as an argument, never as a global: post() sends to Search,
// read() reads a file under the extensions folder (content scripts, the
// chrome.* runtime), and listen() takes the function Search's messages are
// delivered to. A page's own scripts can't reach any of it.

#include <glib.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>

#include "shell_internal.h"
#include "include/capi/cef_frame_capi.h"
#include "include/capi/cef_process_message_capi.h"
#include "include/capi/cef_request_capi.h"
#include "include/capi/cef_resource_handler_capi.h"
#include "include/capi/cef_resource_request_handler_capi.h"
#include "include/capi/cef_response_capi.h"
#include "include/capi/cef_v8_capi.h"
#include "include/internal/cef_string_list.h"

#define EXT_LOG(...) \
  do { if (getenv("SEARCH_DEBUG_EXT")) { fprintf(stderr, "[ext-renderer] " __VA_ARGS__); fputc('\n', stderr); } } while (0)

// ===========================================================================
// Browser process

static ShellServeFn serve_fn;
static void* serve_ctx;
static ShellRequestFilterFn filter_fn;
static void* filter_ctx;

void shell_ext_set_server(ShellServeFn serve, void* context) {
  serve_fn = serve;
  serve_ctx = context;
}

void shell_ext_set_request_filter(ShellRequestFilterFn filter, void* context) {
  filter_fn = filter;
  filter_ctx = context;
}

void ext_register_schemes(cef_scheme_registrar_t* registrar) {
  cef_string_t name = {0};
  str_set(&name, SHELL_EXT_SCHEME);
  registrar->add_custom_scheme(
      registrar, &name,
      CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
          CEF_SCHEME_OPTION_CORS_ENABLED | CEF_SCHEME_OPTION_FETCH_ENABLED);
  cef_string_clear(&name);
}

// --- one file served -------------------------------------------------------

typedef struct {
  cef_resource_handler_t handler;
  atomic_int refs;
  ShellResponse response;
  size_t offset;
} FileHandler;

#define FILE_OF(self) ((FileHandler*)(self))

static void CEF_CALLBACK fh_add(cef_base_ref_counted_t* self) {
  atomic_fetch_add(&FILE_OF(self)->refs, 1);
}
static int CEF_CALLBACK fh_release(cef_base_ref_counted_t* self) {
  FileHandler* f = FILE_OF(self);
  if (atomic_fetch_sub(&f->refs, 1) == 1) {
    free(f->response.data);
    free(f);
    return 1;
  }
  return 0;
}
static int CEF_CALLBACK fh_one(cef_base_ref_counted_t* self) {
  return atomic_load(&FILE_OF(self)->refs) == 1;
}
static int CEF_CALLBACK fh_some(cef_base_ref_counted_t* self) {
  return atomic_load(&FILE_OF(self)->refs) >= 1;
}

static int CEF_CALLBACK fh_open(cef_resource_handler_t* self, cef_request_t* request,
                                int* handle_request, cef_callback_t* callback) {
  FileHandler* f = FILE_OF(self);
  char* url = str_take(request->get_url(request));
  if (serve_fn) serve_fn(serve_ctx, url, &f->response);
  free(url);
  *handle_request = 1;
  RELEASE(request);
  RELEASE(callback);
  return 1;
}

static void CEF_CALLBACK fh_headers(cef_resource_handler_t* self, cef_response_t* response,
                                    int64_t* length, cef_string_t* redirect) {
  (void)redirect;
  FileHandler* f = FILE_OF(self);
  int status = f->response.status ? f->response.status : 404;
  response->set_status(response, status);
  cef_string_t s = {0};
  str_set(&s, f->response.mime[0] ? f->response.mime : "text/plain");
  response->set_mime_type(response, &s);
  // Pages fetch an extension's web-accessible resources across origins;
  // Search's server already refuses what isn't web-accessible.
  cef_string_t name = {0}, value = {0};
  str_set(&name, "Access-Control-Allow-Origin");
  str_set(&value, "*");
  response->set_header_by_name(response, &name, &value, 1);
  cef_string_clear(&name);
  cef_string_clear(&value);
  cef_string_clear(&s);
  *length = (int64_t)f->response.length;
  RELEASE(response);
}

static int CEF_CALLBACK fh_read(cef_resource_handler_t* self, void* out, int want,
                                int* got, cef_resource_read_callback_t* callback) {
  FileHandler* f = FILE_OF(self);
  size_t left = f->response.length - f->offset;
  size_t n = left < (size_t)want ? left : (size_t)want;
  if (n > 0) memcpy(out, (char*)f->response.data + f->offset, n);
  f->offset += n;
  *got = (int)n;
  RELEASE(callback);
  return n > 0;
}

static int CEF_CALLBACK fh_skip(cef_resource_handler_t* self, int64_t want, int64_t* skipped,
                                cef_resource_skip_callback_t* callback) {
  FileHandler* f = FILE_OF(self);
  size_t left = f->response.length - f->offset;
  size_t n = (size_t)want < left ? (size_t)want : left;
  f->offset += n;
  *skipped = (int64_t)n;
  RELEASE(callback);
  return 1;
}

static void CEF_CALLBACK fh_cancel(cef_resource_handler_t* self) { (void)self; }

static cef_resource_handler_t* CEF_CALLBACK factory_create(
    cef_scheme_handler_factory_t* self, cef_browser_t* browser, cef_frame_t* frame,
    const cef_string_t* scheme, cef_request_t* request) {
  (void)self;
  (void)scheme;
  FileHandler* f = calloc(1, sizeof *f);
  f->handler.base.size = sizeof(cef_resource_handler_t);
  f->handler.base.add_ref = fh_add;
  f->handler.base.release = fh_release;
  f->handler.base.has_one_ref = fh_one;
  f->handler.base.has_at_least_one_ref = fh_some;
  atomic_init(&f->refs, 1);  // the one we hand to CEF
  f->handler.open = fh_open;
  f->handler.get_response_headers = fh_headers;
  f->handler.read = fh_read;
  f->handler.skip = fh_skip;
  f->handler.cancel = fh_cancel;
  RELEASE(browser);
  RELEASE(frame);
  RELEASE(request);
  return &f->handler;
}

static cef_scheme_handler_factory_t factory;

void shell_ext_start(void) {
  forever(&factory.base, sizeof factory);
  factory.create = factory_create;
  cef_string_t name = {0};
  str_set(&name, SHELL_EXT_SCHEME);
  cef_register_scheme_handler_factory(&name, NULL, &factory);
  cef_string_clear(&name);
}

// --- every request ---------------------------------------------------------

static cef_request_handler_t request_handler;
static cef_resource_request_handler_t resource_request_handler;

static cef_return_value_t CEF_CALLBACK rrh_before_load(
    cef_resource_request_handler_t* self, cef_browser_t* browser, cef_frame_t* frame,
    cef_request_t* request, cef_callback_t* callback) {
  (void)self;
  cef_return_value_t rv = RV_CONTINUE;
  if (filter_fn) {
    char* url = str_take(request->get_url(request));
    char* initiator = frame ? str_take(frame->get_url(frame)) : str_take(request->get_referrer_url(request));
    int type = (int)request->get_resource_type(request);
    int id = browser ? browser->get_identifier(browser) : -1;
    char redirect[4096] = {0};
    int decision = filter_fn(filter_ctx, id, url, initiator, type,
                             type == RT_MAIN_FRAME || type == RT_SUB_FRAME,
                             redirect, sizeof redirect);
    if (decision == 1) {
      rv = RV_CANCEL;
    } else if (decision == 2 && redirect[0]) {
      cef_string_t to = {0};
      str_set(&to, redirect);
      request->set_url(request, &to);
      cef_string_clear(&to);
    }
    free(url);
    free(initiator);
  }
  RELEASE(browser);
  RELEASE(frame);
  RELEASE(request);
  RELEASE(callback);
  return rv;
}

static cef_resource_request_handler_t* CEF_CALLBACK rh_get_resource_request_handler(
    cef_request_handler_t* self, cef_browser_t* browser, cef_frame_t* frame,
    cef_request_t* request, int is_navigation, int is_download,
    const cef_string_t* initiator, int* disable_default) {
  (void)self;
  (void)is_navigation;
  (void)is_download;
  (void)initiator;
  (void)disable_default;
  RELEASE(browser);
  RELEASE(frame);
  RELEASE(request);
  return filter_fn ? &resource_request_handler : NULL;
}

cef_request_handler_t* ext_request_handler(void) {
  static int ready;
  if (!ready) {
    ready = 1;
    forever(&request_handler.base, sizeof request_handler);
    request_handler.get_resource_request_handler = rh_get_resource_request_handler;
    forever(&resource_request_handler.base, sizeof resource_request_handler);
    resource_request_handler.on_before_resource_load = rrh_before_load;
  }
  return &request_handler;
}

// --- messages --------------------------------------------------------------

void shell_browser_set_ext_listener(ShellBrowser* b, ShellExtMessageFn fn, void* context) {
  b->ext_listener = fn;
  b->ext_context = context;
}

int ext_browser_message(ShellBrowser* b, cef_frame_t* frame, cef_process_message_t* message) {
  char* name = str_take(message->get_name(message));
  int handled = 0;
  if (strcmp(name, "ext.post") == 0 && frame && b->ext_listener) {
    cef_list_value_t* args = message->get_argument_list(message);
    char* json = str_take(args->get_string(args, 0));
    char* id = str_take(frame->get_identifier(frame));
    char* url = str_take(frame->get_url(frame));
    b->ext_listener(b->ext_context, json, id, url, frame->is_main(frame));
    free(json);
    free(id);
    free(url);
    RELEASE(args);
    handled = 1;
  }
  free(name);
  return handled;
}

static void send_to_frame(cef_frame_t* frame, const char* name, const char* json) {
  cef_string_t n = {0}, v = {0};
  str_set(&n, name);
  str_set(&v, json);
  cef_process_message_t* msg = cef_process_message_create(&n);
  cef_list_value_t* args = msg->get_argument_list(msg);
  args->set_string(args, 0, &v);
  RELEASE(args);
  frame->send_process_message(frame, PID_RENDERER, msg);  // takes msg
  cef_string_clear(&n);
  cef_string_clear(&v);
}

void shell_browser_ext_deliver(ShellBrowser* b, const char* frame_id, const char* json) {
  cef_browser_t* br = b->browser;
  if (!br) return;
  if (frame_id && strcmp(frame_id, "*") == 0) {
    cef_string_list_t ids = cef_string_list_alloc();
    br->get_frame_identifiers(br, ids);
    size_t n = cef_string_list_size(ids);
    for (size_t i = 0; i < n; i++) {
      cef_string_t id = {0};
      if (!cef_string_list_value(ids, i, &id)) continue;
      cef_frame_t* f = br->get_frame_by_identifier(br, &id);
      if (f) {
        send_to_frame(f, "ext.deliver", json);
        RELEASE(f);
      }
      cef_string_clear(&id);
    }
    cef_string_list_free(ids);
    return;
  }
  cef_frame_t* f = NULL;
  if (frame_id && *frame_id) {
    cef_string_t id = {0};
    str_set(&id, frame_id);
    f = br->get_frame_by_identifier(br, &id);
    cef_string_clear(&id);
  } else {
    f = br->get_main_frame(br);
  }
  EXT_LOG("deliver to browser %d frame %s: %s", br->get_identifier(br), frame_id ? frame_id : "(main)",
          f ? "sent" : "no such frame");
  if (f) {
    send_to_frame(f, "ext.deliver", json);
    RELEASE(f);
  }
}

int shell_browser_id(ShellBrowser* b) {
  return b->browser ? b->browser->get_identifier(b->browser) : -1;
}

static void dict_set(cef_dictionary_value_t* d, const char* key, const char* value) {
  cef_string_t k = {0}, v = {0};
  str_set(&k, key);
  str_set(&v, value ? value : "");
  d->set_string(d, &k, &v);
  cef_string_clear(&k);
  cef_string_clear(&v);
}

ShellBrowser* shell_browser_new_with_ext(const char* url, ShellBrowserCallbacks cbs,
                                         int transparent, int private_session,
                                         const char* loader, const char* root,
                                         const char* config) {
  cef_dictionary_value_t* extra = cef_dictionary_value_create();
  dict_set(extra, "ext_loader", loader);
  dict_set(extra, "ext_root", root);
  dict_set(extra, "ext_config", config);
  return shell_browser_create(url, cbs, transparent, 0, private_session, extra);
}

void shell_browser_set_ext_config(ShellBrowser* b, const char* root, const char* config) {
  if (!b->browser) return;
  cef_frame_t* f = b->browser->get_main_frame(b->browser);
  if (!f) return;
  cef_string_t n = {0}, r = {0}, c = {0};
  str_set(&n, "ext.config");
  str_set(&r, root);
  str_set(&c, config);
  cef_process_message_t* msg = cef_process_message_create(&n);
  cef_list_value_t* args = msg->get_argument_list(msg);
  args->set_string(args, 0, &c);
  args->set_string(args, 1, &r);
  RELEASE(args);
  f->send_process_message(f, PID_RENDERER, msg);
  cef_string_clear(&n);
  cef_string_clear(&r);
  cef_string_clear(&c);
  RELEASE(f);
}

// ===========================================================================
// Renderer process

typedef struct {
  char* loader;
  char** roots;  // realpath'd; the loader reads under these and nowhere else
  char* config;
} BrowserExt;

typedef struct {
  cef_v8_context_t* context;
  cef_v8_value_t* fn;
} Listener;

static GHashTable* browsers;   // browser id -> BrowserExt*
static GHashTable* listeners;  // "browser/frame" -> Listener*
static GHashTable* sources;    // loader path -> its text

// One folder a line: Search's own runtime folder and each extension's.
static char** split_roots(const char* roots) {
  char** given = g_strsplit(roots ? roots : "", "\n", -1);
  GPtrArray* kept = g_ptr_array_new();
  for (char** r = given; *r; r++) {
    char real[PATH_MAX];
    if (**r && realpath(*r, real) && strcmp(real, "/") != 0) g_ptr_array_add(kept, g_strdup(real));
  }
  g_ptr_array_add(kept, NULL);
  g_strfreev(given);
  return (char**)g_ptr_array_free(kept, FALSE);
}

static void browser_ext_free(gpointer p) {
  BrowserExt* e = p;
  free(e->loader);
  g_strfreev(e->roots);
  free(e->config);
  free(e);
}

static void listener_free(gpointer p) {
  Listener* l = p;
  RELEASE(l->fn);
  RELEASE(l->context);
  free(l);
}

static char* dict_get(cef_dictionary_value_t* d, const char* key) {
  cef_string_t k = {0};
  str_set(&k, key);
  char* v = d->has_key(d, &k) ? str_take(d->get_string(d, &k)) : NULL;
  cef_string_clear(&k);
  return v;
}

void ext_renderer_browser_created(cef_browser_t* browser, cef_dictionary_value_t* extra) {
  if (!extra) return;
  char* loader = dict_get(extra, "ext_loader");
  if (!loader || !*loader) {
    free(loader);
    return;
  }
  BrowserExt* e = calloc(1, sizeof *e);
  e->loader = loader;
  char* roots = dict_get(extra, "ext_root");
  e->roots = split_roots(roots);
  free(roots);
  e->config = dict_get(extra, "ext_config");
  if (!browsers) browsers = g_hash_table_new_full(NULL, NULL, NULL, browser_ext_free);
  g_hash_table_replace(browsers, GINT_TO_POINTER(browser->get_identifier(browser)), e);
}

void ext_renderer_browser_destroyed(cef_browser_t* browser) {
  if (browsers) g_hash_table_remove(browsers, GINT_TO_POINTER(browser->get_identifier(browser)));
}

static char* listener_key(cef_browser_t* browser, cef_frame_t* frame) {
  char* id = str_take(frame->get_identifier(frame));
  char* key = g_strdup_printf("%d/%s", browser->get_identifier(browser), id);
  free(id);
  return key;
}

static BrowserExt* ext_of(cef_browser_t* browser) {
  return browsers ? g_hash_table_lookup(browsers, GINT_TO_POINTER(browser->get_identifier(browser)))
                  : NULL;
}

// --- the native object -----------------------------------------------------

static cef_v8_handler_t native_handler;

static cef_v8_value_t* v8_string(const char* utf8) {
  cef_string_t s = {0};
  str_set(&s, utf8);
  cef_v8_value_t* v = cef_v8_value_create_string(&s);
  cef_string_clear(&s);
  return v;
}

static char* v8_take_string(cef_v8_value_t* v) {
  return v && v->is_string(v) ? str_take(v->get_string_value(v)) : NULL;
}

// A file under the extensions folder, and nothing outside it.
static char* read_under_root(BrowserExt* e, const char* path) {
  char real[PATH_MAX];
  if (!realpath(path, real)) return NULL;
  int inside = 0;
  for (char** r = e->roots; r && *r && !inside; r++) {
    size_t n = strlen(*r);
    inside = strncmp(real, *r, n) == 0 && (real[n] == '/' || real[n] == 0);
  }
  if (!inside) return NULL;
  char* text = NULL;
  if (!g_file_get_contents(real, &text, NULL, NULL)) return NULL;
  return text;
}

static int CEF_CALLBACK native_execute(cef_v8_handler_t* self, const cef_string_t* name,
                                       cef_v8_value_t* object, size_t argc,
                                       cef_v8_value_t* const* argv, cef_v8_value_t** retval,
                                       cef_string_t* exception) {
  (void)self;
  char* fn = str_dup(name);
  cef_v8_context_t* ctx = cef_v8_context_get_current_context();
  cef_browser_t* browser = ctx ? ctx->get_browser(ctx) : NULL;
  cef_frame_t* frame = ctx ? ctx->get_frame(ctx) : NULL;
  BrowserExt* e = browser ? ext_of(browser) : NULL;

  if (!e || !frame) {
    str_set(exception, "extension context gone");
  } else if (strcmp(fn, "post") == 0) {
    char* json = argc >= 1 ? v8_take_string(argv[0]) : NULL;
    if (json) {
      cef_string_t n = {0}, v = {0};
      str_set(&n, "ext.post");
      str_set(&v, json);
      cef_process_message_t* msg = cef_process_message_create(&n);
      cef_list_value_t* args = msg->get_argument_list(msg);
      args->set_string(args, 0, &v);
      RELEASE(args);
      frame->send_process_message(frame, PID_BROWSER, msg);
      cef_string_clear(&n);
      cef_string_clear(&v);
      free(json);
    }
    *retval = cef_v8_value_create_undefined();
  } else if (strcmp(fn, "read") == 0) {
    char* path = argc >= 1 ? v8_take_string(argv[0]) : NULL;
    char* text = path ? read_under_root(e, path) : NULL;
    *retval = text ? v8_string(text) : cef_v8_value_create_null();
    g_free(text);
    free(path);
  } else if (strcmp(fn, "run") == 0) {
    // Compiled by the embedder, so the page's Content-Security-Policy
    // doesn't apply: content scripts run on pages that forbid eval, as
    // they do in Chrome's isolated worlds.
    char* code = argc >= 1 ? v8_take_string(argv[0]) : NULL;
    char* where = argc >= 2 ? v8_take_string(argv[1]) : NULL;
    if (code) {
      cef_string_t c = {0}, w = {0};
      str_set(&c, code);
      str_set(&w, where ? where : "search://extensions/script.js");
      cef_v8_value_t* result = NULL;
      cef_v8_exception_t* ex = NULL;
      ctx->eval(ctx, &c, &w, 1, &result, &ex);
      cef_string_clear(&c);
      cef_string_clear(&w);
      if (ex) {
        cef_string_userfree_t m = ex->get_message(ex);
        if (m) {
          cef_string_set(m->str, m->length, exception, 1);
          cef_string_userfree_free(m);
        }
        RELEASE(ex);
        RELEASE(result);
      } else {
        *retval = result ? result : cef_v8_value_create_undefined();
      }
    }
    free(code);
    free(where);
  } else if (strcmp(fn, "listen") == 0) {
    if (argc >= 1 && argv[0]->is_function(argv[0])) {
      if (!listeners) listeners = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, listener_free);
      Listener* l = calloc(1, sizeof *l);
      l->fn = argv[0];
      l->fn->base.add_ref(&l->fn->base);
      l->context = ctx;
      ctx->base.add_ref(&ctx->base);
      char* key = listener_key(browser, frame);
      EXT_LOG("listen %s", key);
      g_hash_table_replace(listeners, key, l);
    }
    *retval = cef_v8_value_create_undefined();
  } else {
    str_set(exception, "unknown native call");
  }

  free(fn);
  RELEASE(frame);
  RELEASE(browser);
  RELEASE(ctx);
  RELEASE(object);
  for (size_t i = 0; i < argc; i++) RELEASE(argv[i]);
  return 1;
}

static void add_native(cef_v8_value_t* obj, const char* name) {
  cef_string_t n = {0};
  str_set(&n, name);
  native_handler.base.add_ref(&native_handler.base);
  cef_v8_value_t* fn = cef_v8_value_create_function(&n, &native_handler);
  obj->set_value_bykey(obj, &n, fn, V8_PROPERTY_ATTRIBUTE_READONLY);
  cef_string_clear(&n);
}

void ext_renderer_context_created(cef_browser_t* browser, cef_frame_t* frame,
                                  cef_v8_context_t* context) {
  BrowserExt* e = ext_of(browser);
  if (!e) return;
  static int ready;
  if (!ready) {
    ready = 1;
    forever(&native_handler.base, sizeof native_handler);
    native_handler.execute = native_execute;
    sources = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
  }
  char* source = g_hash_table_lookup(sources, e->loader);
  if (!source) {
    if (!g_file_get_contents(e->loader, &source, NULL, NULL)) return;
    g_hash_table_insert(sources, g_strdup(e->loader), source);
  }

  cef_string_t code = {0}, where = {0};
  str_set(&code, source);
  str_set(&where, "search://extensions/loader.js");
  cef_v8_value_t* loader = NULL;
  cef_v8_exception_t* exc = NULL;
  context->eval(context, &code, &where, 1, &loader, &exc);
  cef_string_clear(&code);
  cef_string_clear(&where);
  if (exc) {
    char* m = str_take(exc->get_message(exc));
    g_warning("extension loader: %s", m);
    free(m);
    RELEASE(exc);
  }
  if (!loader || !loader->is_function(loader)) {
    RELEASE(loader);
    return;
  }

  cef_v8_value_t* native = cef_v8_value_create_object(NULL, NULL);
  add_native(native, "post");
  add_native(native, "read");
  add_native(native, "listen");
  add_native(native, "run");
  char* url = str_take(frame->get_url(frame));
  char* id = str_take(frame->get_identifier(frame));
  cef_v8_value_t* args[5] = {
      native,
      v8_string(e->config ? e->config : "{}"),
      v8_string(url),
      cef_v8_value_create_bool(frame->is_main(frame)),
      v8_string(id),
  };
  free(url);
  free(id);
  // An argument hands CEF a reference: the caller's stays the caller's.
  context->base.add_ref(&context->base);
  cef_v8_value_t* r = loader->execute_function_with_context(loader, context, NULL, 5, args);
  if (!r && loader->has_exception(loader)) {
    cef_v8_exception_t* ex = loader->get_exception(loader);
    char* m = ex ? str_take(ex->get_message(ex)) : strdup("?");
    g_warning("extension loader threw: %s", m);
    free(m);
    RELEASE(ex);
    loader->clear_exception(loader);
  }
  RELEASE(r);
  RELEASE(loader);
}

void ext_renderer_context_released(cef_browser_t* browser, cef_frame_t* frame,
                                   cef_v8_context_t* context) {
  if (!listeners) return;
  char* key = listener_key(browser, frame);
  Listener* l = g_hash_table_lookup(listeners, key);
  context->base.add_ref(&context->base);  // is_same takes a reference
  if (l && l->context->is_same(l->context, context)) g_hash_table_remove(listeners, key);
  g_free(key);
}

int ext_renderer_message(cef_browser_t* browser, cef_frame_t* frame, cef_process_message_t* message) {
  char* name = str_take(message->get_name(message));
  {
    char* key = frame ? listener_key(browser, frame) : g_strdup("(no frame)");
    EXT_LOG("%s for %s, listener %s", name, key,
            listeners && g_hash_table_lookup(listeners, key) ? "found" : "missing");
    g_free(key);
  }
  int handled = 0;
  cef_list_value_t* args = message->get_argument_list(message);
  if (strcmp(name, "ext.deliver") == 0 && listeners && frame) {
    char* key = listener_key(browser, frame);
    Listener* l = g_hash_table_lookup(listeners, key);
    g_free(key);
    if (l && l->context->is_valid(l->context)) {
      char* json = str_take(args->get_string(args, 0));
      cef_v8_value_t* argv[1] = {v8_string(json)};
      free(json);
      l->context->base.add_ref(&l->context->base);  // the call takes one; the listener keeps its own
      cef_v8_value_t* r = l->fn->execute_function_with_context(l->fn, l->context, NULL, 1, argv);
      if (!r && l->fn->has_exception(l->fn)) l->fn->clear_exception(l->fn);
      RELEASE(r);
    }
    handled = 1;
  } else if (strcmp(name, "ext.config") == 0) {
    BrowserExt* e = ext_of(browser);
    if (e) {
      free(e->config);
      e->config = str_take(args->get_string(args, 0));
      char* roots = str_take(args->get_string(args, 1));
      g_strfreev(e->roots);
      e->roots = split_roots(roots);
      free(roots);
    }
    handled = 1;
  }
  RELEASE(args);
  free(name);
  return handled;
}
