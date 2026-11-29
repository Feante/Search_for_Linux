// See search_view.h. Drawn bottom up, as Glass.swift lays the Mac window:
//
//   1. the ground: the desktop's blur showing through (nothing drawn), or
//      the blurred wallpaper, or an opaque colour with no glass;
//   2. the space's tint and the grain over it;
//   3. the page (and the second pane in split view), each a rounded card;
//   4. under each card or menu Search's interface has open, the stack so
//      far again, blurred and tinted, clipped to the card's shape;
//   5. Search's own interface, which is clear wherever it draws nothing.

#include "search_view.h"

#include <gdk/wayland/gdkwayland.h>
#include <gdk/x11/gdkx.h>
#include <math.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>
#include <X11/Xatom.h>

// GTK deprecates its X11 calls; X11 is still where KDE users on X sit.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#include "ext-background-effect-v1-client.h"
#include "kde-blur-client.h"

#define MOST_GRAIN 0.113  // Glass.swift's mostGrain
#define GRAIN_TILE 128
#define WALLPAPER_BLUR 48.0
#define PIXELS_PER_WHEEL_TICK 53

typedef struct {
  GdkTexture* texture;
  GdkTexture* popup;
  gboolean popup_shown;
  graphene_rect_t popup_rect;  // within the layer, logical
  graphene_rect_t rect;        // within the widget, logical
  double radius;
  gboolean visible;
} Layer;

struct _SearchView {
  GtkWidget parent_instance;
  Layer layers[SEARCH_LAYER_COUNT];

  GArray* blur_regions;  // doubles, 5 a region
  double blur_radius;
  GdkRGBA blur_tint;

  gboolean glass_on;
  GdkRGBA tint;
  double grain;
  GdkRGBA ground;
  GdkTexture* grain_tile;
  GdkTexture* wallpaper;
  GdkTexture* wallpaper_blurred;
  GSettings* background_settings;
  GSettings* interface_settings;

  GArray* drag_regions;  // doubles, 4 a region
  GArray* ui_regions;    // doubles, 4 a region

  SearchViewInput input;
  int focus_layer;
  int pointer_layer;
  int grab_layer;  // the layer a press began in, until its release
  double pointer_x, pointer_y;
  GtkIMContext* im;
  gboolean composing;
  int last_w, last_h;
  double last_scale;
  double window_radius;
};

G_DEFINE_FINAL_TYPE(SearchView, search_view, GTK_TYPE_WIDGET)

static SearchGlassMode window_glass_mode = SEARCH_GLASS_OFF;

// ---------------------------------------------------------------------------
// Frames

static GdkTexture* texture_from_bgra(const void* bgra, int w, int h,
                                     int stride) {
  GBytes* bytes = g_bytes_new(bgra, (gsize)stride * h);
  GdkTexture* t = gdk_memory_texture_new(w, h, GDK_MEMORY_B8G8R8A8_PREMULTIPLIED,
                                         bytes, stride);
  g_bytes_unref(bytes);
  return t;
}

