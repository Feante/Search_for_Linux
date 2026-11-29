// What Chrome extensions need from CEF, which in its windowless (Alloy)
// style has no extension system of its own (and blocks chrome-extension://,
// so extensions are served as search-extension:// instead). Search provides one
// (LinuxExtensions.swift and UI/ext/), and this is the part that has to be
// C: the chrome-extension:// scheme, the renderer-side loader that sets up
// extension contexts and content scripts, the message channel between them
// and Search, and the hook every network request passes for
// declarativeNetRequest.
#ifndef SEARCH_EXT_SHIM_H
#define SEARCH_EXT_SHIM_H

#include <stddef.h>
#include <stdint.h>

#include "cef_shim.h"

#ifdef __cplusplus
extern "C" {
#endif

#define SHELL_EXT_SCHEME "search-extension"

/// A file for the chrome-extension:// scheme, filled in by Search. `data`
/// is malloc'd by Search and freed here; status 0 means not found.
typedef struct {
  void* data;
  size_t length;
  char mime[96];
  int status;
} ShellResponse;

typedef void (*ShellServeFn)(void* context, const char* url, ShellResponse* out);

/// What to do with a request: 0 continue, 1 block, 2 redirect to the URL
/// written into `redirect`. Called on CEF's IO thread, not the main one.
typedef int (*ShellRequestFilterFn)(void* context, int browser_id,
                                    const char* url, const char* initiator,
                                    int resource_type, int is_navigation,
                                    char* redirect, size_t redirect_size);

/// Call before shell_cef_initialize.
void shell_ext_set_server(ShellServeFn serve, void* context);
void shell_ext_set_request_filter(ShellRequestFilterFn filter, void* context);
/// After shell_cef_initialize: starts serving the scheme.
void shell_ext_start(void);

/// A message from an extension context or content script in browser `b`'s
/// frame `frame_id` at `frame_url`.
typedef void (*ShellExtMessageFn)(void* context, const char* json,
                                  const char* frame_id, const char* frame_url,
                                  int main_frame);
void shell_browser_set_ext_listener(ShellBrowser* b, ShellExtMessageFn fn,
                                    void* context);

/// Sends `json` to the extension listener in that frame (NULL: the main
/// frame), or to every frame of the browser when `frame_id` is "*".
void shell_browser_ext_deliver(ShellBrowser* b, const char* frame_id,
                               const char* json);

/// The browser's identifier, as the request filter names it.
int shell_browser_id(ShellBrowser* b);

/// Gives the browser's renderer what it needs to run the loader in every
/// new page: `loader` is the loader script's path, `root` the folder
/// extensions live under (the only place the loader may read from), and
/// `config` a JSON string passed to it as is. Call before the browser
/// navigates; shell_browser_new_with_ext does it at creation.
ShellBrowser* shell_browser_new_with_ext(const char* url,
                                         ShellBrowserCallbacks cbs,
                                         int transparent, int private_session,
                                         const char* loader, const char* root,
                                         const char* config);
/// A new config for pages loaded from now on (an extension added, removed,
/// turned off).
void shell_browser_set_ext_config(ShellBrowser* b, const char* root,
                                  const char* config);

#ifdef __cplusplus
}
#endif
#endif
