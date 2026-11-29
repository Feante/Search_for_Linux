// A small C face on CEF's C API, for Swift.
//
// CEF's own C API wants every handler as a reference-counted struct of
// function pointers. This file hides that: Swift hands over one plain struct
// of callbacks per browser and gets an opaque handle back. Everything here
// runs on CEF's UI thread, which is the GTK main thread (CEF's message loop
// is pumped from GLib, see shell_cef_pump in cef_shim.c).
//
// Every browser is windowless: CEF renders, Search draws (search_view.c).
#ifndef SEARCH_CEF_SHIM_H
#define SEARCH_CEF_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ShellBrowser ShellBrowser;

typedef struct ShellBrowserCallbacks {
  void* context;
  /// A frame in CPU memory: BGRA, premultiplied, `stride` bytes a row.
  /// `popup` is 1 for a <select> list or other popup, drawn at popup_rect.
  void (*paint)(void* context, int popup, const void* bgra, int width,
                int height, int stride);
  /// A frame as a GPU buffer (dmabuf). The descriptors stay CEF's: copy
  /// what you keep before returning (dup the fds).
  void (*paint_dmabuf)(void* context, int popup, int width, int height,
                       uint32_t fourcc, uint64_t modifier, int planes,
                       const int* fds, const uint32_t* strides,
                       const uint64_t* offsets);
  void (*popup)(void* context, int shown, int x, int y, int width, int height);
  void (*address)(void* context, const char* url);
  void (*title)(void* context, const char* title);
  void (*loading)(void* context, int loading, int can_back, int can_forward);
  void (*cursor)(void* context, int cef_cursor_type);
  /// A message from the page's `window.search.post(name, json)`. Only the
  /// browser Search's interface runs in may use it (see shell_browser_new's
  /// `trusted`); pages never see `window.search`.
  void (*message)(void* context, const char* name, const char* json);
  /// A page asked for a new window or tab (target=_blank, window.open).
  void (*open)(void* context, const char* url, int foreground);
  void (*created)(void* context);
  void (*closed)(void* context);
  /// The view's size in logical pixels and the scale, asked often.
  void (*view_size)(void* context, int* width, int* height, float* scale);
} ShellBrowserCallbacks;

/// Call first thing in main(). Returns -1 in the browser process, which goes
/// on to shell_cef_initialize; any other value is a CEF helper process's exit
/// code, to return from main at once.
int shell_cef_execute(int argc, char** argv);

/// Starts CEF in the browser process. `resources` holds CEF's .pak files and
/// icudtl.dat, `locales` its locales folder, `cache` this profile's root
/// cache folder. `gpu`: 0 software, 1 GPU with shared dmabuf frames, 2 GPU with
/// frames read back into memory.
/// Returns 1 on success.
int shell_cef_initialize(int argc, char** argv, const char* resources,
                         const char* locales, const char* cache, int gpu);
void shell_cef_shutdown(void);

/// `transparent`: the page's own background is left clear (for Search's
/// interface, which draws over the glass). `trusted`: may post messages.
/// `private_session`: in-memory cookies and storage, gone on close.
ShellBrowser* shell_browser_new(const char* url, ShellBrowserCallbacks cbs,
                                int transparent, int trusted,
                                int private_session);
void shell_browser_close(ShellBrowser* b);

void shell_browser_load(ShellBrowser* b, const char* url);
void shell_browser_back(ShellBrowser* b);
void shell_browser_forward(ShellBrowser* b);
void shell_browser_reload(ShellBrowser* b);
void shell_browser_stop(ShellBrowser* b);
void shell_browser_run_js(ShellBrowser* b, const char* script);
void shell_browser_resized(ShellBrowser* b);
void shell_browser_hidden(ShellBrowser* b, int hidden);
void shell_browser_focus(ShellBrowser* b, int focused);
void shell_browser_zoom(ShellBrowser* b, double level);
/// How often a browser may draw, at most. New browsers start at the default.
void shell_browser_frame_rate(ShellBrowser* b, int fps);
void shell_set_default_frame_rate(int fps);
void shell_browser_devtools(ShellBrowser* b);
void shell_browser_find(ShellBrowser* b, const char* text, int forward,
                        int find_next);
void shell_browser_find_stop(ShellBrowser* b);

// Input, in logical pixels within the view. Modifiers are CEF's EVENTFLAG_*.
void shell_browser_mouse_move(ShellBrowser* b, int x, int y, uint32_t mods,
                              int leave);
void shell_browser_mouse_button(ShellBrowser* b, int x, int y, uint32_t mods,
                                int button, int up, int clicks);
void shell_browser_mouse_wheel(ShellBrowser* b, int x, int y, uint32_t mods,
                               int dx, int dy);
/// type: 0 raw key down, 2 key up, 3 char. `windows_key_code` is a VKEY_*.
void shell_browser_key(ShellBrowser* b, int type, uint32_t mods,
                       int windows_key_code, int native_key_code,
                       uint16_t character, uint16_t unmodified);
void shell_browser_ime_set(ShellBrowser* b, const char* text, int cursor);
void shell_browser_ime_commit(ShellBrowser* b, const char* text);
void shell_browser_ime_cancel(ShellBrowser* b);

#ifdef __cplusplus
}
#endif
#endif