void search_view_set_frame(SearchView* v, SearchLayer layer, const void* bgra,
                           int width, int height, int stride) {
  g_return_if_fail(layer < SEARCH_LAYER_COUNT);
  g_clear_object(&v->layers[layer].texture);
  v->layers[layer].texture = texture_from_bgra(bgra, width, height, stride);
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

static void close_fds(gpointer data) {
  int* fds = data;
  for (int i = 0; i < 4 && fds[i] >= 0; i++) close(fds[i]);
  g_free(fds);
}

void search_view_set_frame_dmabuf(SearchView* v, SearchLayer layer, int width,
                                  int height, uint32_t fourcc, uint64_t modifier,
                                  int planes, const int* fds,
                                  const uint32_t* strides,
                                  const uint64_t* offsets) {
  g_return_if_fail(layer < SEARCH_LAYER_COUNT && planes > 0 && planes <= 4);
  int* kept = g_new(int, 4);
  for (int i = 0; i < 4; i++) kept[i] = -1;
  GdkDmabufTextureBuilder* b = gdk_dmabuf_texture_builder_new();
  gdk_dmabuf_texture_builder_set_display(b, gtk_widget_get_display(GTK_WIDGET(v)));
  gdk_dmabuf_texture_builder_set_width(b, width);
  gdk_dmabuf_texture_builder_set_height(b, height);
  gdk_dmabuf_texture_builder_set_fourcc(b, fourcc);
  gdk_dmabuf_texture_builder_set_modifier(b, modifier);
  gdk_dmabuf_texture_builder_set_premultiplied(b, TRUE);
  gdk_dmabuf_texture_builder_set_n_planes(b, planes);
  for (int i = 0; i < planes; i++) {
    kept[i] = dup(fds[i]);
    gdk_dmabuf_texture_builder_set_fd(b, i, kept[i]);
    gdk_dmabuf_texture_builder_set_stride(b, i, strides[i]);
    gdk_dmabuf_texture_builder_set_offset(b, i, (unsigned)offsets[i]);
  }
  GError* error = NULL;
  GdkTexture* t = gdk_dmabuf_texture_builder_build(b, close_fds, kept, &error);
  g_object_unref(b);
  if (!t) {
    g_warning("dmabuf frame refused: %s", error ? error->message : "?");
    g_clear_error(&error);
    close_fds(kept);
    return;
  }
  g_clear_object(&v->layers[layer].texture);
  v->layers[layer].texture = t;
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_popup(SearchView* v, SearchLayer layer, const void* bgra,
                           int width, int height, int stride) {
  g_return_if_fail(layer < SEARCH_LAYER_COUNT);
  g_clear_object(&v->layers[layer].popup);
  v->layers[layer].popup = texture_from_bgra(bgra, width, height, stride);
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_popup_rect(SearchView* v, SearchLayer layer, int shown,
                                int x, int y, int width, int height) {
  g_return_if_fail(layer < SEARCH_LAYER_COUNT);
  Layer* l = &v->layers[layer];
  l->popup_shown = shown;
  graphene_rect_init(&l->popup_rect, x, y, width, height);
  if (!shown) g_clear_object(&l->popup);
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_layer_rect(SearchView* v, SearchLayer layer, double x,
                                double y, double width, double height,
                                double radius, gboolean visible) {
  g_return_if_fail(layer < SEARCH_LAYER_COUNT);
  Layer* l = &v->layers[layer];
  graphene_rect_init(&l->rect, x, y, width, height);
  l->radius = radius;
  l->visible = visible;
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

static void set_doubles(GArray* a, const double* values, int n) {
  g_array_set_size(a, 0);
  if (n > 0) g_array_append_vals(a, values, n);
}

void search_view_set_blur_regions(SearchView* v, const double* rects, int count,
                                  double radius, double r, double g, double b,
                                  double a) {
  set_doubles(v->blur_regions, rects, count * 5);
  v->blur_radius = radius;
  v->blur_tint = (GdkRGBA){r, g, b, a};
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_drag_regions(SearchView* v, const double* rects,
                                  int count) {
  set_doubles(v->drag_regions, rects, count * 4);
}

void search_view_set_ui_regions(SearchView* v, const double* rects, int count) {
  set_doubles(v->ui_regions, rects, count * 4);
}

// ---------------------------------------------------------------------------
// Glass

static GdkTexture* make_grain_tile(void) {
  guint8* px = g_malloc((gsize)GRAIN_TILE * GRAIN_TILE * 4);
  guint32 seed = 0x5eed1234;
  for (int i = 0; i < GRAIN_TILE * GRAIN_TILE; i++) {
    seed = seed * 1664525u + 1013904223u;  // the same tile every launch
    guint8 g = (guint8)(seed >> 24);
    px[i * 4 + 0] = g;
    px[i * 4 + 1] = g;
    px[i * 4 + 2] = g;
    px[i * 4 + 3] = 255;
  }
  GBytes* bytes = g_bytes_new_take(px, (gsize)GRAIN_TILE * GRAIN_TILE * 4);
  GdkTexture* t = gdk_memory_texture_new(GRAIN_TILE, GRAIN_TILE,
                                         GDK_MEMORY_B8G8R8A8, bytes,
                                         GRAIN_TILE * 4);
  g_bytes_unref(bytes);
  return t;
}

// GNOME's dynamic wallpapers are XML slideshows; the first picture in one
// stands for it.
static char* wallpaper_path(SearchView* v) {
  if (!v->background_settings) return NULL;
  gboolean dark = FALSE;
  if (v->interface_settings) {
    char* scheme = g_settings_get_string(v->interface_settings, "color-scheme");
    dark = g_strcmp0(scheme, "prefer-dark") == 0;
    g_free(scheme);
  }
  char* uri = g_settings_get_string(v->background_settings,
                                    dark ? "picture-uri-dark" : "picture-uri");
  if (!uri || !*uri) {
    g_free(uri);
    uri = g_settings_get_string(v->background_settings, "picture-uri");
  }
  char* path = uri ? g_filename_from_uri(uri, NULL, NULL) : NULL;
  g_free(uri);
  if (path && g_str_has_suffix(path, ".xml")) {
    char* xml = NULL;
    char* first = NULL;
    if (g_file_get_contents(path, &xml, NULL, NULL)) {
      char* open = strstr(xml, "<file>");
      char* close = open ? strstr(open, "</file>") : NULL;
      if (open && close) first = g_strstrip(g_strndup(open + 6, close - open - 6));
      g_free(xml);
    }
    g_free(path);
    path = first;
  }
  return path;
}

static void wallpaper_load(SearchView* v) {
  g_clear_object(&v->wallpaper);
  g_clear_object(&v->wallpaper_blurred);
  char* path = wallpaper_path(v);
  if (path) {
    GError* error = NULL;
    v->wallpaper = gdk_texture_new_from_filename(path, &error);
    if (!v->wallpaper) {
      g_message("wallpaper %s: %s", path, error ? error->message : "?");
      g_clear_error(&error);
    }
    g_free(path);
  }
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

static void wallpaper_changed(GSettings* s, const char* key, gpointer data) {
  (void)s;
  if (g_str_has_prefix(key, "picture-uri") || g_str_equal(key, "color-scheme"))
    wallpaper_load(SEARCH_VIEW(data));
}

// Blurred once, at a quarter of its size, and kept: a frame then costs one
// texture, not a blur.
static void wallpaper_blur(SearchView* v) {
  if (!v->wallpaper || v->wallpaper_blurred) return;
  GtkNative* native = gtk_widget_get_native(GTK_WIDGET(v));
  GskRenderer* renderer = native ? gtk_native_get_renderer(native) : NULL;
  if (!renderer) return;
  float w = gdk_texture_get_width(v->wallpaper) / 4.0f;
  float h = gdk_texture_get_height(v->wallpaper) / 4.0f;
  graphene_rect_t r = GRAPHENE_RECT_INIT(0, 0, w, h);
  // Drawn a little past its edges, so the blur has picture to pull in at
  // the border instead of fading to clear.
  graphene_rect_t over = GRAPHENE_RECT_INIT(-w * 0.1f, -h * 0.1f, w * 1.2f, h * 1.2f);
  GskRenderNode* tex = gsk_texture_scale_node_new(v->wallpaper, &over,
                                                  GSK_SCALING_FILTER_LINEAR);
  GskRenderNode* blur = gsk_blur_node_new(tex, WALLPAPER_BLUR / 4.0f);
  v->wallpaper_blurred = gsk_renderer_render_texture(renderer, blur, &r);
  gsk_render_node_unref(blur);
  gsk_render_node_unref(tex);
}

void search_view_set_glass(SearchView* v, gboolean on, double r, double g,
                           double b, double a, double grain) {
  v->glass_on = on;
  v->tint = (GdkRGBA){r, g, b, a};
  v->grain = CLAMP(grain, 0, 1);
  if (on && window_glass_mode == SEARCH_GLASS_WALLPAPER && !v->wallpaper)
    wallpaper_load(v);
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_ground(SearchView* v, double r, double g, double b) {
  v->ground = (GdkRGBA){r, g, b, 1};
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

void search_view_set_window_radius(SearchView* v, double radius) {
  v->window_radius = radius;
  gtk_widget_queue_draw(GTK_WIDGET(v));
}

SearchGlassMode search_view_glass_mode(SearchView* v) {
  (void)v;
  return window_glass_mode;
}

// ---------------------------------------------------------------------------
// Drawing

static void draw_ground(SearchView* v, GtkSnapshot* s, const graphene_rect_t* all) {
  if (!v->glass_on || window_glass_mode == SEARCH_GLASS_OFF) {
    gtk_snapshot_append_color(s, &v->ground, all);
    return;
  }
  if (window_glass_mode == SEARCH_GLASS_WALLPAPER) {
    wallpaper_blur(v);
    if (v->wallpaper_blurred) {
      // Wayland never says where the window is, so the wallpaper is laid as
      // if the window sat in the middle of its screen. Under this much blur
      // the difference doesn't show.
      GdkSurface* surface = gtk_native_get_surface(gtk_widget_get_native(GTK_WIDGET(v)));
      GdkMonitor* mon = surface ? gdk_display_get_monitor_at_surface(
                                      gtk_widget_get_display(GTK_WIDGET(v)), surface)
                                : NULL;
      GdkRectangle geo = {0, 0, (int)all->size.width, (int)all->size.height};
      if (mon) gdk_monitor_get_geometry(mon, &geo);
      double tw = gdk_texture_get_width(v->wallpaper_blurred);
      double th = gdk_texture_get_height(v->wallpaper_blurred);
      double cover = MAX(geo.width / tw, geo.height / th);
      double dw = tw * cover, dh = th * cover;
      double ox = (geo.width - all->size.width) / 2 + (dw - geo.width) / 2;
      double oy = (geo.height - all->size.height) / 2 + (dh - geo.height) / 2;
      graphene_rect_t at = GRAPHENE_RECT_INIT(-ox, -oy, dw, dh);
      gtk_snapshot_push_clip(s, all);
      gtk_snapshot_append_scaled_texture(s, v->wallpaper_blurred,
                                         GSK_SCALING_FILTER_LINEAR, &at);
      gtk_snapshot_pop(s);
    } else {
      gtk_snapshot_append_color(s, &v->ground, all);
    }
  }
  // SEARCH_GLASS_COMPOSITOR: nothing; the desktop's blur shows through.
  gtk_snapshot_append_color(s, &v->tint, all);
  if (v->grain > 0) {
    if (!v->grain_tile) v->grain_tile = make_grain_tile();
    graphene_rect_t tile = GRAPHENE_RECT_INIT(0, 0, GRAIN_TILE / 2.0, GRAIN_TILE / 2.0);
    gtk_snapshot_push_opacity(s, v->grain * MOST_GRAIN);
    gtk_snapshot_push_blend(s, GSK_BLEND_MODE_OVERLAY);
    gtk_snapshot_pop(s);  // bottom of the blend: nothing, so the grain overlays what's drawn
    gtk_snapshot_push_repeat(s, all, &tile);
    gtk_snapshot_append_texture(s, v->grain_tile, &tile);
    gtk_snapshot_pop(s);
    gtk_snapshot_pop(s);  // blend
    gtk_snapshot_pop(s);  // opacity
  }
}

static void draw_page(SearchView* v, GtkSnapshot* s, Layer* l) {
  (void)v;
  if (!l->visible || !l->texture) return;
  GskRoundedRect clip;
  gsk_rounded_rect_init_from_rect(&clip, &l->rect, (float)l->radius);
  gtk_snapshot_push_rounded_clip(s, &clip);
  gtk_snapshot_append_texture(s, l->texture, &l->rect);
  if (l->popup_shown && l->popup) {
    graphene_rect_t at = l->popup_rect;
    at.origin.x += l->rect.origin.x;
    at.origin.y += l->rect.origin.y;
    gtk_snapshot_append_texture(s, l->popup, &at);
  }
  gtk_snapshot_pop(s);
}

static void draw_under_ui(SearchView* v, GtkSnapshot* s, const graphene_rect_t* all) {
  draw_ground(v, s, all);
  draw_page(v, s, &v->layers[SEARCH_LAYER_PAGE]);
  draw_page(v, s, &v->layers[SEARCH_LAYER_PAGE2]);
}

static void search_view_snapshot(GtkWidget* w, GtkSnapshot* s) {
  SearchView* v = SEARCH_VIEW(w);
  graphene_rect_t all = GRAPHENE_RECT_INIT(0, 0, gtk_widget_get_width(w),
                                           gtk_widget_get_height(w));
  GskRoundedRect window;
  gsk_rounded_rect_init_from_rect(&window, &all, (float)v->window_radius);
  gtk_snapshot_push_rounded_clip(s, &window);
  draw_under_ui(v, s, &all);

  // The Mac's NSVisualEffectView under a card: what's beneath, blurred.
  for (guint i = 0; i + 5 <= v->blur_regions->len; i += 5) {
    const double* r = &g_array_index(v->blur_regions, double, i);
    graphene_rect_t rect = GRAPHENE_RECT_INIT(r[0], r[1], r[2], r[3]);
    GskRoundedRect clip;
    gsk_rounded_rect_init_from_rect(&clip, &rect, (float)r[4]);
    gtk_snapshot_push_rounded_clip(s, &clip);
    gtk_snapshot_push_blur(s, v->blur_radius);
    draw_under_ui(v, s, &all);
    gtk_snapshot_pop(s);
    gtk_snapshot_append_color(s, &v->blur_tint, &rect);
    gtk_snapshot_pop(s);
  }

  Layer* ui = &v->layers[SEARCH_LAYER_UI];
  if (ui->texture) gtk_snapshot_append_texture(s, ui->texture, &all);
  draw_page(v, s, &v->layers[SEARCH_LAYER_POPUP]);
  gtk_snapshot_pop(s);  // the window's corners
}

// ---------------------------------------------------------------------------
// Input

static gboolean in_rects(GArray* a, double x, double y) {
  for (guint i = 0; i + 4 <= a->len; i += 4) {
    const double* r = &g_array_index(a, double, i);
    if (x >= r[0] && y >= r[1] && x < r[0] + r[2] && y < r[1] + r[3]) return TRUE;
  }
  return FALSE;
}

static int layer_at(SearchView* v, double x, double y) {
  Layer* popup = &v->layers[SEARCH_LAYER_POPUP];
  if (popup->visible && graphene_rect_contains_point(&popup->rect, &GRAPHENE_POINT_INIT(x, y)))
    return SEARCH_LAYER_POPUP;
  if (in_rects(v->ui_regions, x, y)) return SEARCH_LAYER_UI;
  for (int i = SEARCH_LAYER_PAGE; i <= SEARCH_LAYER_PAGE2; i++) {
    Layer* l = &v->layers[i];
    if (l->visible && graphene_rect_contains_point(&l->rect, &GRAPHENE_POINT_INIT(x, y)))
      return i;
  }
  return SEARCH_LAYER_UI;
}

static void to_layer(SearchView* v, int layer, double x, double y, int* lx, int* ly) {
  if (layer == SEARCH_LAYER_UI) {
    *lx = (int)x;
    *ly = (int)y;
  } else {
    *lx = (int)(x - v->layers[layer].rect.origin.x);
    *ly = (int)(y - v->layers[layer].rect.origin.y);
  }
}

// CEF's EVENTFLAG_* from GDK's state.
static guint32 cef_mods(GdkModifierType m) {
  guint32 f = 0;
  if (m & GDK_LOCK_MASK) f |= 1 << 0;
  if (m & GDK_SHIFT_MASK) f |= 1 << 1;
  if (m & GDK_CONTROL_MASK) f |= 1 << 2;
  if (m & GDK_ALT_MASK) f |= 1 << 3;
  if (m & GDK_BUTTON1_MASK) f |= 1 << 4;
  if (m & GDK_BUTTON2_MASK) f |= 1 << 5;
  if (m & GDK_BUTTON3_MASK) f |= 1 << 6;
  if (m & (GDK_SUPER_MASK | GDK_META_MASK)) f |= 1 << 7;
  return f;
}

static GdkModifierType current_state(GtkEventController* c) {
  return gtk_event_controller_get_current_event_state(c);
}

static void on_motion(GtkEventControllerMotion* c, double x, double y, gpointer data) {
  SearchView* v = data;
  v->pointer_x = x;
  v->pointer_y = y;
  int layer = v->grab_layer >= 0 ? v->grab_layer : layer_at(v, x, y);
  guint32 mods = cef_mods(current_state(GTK_EVENT_CONTROLLER(c)));
  if (layer != v->pointer_layer && v->pointer_layer >= 0 && v->input.mouse_move) {
    int lx, ly;
    to_layer(v, v->pointer_layer, x, y, &lx, &ly);
    v->input.mouse_move(v->input.context, v->pointer_layer, lx, ly, mods, 1);
  }
  v->pointer_layer = layer;
  if (v->input.mouse_move) {
    int lx, ly;
    to_layer(v, layer, x, y, &lx, &ly);
    v->input.mouse_move(v->input.context, layer, lx, ly, mods, 0);
  }
}

static void on_leave(GtkEventControllerMotion* c, gpointer data) {
  SearchView* v = data;
  if (v->pointer_layer >= 0 && v->input.mouse_move && v->grab_layer < 0) {
    int lx, ly;
    to_layer(v, v->pointer_layer, v->pointer_x, v->pointer_y, &lx, &ly);
    v->input.mouse_move(v->input.context, v->pointer_layer, lx, ly,
                        cef_mods(current_state(GTK_EVENT_CONTROLLER(c))), 1);
  }
  v->pointer_layer = -1;
}

static int cef_button(guint b) {
  switch (b) {
    case 1: return 0;  // MBT_LEFT
    case 2: return 1;  // MBT_MIDDLE
    case 3: return 2;  // MBT_RIGHT
    default: return -1;
  }
}

static void begin_move(SearchView* v, GtkGesture* g, double x, double y) {
  GtkNative* native = gtk_widget_get_native(GTK_WIDGET(v));
  GdkSurface* surface = gtk_native_get_surface(native);
  if (!GDK_IS_TOPLEVEL(surface)) return;
  graphene_point_t p;
  if (!gtk_widget_compute_point(GTK_WIDGET(v), GTK_WIDGET(native),
                                &GRAPHENE_POINT_INIT(x, y), &p))
    return;
  double tx, ty;
  gtk_native_get_surface_transform(native, &tx, &ty);
  GdkEvent* e = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(g));
  gdk_toplevel_begin_move(GDK_TOPLEVEL(surface), gtk_gesture_get_device(g),
                          gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(g)),
                          p.x + tx, p.y + ty, e ? gdk_event_get_time(e) : GDK_CURRENT_TIME);
}

static void on_pressed(GtkGestureClick* g, int n, double x, double y, gpointer data) {
  SearchView* v = data;
  guint button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(g));
  GdkModifierType state = current_state(GTK_EVENT_CONTROLLER(g));
  // Back and forward buttons go to the window, as its shortcuts do.
  if ((button == 8 || button == 9) && v->input.shortcut) {
    v->input.shortcut(v->input.context, button == 8 ? GDK_KEY_Back : GDK_KEY_Forward, 0);
    return;
  }
  int layer = layer_at(v, x, y);
  if (button == 1 && layer == SEARCH_LAYER_UI && in_rects(v->drag_regions, x, y)) {
    if (n == 2) {
      GtkWindow* win = GTK_WINDOW(gtk_widget_get_root(GTK_WIDGET(v)));
      if (gtk_window_is_maximized(win)) gtk_window_unmaximize(win);
      else gtk_window_maximize(win);
    } else {
      begin_move(v, GTK_GESTURE(g), x, y);
    }
    gtk_gesture_set_state(GTK_GESTURE(g), GTK_EVENT_SEQUENCE_CLAIMED);
    return;
  }
  int b = cef_button(button);
  if (b < 0) return;
  v->grab_layer = layer;
  if (v->focus_layer != layer) {
    v->focus_layer = layer;
    if (v->input.focus) v->input.focus(v->input.context, layer);
  }
  gtk_widget_grab_focus(GTK_WIDGET(v));
  int lx, ly;
  to_layer(v, layer, x, y, &lx, &ly);
  if (v->input.mouse_button)
    v->input.mouse_button(v->input.context, layer, lx, ly, cef_mods(state), b, 0, n);
}

static void on_released(GtkGestureClick* g, int n, double x, double y, gpointer data) {
  SearchView* v = data;
  int b = cef_button(gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(g)));
  if (b < 0 || v->grab_layer < 0) return;
  int layer = v->grab_layer;
  v->grab_layer = -1;
  int lx, ly;
  to_layer(v, layer, x, y, &lx, &ly);
  if (v->input.mouse_button)
    v->input.mouse_button(v->input.context, layer, lx, ly,
                          cef_mods(current_state(GTK_EVENT_CONTROLLER(g))), b, 1, n);
}

static gboolean on_scroll(GtkEventControllerScroll* c, double dx, double dy, gpointer data) {
  SearchView* v = data;
  int layer = layer_at(v, v->pointer_x, v->pointer_y);
  double k = gtk_event_controller_scroll_get_unit(c) == GDK_SCROLL_UNIT_WHEEL
                 ? PIXELS_PER_WHEEL_TICK
                 : 1;
  int lx, ly;
  to_layer(v, layer, v->pointer_x, v->pointer_y, &lx, &ly);
  if (v->input.mouse_wheel)
    // GTK counts down as positive, Chromium up.
    v->input.mouse_wheel(v->input.context, layer, lx, ly,
                         cef_mods(current_state(GTK_EVENT_CONTROLLER(c))),
                         (int)lround(-dx * k), (int)lround(-dy * k));
  return TRUE;
}

// Windows virtual key codes, which is what Chromium's key events carry.
static int vkey(guint keyval) {
  guint k = gdk_keyval_to_upper(keyval);
  if (k >= GDK_KEY_A && k <= GDK_KEY_Z) return 0x41 + (int)(k - GDK_KEY_A);
  if (k >= GDK_KEY_0 && k <= GDK_KEY_9) return 0x30 + (int)(k - GDK_KEY_0);
  if (k >= GDK_KEY_F1 && k <= GDK_KEY_F24) return 0x70 + (int)(k - GDK_KEY_F1);
  if (k >= GDK_KEY_KP_0 && k <= GDK_KEY_KP_9) return 0x60 + (int)(k - GDK_KEY_KP_0);
  switch (k) {
    case GDK_KEY_BackSpace: return 0x08;
    case GDK_KEY_Tab: case GDK_KEY_ISO_Left_Tab: return 0x09;
    case GDK_KEY_Return: case GDK_KEY_KP_Enter: return 0x0D;
    case GDK_KEY_Shift_L: case GDK_KEY_Shift_R: return 0x10;
    case GDK_KEY_Control_L: case GDK_KEY_Control_R: return 0x11;
    case GDK_KEY_Alt_L: case GDK_KEY_Alt_R: return 0x12;
    case GDK_KEY_Pause: return 0x13;
    case GDK_KEY_Caps_Lock: return 0x14;
    case GDK_KEY_Escape: return 0x1B;
    case GDK_KEY_space: return 0x20;
    case GDK_KEY_Page_Up: return 0x21;
    case GDK_KEY_Page_Down: return 0x22;
    case GDK_KEY_End: return 0x23;
    case GDK_KEY_Home: return 0x24;
    case GDK_KEY_Left: return 0x25;
    case GDK_KEY_Up: return 0x26;
    case GDK_KEY_Right: return 0x27;
    case GDK_KEY_Down: return 0x28;
    case GDK_KEY_Print: return 0x2C;
    case GDK_KEY_Insert: return 0x2D;
    case GDK_KEY_Delete: return 0x2E;
    case GDK_KEY_Super_L: return 0x5B;
    case GDK_KEY_Super_R: return 0x5C;
    case GDK_KEY_Menu: return 0x5D;
    case GDK_KEY_KP_Multiply: return 0x6A;
    case GDK_KEY_KP_Add: return 0x6B;
    case GDK_KEY_KP_Subtract: return 0x6D;
    case GDK_KEY_KP_Decimal: return 0x6E;
    case GDK_KEY_KP_Divide: return 0x6F;
    case GDK_KEY_Num_Lock: return 0x90;
    case GDK_KEY_Scroll_Lock: return 0x91;
    case GDK_KEY_semicolon: case GDK_KEY_colon: return 0xBA;
    case GDK_KEY_equal: case GDK_KEY_plus: return 0xBB;
    case GDK_KEY_comma: case GDK_KEY_less: return 0xBC;
    case GDK_KEY_minus: case GDK_KEY_underscore: return 0xBD;
    case GDK_KEY_period: case GDK_KEY_greater: return 0xBE;
    case GDK_KEY_slash: case GDK_KEY_question: return 0xBF;
    case GDK_KEY_grave: case GDK_KEY_asciitilde: return 0xC0;
    case GDK_KEY_bracketleft: case GDK_KEY_braceleft: return 0xDB;
    case GDK_KEY_backslash: case GDK_KEY_bar: return 0xDC;
    case GDK_KEY_bracketright: case GDK_KEY_braceright: return 0xDD;
    case GDK_KEY_apostrophe: case GDK_KEY_quotedbl: return 0xDE;
    default: return 0;
  }
}

static void send_key(SearchView* v, int type, guint32 mods, guint keyval,
                     guint keycode, guint16 ch) {
  if (v->input.key)
    v->input.key(v->input.context, v->focus_layer, type, mods, vkey(keyval),
                 (int)keycode, ch, ch);
}

static gboolean on_key_pressed(GtkEventControllerKey* c, guint keyval, guint keycode,
                               GdkModifierType state, gpointer data) {
  SearchView* v = data;
  if (v->input.shortcut && v->input.shortcut(v->input.context, keyval, cef_mods(state)))
    return TRUE;
  guint32 mods = cef_mods(state);
  guint32 ucs = gdk_keyval_to_unicode(keyval);
  if (keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter) ucs = '\r';
  send_key(v, 0 /* RAWKEYDOWN */, mods, keyval, keycode, (guint16)ucs);
  // The input method sees the key next: a composition, or a dead key,
  // comes back through its signals instead of as a character here.
  GdkEvent* e = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(c));
  if (e && gtk_im_context_filter_keypress(v->im, e)) return TRUE;
  gboolean command = (state & (GDK_CONTROL_MASK | GDK_ALT_MASK)) != 0;
  if (ucs && !command) send_key(v, 3 /* CHAR */, mods, keyval, keycode, (guint16)ucs);
  return TRUE;
}

static void on_key_released(GtkEventControllerKey* c, guint keyval, guint keycode,
                            GdkModifierType state, gpointer data) {
  SearchView* v = data;
  GdkEvent* e = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(c));
  if (e) gtk_im_context_filter_keypress(v->im, e);
  send_key(v, 2 /* KEYUP */, cef_mods(state), keyval, keycode,
           (guint16)gdk_keyval_to_unicode(keyval));
}

static void on_im_commit(GtkIMContext* im, const char* text, gpointer data) {
  (void)im;
  SearchView* v = data;
  v->composing = FALSE;
  if (v->input.ime_commit) v->input.ime_commit(v->input.context, v->focus_layer, text);
}

static void on_im_preedit(GtkIMContext* im, gpointer data) {
  SearchView* v = data;
  char* text = NULL;
  int cursor = 0;
  gtk_im_context_get_preedit_string(im, &text, NULL, &cursor);
  v->composing = text && *text;
  if (v->input.ime_preedit)
    v->input.ime_preedit(v->input.context, v->focus_layer, text ? text : "", cursor);
  g_free(text);
}

static void on_focus_enter(GtkEventControllerFocus* c, gpointer data) {
  (void)c;
  SearchView* v = data;
  gtk_im_context_focus_in(v->im);
  if (v->input.focus) v->input.focus(v->input.context, v->focus_layer);
}

static void on_focus_leave(GtkEventControllerFocus* c, gpointer data) {
  (void)c;
  gtk_im_context_focus_out(SEARCH_VIEW(data)->im);
}

void search_view_set_input(SearchView* v, SearchViewInput input) { v->input = input; }

void search_view_focus_layer(SearchView* v, SearchLayer layer) {
  v->focus_layer = layer;
  gtk_widget_grab_focus(GTK_WIDGET(v));
  if (v->input.focus) v->input.focus(v->input.context, layer);
}

void search_view_set_cursor(SearchView* v, const char* name) {
  gtk_widget_set_cursor_from_name(GTK_WIDGET(v), name);
}

// ---------------------------------------------------------------------------
// The widget

static void search_view_size_allocate(GtkWidget* w, int width, int height, int baseline) {
  (void)baseline;
  SearchView* v = SEARCH_VIEW(w);
  double scale = gtk_widget_get_scale_factor(w);
  GtkNative* native = gtk_widget_get_native(w);
  GdkSurface* surface = native ? gtk_native_get_surface(native) : NULL;
  if (surface) scale = gdk_surface_get_scale(surface);  // fractional scales too
  if (width != v->last_w || height != v->last_h || scale != v->last_scale) {
    v->last_w = width;
    v->last_h = height;
    v->last_scale = scale;
    if (v->input.resized) v->input.resized(v->input.context, width, height, scale);
  }
}

static void search_view_dispose(GObject* o) {
  SearchView* v = SEARCH_VIEW(o);
  for (int i = 0; i < SEARCH_LAYER_COUNT; i++) {
    g_clear_object(&v->layers[i].texture);
    g_clear_object(&v->layers[i].popup);
  }
  g_clear_object(&v->grain_tile);
  g_clear_object(&v->wallpaper);
  g_clear_object(&v->wallpaper_blurred);
  g_clear_object(&v->background_settings);
  g_clear_object(&v->interface_settings);
  g_clear_object(&v->im);
  G_OBJECT_CLASS(search_view_parent_class)->dispose(o);
}

static void search_view_finalize(GObject* o) {
  SearchView* v = SEARCH_VIEW(o);
  g_array_unref(v->blur_regions);
  g_array_unref(v->drag_regions);
  g_array_unref(v->ui_regions);
  G_OBJECT_CLASS(search_view_parent_class)->finalize(o);
}

static void search_view_class_init(SearchViewClass* k) {
  G_OBJECT_CLASS(k)->dispose = search_view_dispose;
  G_OBJECT_CLASS(k)->finalize = search_view_finalize;
  GTK_WIDGET_CLASS(k)->snapshot = search_view_snapshot;
  GTK_WIDGET_CLASS(k)->size_allocate = search_view_size_allocate;
}

static GSettings* settings_if_present(const char* schema_id) {
  GSettingsSchemaSource* src = g_settings_schema_source_get_default();
  GSettingsSchema* schema = src ? g_settings_schema_source_lookup(src, schema_id, TRUE) : NULL;
  if (!schema) return NULL;
  g_settings_schema_unref(schema);
  return g_settings_new(schema_id);
}

static void search_view_init(SearchView* v) {
  GtkWidget* w = GTK_WIDGET(v);
  gtk_widget_set_focusable(w, TRUE);
  gtk_widget_set_hexpand(w, TRUE);
  gtk_widget_set_vexpand(w, TRUE);
  v->blur_regions = g_array_new(FALSE, FALSE, sizeof(double));
  v->drag_regions = g_array_new(FALSE, FALSE, sizeof(double));
  v->ui_regions = g_array_new(FALSE, FALSE, sizeof(double));
  v->blur_radius = 30;
  v->window_radius = 12;
  v->ground = (GdkRGBA){0.96, 0.96, 0.96, 1};
  v->focus_layer = SEARCH_LAYER_UI;
  v->pointer_layer = -1;
  v->grab_layer = -1;
  v->layers[SEARCH_LAYER_UI].visible = TRUE;

  v->background_settings = settings_if_present("org.gnome.desktop.background");
  v->interface_settings = settings_if_present("org.gnome.desktop.interface");
  if (v->background_settings)
    g_signal_connect(v->background_settings, "changed", G_CALLBACK(wallpaper_changed), v);
  if (v->interface_settings)
    g_signal_connect(v->interface_settings, "changed", G_CALLBACK(wallpaper_changed), v);

  GtkEventController* motion = gtk_event_controller_motion_new();
  g_signal_connect(motion, "motion", G_CALLBACK(on_motion), v);
  g_signal_connect(motion, "leave", G_CALLBACK(on_leave), v);
  gtk_widget_add_controller(w, motion);

  GtkGesture* click = gtk_gesture_click_new();
  gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
  g_signal_connect(click, "pressed", G_CALLBACK(on_pressed), v);
  g_signal_connect(click, "released", G_CALLBACK(on_released), v);
  gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(click));

  GtkEventController* scroll = gtk_event_controller_scroll_new(
      GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
  g_signal_connect(scroll, "scroll", G_CALLBACK(on_scroll), v);
  gtk_widget_add_controller(w, scroll);

  v->im = gtk_im_multicontext_new();
  gtk_im_context_set_client_widget(v->im, w);
  g_signal_connect(v->im, "commit", G_CALLBACK(on_im_commit), v);
  g_signal_connect(v->im, "preedit-changed", G_CALLBACK(on_im_preedit), v);

  GtkEventController* keys = gtk_event_controller_key_new();
  g_signal_connect(keys, "key-pressed", G_CALLBACK(on_key_pressed), v);
  g_signal_connect(keys, "key-released", G_CALLBACK(on_key_released), v);
  gtk_widget_add_controller(w, keys);

  GtkEventController* focus = gtk_event_controller_focus_new();
  g_signal_connect(focus, "enter", G_CALLBACK(on_focus_enter), v);
  g_signal_connect(focus, "leave", G_CALLBACK(on_focus_leave), v);
  gtk_widget_add_controller(w, focus);
}

gboolean search_view_save_png(SearchView* v, const char* path) {
  GtkWidget* w = GTK_WIDGET(v);
  GtkNative* native = gtk_widget_get_native(w);
  GskRenderer* renderer = native ? gtk_native_get_renderer(native) : NULL;
  if (!renderer) return FALSE;
  GtkSnapshot* s = gtk_snapshot_new();
  search_view_snapshot(w, s);
  GskRenderNode* node = gtk_snapshot_free_to_node(s);
  if (!node) return FALSE;
  graphene_rect_t all = GRAPHENE_RECT_INIT(0, 0, gtk_widget_get_width(w), gtk_widget_get_height(w));
  GdkTexture* t = gsk_renderer_render_texture(renderer, node, &all);
  gsk_render_node_unref(node);
  gboolean ok = gdk_texture_save_to_png(t, path);
  g_object_unref(t);
  return ok;
}

GtkWidget* search_view_new(void) { return g_object_new(SEARCH_TYPE_VIEW, NULL); }

// ---------------------------------------------------------------------------
// Asking the desktop for blur

typedef struct {
  struct wl_compositor* compositor;
  struct ext_background_effect_manager_v1* ext;
  guint32 ext_caps;
  struct org_kde_kwin_blur_manager* kde;
  struct ext_background_effect_surface_v1* ext_surface;
  struct org_kde_kwin_blur* kde_blur;
  struct wl_surface* surface;
  struct wl_event_queue* queue;
  GtkWindow* window;
} WaylandBlur;

static void ext_caps(void* data, struct ext_background_effect_manager_v1* m, uint32_t flags) {
  (void)m;
  ((WaylandBlur*)data)->ext_caps = flags;
}
static const struct ext_background_effect_manager_v1_listener ext_listener = {ext_caps};

static void reg_global(void* data, struct wl_registry* reg, uint32_t name,
                       const char* iface, uint32_t version) {
  WaylandBlur* wb = data;
  if (strcmp(iface, wl_compositor_interface.name) == 0) {
    wb->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, MIN(version, 4));
  } else if (strcmp(iface, ext_background_effect_manager_v1_interface.name) == 0) {
    wb->ext = wl_registry_bind(reg, name, &ext_background_effect_manager_v1_interface, 1);
    ext_background_effect_manager_v1_add_listener(wb->ext, &ext_listener, wb);
  } else if (strcmp(iface, org_kde_kwin_blur_manager_interface.name) == 0) {
    wb->kde = wl_registry_bind(reg, name, &org_kde_kwin_blur_manager_interface, 1);
  }
}
static void reg_remove(void* data, struct wl_registry* reg, uint32_t name) {
  (void)data;
  (void)reg;
  (void)name;
}
static const struct wl_registry_listener reg_listener = {reg_global, reg_remove};

// Only the window itself is blurred, not the shadow GTK draws around it.
static void wayland_blur_region(WaylandBlur* wb) {
  GtkNative* native = GTK_NATIVE(wb->window);
  double tx = 0, ty = 0;
  gtk_native_get_surface_transform(native, &tx, &ty);
  int w = gtk_widget_get_width(GTK_WIDGET(wb->window));
  int h = gtk_widget_get_height(GTK_WIDGET(wb->window));
  if (w <= 0 || h <= 0 || !wb->compositor) return;
  struct wl_region* region = wl_compositor_create_region(wb->compositor);
  wl_region_add(region, (int)tx, (int)ty, w, h);
  if (wb->ext_surface)
    ext_background_effect_surface_v1_set_blur_region(wb->ext_surface, region);
  if (wb->kde_blur) {
    org_kde_kwin_blur_set_region(wb->kde_blur, region);
    org_kde_kwin_blur_commit(wb->kde_blur);
  }
  wl_region_destroy(region);
  // Both take effect with the surface's next commit, which GTK makes when
  // it draws the next frame.
  gtk_widget_queue_draw(GTK_WIDGET(wb->window));
}

static void on_window_layout(GdkSurface* s, int w, int h, gpointer data) {
  (void)s;
  (void)w;
  (void)h;
  wayland_blur_region(data);
}

static SearchGlassMode wayland_request(GtkWindow* window) {
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  GdkSurface* surface = gtk_native_get_surface(GTK_NATIVE(window));
  struct wl_display* wl = gdk_wayland_display_get_wl_display(display);
  WaylandBlur* wb = g_new0(WaylandBlur, 1);
  wb->window = window;
  wb->surface = gdk_wayland_surface_get_wl_surface(surface);
  // A queue of our own, so GTK's never sees these objects' events.
  wb->queue = wl_display_create_queue(wl);
  struct wl_display* wrapped = wl_proxy_create_wrapper(wl);
  wl_proxy_set_queue((struct wl_proxy*)wrapped, wb->queue);
  struct wl_registry* reg = wl_display_get_registry(wrapped);
  wl_proxy_wrapper_destroy(wrapped);
  wl_registry_add_listener(reg, &reg_listener, wb);
  wl_display_roundtrip_queue(wl, wb->queue);
  wl_display_roundtrip_queue(wl, wb->queue);  // the managers' own events

  SearchGlassMode mode = SEARCH_GLASS_WALLPAPER;
  if (wb->ext && (wb->ext_caps & EXT_BACKGROUND_EFFECT_MANAGER_V1_CAPABILITY_BLUR)) {
    // GTK 4.24 asks for the blur itself, for a window whose CSS has a
    // backdrop-filter, and a surface may only have one background effect:
    // asking again is a protocol error that ends the connection. So from
    // 4.24 on GTK asks (search_window_request_blur's CSS), and before it
    // we do.
    if (gtk_get_minor_version() < 24)
      wb->ext_surface = ext_background_effect_manager_v1_get_background_effect(wb->ext, wb->surface);
    mode = SEARCH_GLASS_COMPOSITOR;
  } else if (wb->kde) {
    wb->kde_blur = org_kde_kwin_blur_manager_create(wb->kde, wb->surface);
    mode = SEARCH_GLASS_COMPOSITOR;
  } else if (g_getenv("HYPRLAND_INSTANCE_SIGNATURE")) {
    mode = SEARCH_GLASS_COMPOSITOR;  // Hyprland blurs see-through windows itself
  }
  if (wb->ext_surface || wb->kde_blur) {
    wayland_blur_region(wb);
    g_signal_connect(surface, "layout", G_CALLBACK(on_window_layout), wb);
  }
  wl_display_flush(wl);
  return mode;
}

static SearchGlassMode x11_request(GtkWindow* window) {
  const char* desktop = g_getenv("XDG_CURRENT_DESKTOP");
  if (!desktop || !strstr(desktop, "KDE")) return SEARCH_GLASS_WALLPAPER;
  GdkSurface* surface = gtk_native_get_surface(GTK_NATIVE(window));
  Display* dpy = gdk_x11_display_get_xdisplay(gtk_widget_get_display(GTK_WIDGET(window)));
  Window xid = gdk_x11_surface_get_xid(surface);
  Atom atom = XInternAtom(dpy, "_KDE_NET_WM_BLUR_BEHIND_REGION", False);
  // An empty region: the whole window.
  XChangeProperty(dpy, xid, atom, XA_CARDINAL, 32, PropModeReplace, NULL, 0);
  XFlush(dpy);
  return SEARCH_GLASS_COMPOSITOR;
}

SearchGlassMode search_window_request_blur(GtkWindow* window) {
  static GtkCssProvider* css;
  if (!css) {
    css = gtk_css_provider_new();
    // backdrop-filter on a window is how GTK 4.24+ asks the desktop to blur
    // behind it (ext-background-effect-v1); older GTK ignores it here.
    gtk_css_provider_load_from_string(css,
        "window.search-glass { background: transparent; }\n"
        "window.search-glass.desktop-blur { backdrop-filter: blur(30px); }");
    gtk_style_context_add_provider_for_display(gtk_widget_get_display(GTK_WIDGET(window)),
                                               GTK_STYLE_PROVIDER(css),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  }
  gtk_widget_add_css_class(GTK_WIDGET(window), "search-glass");
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  const char* forced = g_getenv("SEARCH_GLASS");  // compositor, wallpaper, off
  if (forced && g_str_equal(forced, "wallpaper")) window_glass_mode = SEARCH_GLASS_WALLPAPER;
  else if (forced && g_str_equal(forced, "off")) window_glass_mode = SEARCH_GLASS_OFF;
  else if (GDK_IS_WAYLAND_DISPLAY(display)) window_glass_mode = wayland_request(window);
  else if (GDK_IS_X11_DISPLAY(display)) window_glass_mode = x11_request(window);
  else window_glass_mode = SEARCH_GLASS_WALLPAPER;
  if (forced && g_str_equal(forced, "compositor")) window_glass_mode = SEARCH_GLASS_COMPOSITOR;
  if (window_glass_mode == SEARCH_GLASS_COMPOSITOR)
    gtk_widget_add_css_class(GTK_WIDGET(window), "desktop-blur");
  return window_glass_mode;
}
