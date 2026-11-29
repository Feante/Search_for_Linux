// The one widget Search's window holds: it draws the frames CEF hands over
// (the page, and Search's own interface over it) and the glass under them,
// and blurs the page under cards and menus, as the Mac app's
// NSVisualEffectView does. Glass.swift and SiteCard.swift are the
// reference for how it should look.
#ifndef SEARCH_VIEW_H
#define SEARCH_VIEW_H

#include <gtk/gtk.h>

G_BEGIN_DECLS

#define SEARCH_TYPE_VIEW (search_view_get_type())
G_DECLARE_FINAL_TYPE(SearchView, search_view, SEARCH, VIEW, GtkWidget)

typedef enum {
  SEARCH_LAYER_PAGE = 0,  // the page in front (left pane in split view)
  SEARCH_LAYER_PAGE2,     // the right pane in split view
  SEARCH_LAYER_UI,        // Search's own interface, over the pages
  SEARCH_LAYER_POPUP,     // an extension's popup, over everything
  SEARCH_LAYER_COUNT
} SearchLayer;

/// How the glass is drawn right now. The window asks for the best first.
typedef enum {
  SEARCH_GLASS_OFF = 0,     // opaque ground
  SEARCH_GLASS_COMPOSITOR,  // the desktop blurs what's behind the window
  SEARCH_GLASS_WALLPAPER,   // Search blurs the wallpaper itself
} SearchGlassMode;

GtkWidget* search_view_new(void);

/// A new frame for a layer, BGRA premultiplied, in device pixels.
void search_view_set_frame(SearchView* v, SearchLayer layer, const void* bgra,
                           int width, int height, int stride);
/// A new frame as a dmabuf (fds are dup'ed; the caller keeps its own).
void search_view_set_frame_dmabuf(SearchView* v, SearchLayer layer, int width,
                                  int height, uint32_t fourcc, uint64_t modifier,
                                  int planes, const int* fds,
                                  const uint32_t* strides,
                                  const uint64_t* offsets);
/// A popup (<select> list) over a page layer, at x,y in that layer's view.
void search_view_set_popup(SearchView* v, SearchLayer layer, const void* bgra,
                           int width, int height, int stride);
void search_view_set_popup_rect(SearchView* v, SearchLayer layer, int shown,
                                int x, int y, int width, int height);

/// Where a page layer sits in the window, in logical pixels, and its corner
/// radius (the page's card).
void search_view_set_layer_rect(SearchView* v, SearchLayer layer, double x,
                                double y, double width, double height,
                                double radius, gboolean visible);

/// Regions over the page where Search's interface draws a card or menu:
/// the page under each is blurred (radius in logical pixels) and tinted.
/// `rects` is x, y, width, height, corner radius, five doubles each.
void search_view_set_blur_regions(SearchView* v, const double* rects, int count,
                                  double blur_radius, double r, double g,
                                  double b, double a);

/// The glass: on or off, the tint over it (the space's colour, with its
/// transparency) and the grain (0 to 1, Glass.swift's prefs.glassGrain).
void search_view_set_glass(SearchView* v, gboolean on, double r, double g,
                           double b, double a, double grain);
/// The ground when there's no glass.
void search_view_set_ground(SearchView* v, double r, double g, double b);
SearchGlassMode search_view_glass_mode(SearchView* v);
/// The window's own corner radius: everything is clipped to it, since a
/// see-through window has no ground of its own to round. 0 when maximized.
void search_view_set_window_radius(SearchView* v, double radius);

/// Areas of the interface that move the window when dragged (the empty
/// part of the tab column, the top strip), x, y, width, height each.
void search_view_set_drag_regions(SearchView* v, const double* rects,
                                  int count);
/// Where the page's input goes: rects over the page that belong to the
/// interface (open cards and menus), x, y, width, height each.
void search_view_set_ui_regions(SearchView* v, const double* rects, int count);

/// Input, routed to whichever layer is under the pointer. The callbacks
/// get the layer and coordinates within it (logical pixels).
typedef struct {
  void* context;
  void (*mouse_move)(void* context, int layer, int x, int y, guint32 mods,
                     int leave);
  void (*mouse_button)(void* context, int layer, int x, int y, guint32 mods,
                       int button, int up, int clicks);
  void (*mouse_wheel)(void* context, int layer, int x, int y, guint32 mods,
                      int dx, int dy);
  /// Keys go to the focused layer; `type` as shell_browser_key.
  void (*key)(void* context, int layer, int type, guint32 mods,
              int windows_key_code, int native_key_code, guint16 character,
              guint16 unmodified);
  void (*ime_preedit)(void* context, int layer, const char* text, int cursor);
  void (*ime_commit)(void* context, int layer, const char* text);
  void (*focus)(void* context, int layer);
  /// The widget's size or scale changed.
  void (*resized)(void* context, int width, int height, double scale);
  /// A shortcut the window keeps for itself (Ctrl+T, Ctrl+L…): return TRUE
  /// when handled, and the page never sees it.
  gboolean (*shortcut)(void* context, guint keyval, guint32 mods);
} SearchViewInput;

void search_view_set_input(SearchView* v, SearchViewInput input);
void search_view_focus_layer(SearchView* v, SearchLayer layer);
void search_view_set_cursor(SearchView* v, const char* css_name);

/// Saves what the view draws (not the desktop behind it) as a PNG, for
/// tests and bug reports. Returns TRUE on success.
gboolean search_view_save_png(SearchView* v, const char* path);

/// Makes the window's ground see-through and asks the desktop to blur
/// behind it. Call once the window is realized. Returns the mode it got.
SearchGlassMode search_window_request_blur(GtkWindow* window);

G_END_DECLS
#endif
