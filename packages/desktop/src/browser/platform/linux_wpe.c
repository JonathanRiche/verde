/* VERDE_BROWSER_LINUX_WITH_FDO=0 (zig build -Dfdo=false) leaves out the legacy
 * wpebackend-fdo + EGL/GLES export path: the helper then needs only WPE WebKit and
 * wpe-platform (VERDE_BROWSER_LINUX_BACKEND=fdo reports a failure). */
#ifndef VERDE_BROWSER_LINUX_WITH_FDO
#define VERDE_BROWSER_LINUX_WITH_FDO 1
#endif
/* WPE WebKit built without its legacy libwpe API (ENABLE_WPE_LEGACY_API=OFF, e.g. Arch's
 * wpewebkit 2.54) has no WebKitWebViewBackend, so the fdo backend cannot exist. */
#if VERDE_BROWSER_LINUX_WITH_FDO && defined(__has_include)
#if !__has_include(<wpe/WebKitWebViewBackend.h>)
#undef VERDE_BROWSER_LINUX_WITH_FDO
#define VERDE_BROWSER_LINUX_WITH_FDO 0
#endif
#endif
#define GL_GLEXT_PROTOTYPES

#if VERDE_BROWSER_LINUX_WITH_FDO
#include <EGL/egl.h>
#endif
#include <gio/gio.h>
#if VERDE_BROWSER_LINUX_WITH_FDO
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#endif
#include <dlfcn.h>
#include <glib-object.h>
#include <glib.h>
#include <jsc/jsc.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#if VERDE_BROWSER_LINUX_WITH_FDO
#include <wpe/fdo.h>
#include <wpe/fdo-egl.h>
#endif
#include <wpe/webkit.h>
#include <libsoup/soup.h>
#include "frame_socket.h"
#include "linux_wpe_platform.h"

#define VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT 3
#define VERDE_BROWSER_LINUX_FRAME_BYTES_MAX (4096u * 2160u * 4u)
#define VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US 16666
#define VERDE_BROWSER_LINUX_IDLE_FRAME_MIN_INTERVAL_US 100000
#define VERDE_BROWSER_LINUX_FRAME_PRODUCTION_LEAD_MAX_US 16000
#define VERDE_BROWSER_LINUX_FRAME_TIMER_LEAD_US 750
#define VERDE_BROWSER_LINUX_CONTEXT_MENU_ITEM_MAX 96
#define VERDE_BROWSER_LINUX_FRAME_INTERVAL_SAMPLE_MAX 256
#define VERDE_BROWSER_LINUX_ASYNC_OVERFLOW_SCROLLING_FEATURE "AsyncOverflowScrolling"
#define VERDE_BROWSER_LINUX_PROCESS_SWAP_FEATURE "ProcessSwapOnCrossSiteNavigation"
/* WPE Platform API: WebKit reports per-frame damage to render_buffer only with this on. */
#define VERDE_BROWSER_LINUX_DAMAGE_FEATURE "PropagateDamagingInformation"
#define VERDE_BROWSER_LINUX_PRECISE_SCROLL_MULTIPLIER 2.5

#if WEBKIT_CHECK_VERSION(2, 52, 0)
#define VERDE_BROWSER_LINUX_HAS_CONTEXT_MENU_DETAILS 1
#else
#define VERDE_BROWSER_LINUX_HAS_CONTEXT_MENU_DETAILS 0
#endif

enum verde_browser_linux_event_kind {
    VERDE_BROWSER_LINUX_EVENT_OPENED = 1,
    VERDE_BROWSER_LINUX_EVENT_CLOSED = 2,
    VERDE_BROWSER_LINUX_EVENT_NAVIGATED = 3,
    VERDE_BROWSER_LINUX_EVENT_TITLE_CHANGED = 4,
    VERDE_BROWSER_LINUX_EVENT_DOCUMENT_LOADED = 5,
    VERDE_BROWSER_LINUX_EVENT_JS_MESSAGE = 6,
    VERDE_BROWSER_LINUX_EVENT_EVAL_RESULT = 7,
    VERDE_BROWSER_LINUX_EVENT_FAILED = 8,
    VERDE_BROWSER_LINUX_EVENT_CONTEXT_MENU = 9,
    VERDE_BROWSER_LINUX_EVENT_CONTEXT_MENU_DISMISSED = 10,
    VERDE_BROWSER_LINUX_EVENT_CURSOR_CHANGED = 11,
    VERDE_BROWSER_LINUX_EVENT_COOKIES_IMPORTED = 12,
    VERDE_BROWSER_LINUX_EVENT_PAINT_ACK = 13,
};

enum verde_browser_linux_modifier_bits {
    VERDE_BROWSER_LINUX_MOD_SHIFT = 1 << 0,
    VERDE_BROWSER_LINUX_MOD_CTRL = 1 << 1,
    VERDE_BROWSER_LINUX_MOD_ALT = 1 << 2,
    VERDE_BROWSER_LINUX_MOD_SUPER = 1 << 3,
};

static gboolean verde_browser_linux_wheel_delta_is_integral(double value) {
    double integral = 0.0;
    return fabs(modf(value, &integral)) < 0.000001;
}

/* Integral (notch) deltas are discrete wheel steps; fractional (touchpad) deltas are smooth. */
static gboolean verde_browser_linux_wheel_is_smooth(double delta_x, double delta_y) {
    return !(verde_browser_linux_wheel_delta_is_integral(delta_x) && verde_browser_linux_wheel_delta_is_integral(delta_y));
}

static double verde_browser_linux_wheel_delta_scale(gboolean smooth, double wheel_multiplier) {
    // WebKit reduces discrete WPE axis values to their sign, so use its
    // standard line-step distance before dispatching the scaled 2D delta.
    const double base_scale = smooth ? 96.0 : 40.0;
    return base_scale * wheel_multiplier;
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static enum wpe_input_axis_event_type verde_browser_linux_wheel_dispatch_type(void) {
    return (enum wpe_input_axis_event_type)(wpe_input_axis_event_type_motion_smooth | wpe_input_axis_event_type_mask_2d);
}
#endif

static uint32_t verde_browser_linux_wheel_axis(double delta_x, double delta_y) {
    return fabs(delta_y) >= fabs(delta_x) ? 0u : 1u;
}

static int32_t verde_browser_linux_wheel_value(double delta_x, double delta_y, double delta_scale) {
    const double axis_delta = verde_browser_linux_wheel_axis(delta_x, delta_y) == 0u ? delta_y : delta_x;
    return (int32_t)(axis_delta * delta_scale);
}

struct verde_browser_linux_event {
    int kind;
    char *payload;
};

struct verde_browser_linux_context_menu_item {
    char *label;
    WebKitContextMenuAction stock_action;
    GAction *action;
    GVariant *target;
    gboolean enabled;
    gboolean separator;
    gboolean submenu;
};

struct verde_browser_linux {
#if VERDE_BROWSER_LINUX_WITH_FDO
    struct wpe_view_backend_exportable_fdo *exportable;
    struct wpe_view_backend_exportable_fdo_egl_client export_client;
    struct wpe_view_backend *view_backend;
    WebKitWebViewBackend *webkit_backend;
#endif
    WebKitWebView *web_view;
    WebKitUserContentManager *content_manager;
    WebKitContextMenu *context_menu;
    WebKitOptionMenu *option_menu;
    struct verde_browser_linux_context_menu_item context_items[VERDE_BROWSER_LINUX_CONTEXT_MENU_ITEM_MAX];
    guint context_item_count;
    GQueue *events;
    char *cursor_shape;
    gboolean document_requested;
    gboolean document_committed;
    gboolean awaiting_load_start;

#if VERDE_BROWSER_LINUX_WITH_FDO
    EGLDisplay egl_display;
    EGLContext egl_context;
    EGLSurface egl_surface;
    GLuint texture;
    GLuint framebuffer;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC gl_egl_image_target_texture_2d;
#endif
    unsigned char *rgba_scratch;
    size_t rgba_scratch_len;
    unsigned char *deferred_bgra;
    size_t deferred_bgra_len;
    guint32 deferred_frame_width;
    guint32 deferred_frame_height;
    size_t deferred_frame_byte_len;
    gint64 deferred_frame_exported_at_us;
    gboolean deferred_frame_ready;

    unsigned char *frame_slots[VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT];
    gboolean frame_slots_ready[VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT];
    gboolean frame_slots_owned[VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT];
    guint64 frame_slot_sequences[VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT];
    guint8 frame_next_slot;
    guint64 frame_next_sequence;
    guint64 frame_ready_sequence;
    gint frame_ready_slot;
    gint frame_width;
    gint frame_height;
    gsize frame_byte_len;
    gboolean frame_dirty;
    gboolean frame_slots_failure_reported;
    gboolean frame_import_failure_reported;
    gint64 last_frame_published_us;
    gint64 frame_exported_at_us;
    gint64 frame_published_at_us;
    guint frame_complete_timer_id;
    gint64 frame_complete_deadline_us;
    gint64 frame_complete_dispatched_us;
    gint64 frame_production_lead_us;
    gboolean supports_bgra_read;

    guint64 metric_exported_frames;
    guint64 metric_delayed_exports;
    guint64 metric_deferred_exports;
    guint64 metric_dropped_exports;
    guint64 metric_published_frames;
    guint64 metric_frame_complete_scheduled;
    guint64 metric_frame_complete_fired;
    guint64 metric_frame_complete_deadline_misses;
    guint64 metric_slot_overwrites;
    guint64 metric_slot_contention;
    guint64 metric_slot_releases;
    gint64 metric_last_export_us;
    gint64 metric_last_report_us;
    guint metric_export_interval_count;
    gint64 metric_export_intervals_us[VERDE_BROWSER_LINUX_FRAME_INTERVAL_SAMPLE_MAX];

    gboolean visible;
    gboolean painting_paused;
    guint hidden_pause_timer_id;
    struct verde_browser_linux_paint_ack *paint_ack_pending;
    guint paint_ack_source_id;
    gint target_width;
    gint target_height;
    gdouble device_scale;
    guint pointer_modifiers;

    /* Zero-copy transport (frame_socket.c); NULL or shm mode = legacy readback. */
    struct vbf_socket *frame_socket;
    gboolean dmabuf_frame_dirty;
    guint64 dmabuf_frame_sequence;
    gint dmabuf_frame_width;
    gint dmabuf_frame_height;
    gint64 dmabuf_frame_exported_at_us;
    gint64 dmabuf_frame_published_at_us;
    guint64 metric_dmabuf_frames;

    /* WPE Platform API backend (default). NULL = legacy wpebackend-fdo
     * (VERDE_BROWSER_LINUX_BACKEND=fdo). */
    WPEDisplay *wpe_display;
    WPEView *wpe_view;
    /* Last frame handed to the GUI: wpe_view_buffer_rendered() is paced through the
     * frame-complete scheduler (it is what lets WebKit start the next frame). */
    WPEBuffer *rendered_pending;
    gboolean rendered_pending_release; /* SHM: copied out, release once rendered */
    gboolean explicit_sync;
    double pointer_x;
    double pointer_y;
    guint64 metric_damage_frames;
    guint64 metric_damage_rects;
    guint64 metric_damage_pixels;
    guint64 metric_frame_pixels;
};

int verde_browser_linux_set_bounds(struct verde_browser_linux *browser, int x, int y, int width, int height);

static gboolean verde_browser_linux_frame_log_enabled(void);

static gboolean verde_browser_linux_set_feature_enabled(WebKitSettings *settings, const char *identifier, gboolean enabled) {
    if (settings == NULL) return FALSE;
#if WEBKIT_CHECK_VERSION(2, 42, 0)
    WebKitFeatureList *features = webkit_settings_get_all_features();
    if (features == NULL) return FALSE;
    gboolean updated = FALSE;
    const gsize feature_count = webkit_feature_list_get_length(features);
    for (gsize index = 0; index < feature_count; index += 1) {
        WebKitFeature *feature = webkit_feature_list_get(features, index);
        if (feature == NULL || g_strcmp0(webkit_feature_get_identifier(feature), identifier) != 0) {
            continue;
        }
        webkit_settings_set_feature_enabled(settings, feature, enabled);
        updated = webkit_settings_get_feature_enabled(settings, feature) == enabled;
        break;
    }
    webkit_feature_list_unref(features);
    return updated;
#else
    (void)identifier;
    (void)enabled;
    return FALSE;
#endif
}

static gboolean verde_browser_linux_disable_process_swapping(WebKitSettings *settings) {
#if WEBKIT_CHECK_VERSION(2, 42, 0)
    // Avoid handing one legacy FDO exportable between site processes.
    return verde_browser_linux_set_feature_enabled(settings, VERDE_BROWSER_LINUX_PROCESS_SWAP_FEATURE, FALSE);
#else
    // Older WPE versions do not expose or enable this process-swapping feature.
    (void)settings;
    return TRUE;
#endif
}

static gboolean verde_browser_linux_disable_async_overflow_scrolling(WebKitSettings *settings) {
#if WEBKIT_CHECK_VERSION(2, 42, 0)
    // WebKit's asynchronous overflow layers are misplaced in legacy FDO
    // offscreen frames; keep overflow scrolling on the main rendering path.
    return verde_browser_linux_set_feature_enabled(settings, VERDE_BROWSER_LINUX_ASYNC_OVERFLOW_SCROLLING_FEATURE, FALSE);
#else
    (void)settings;
    return TRUE;
#endif
}

static gint64 verde_browser_linux_frame_min_interval_us(struct verde_browser_linux *browser, gint64 now_us) {
    (void)now_us;
    // WPE is damage driven: a static visible page does not export frames. Keep
    // producing/damaged visible pages at display cadence instead of degrading
    // real animations merely because the last input happened in the past.
    if (browser != NULL && browser->visible) return VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US;
    return VERDE_BROWSER_LINUX_IDLE_FRAME_MIN_INTERVAL_US;
}

static gint64 verde_browser_linux_completion_deadline_us(gint64 last_frame_us, gint64 now_us, gint64 interval_us, gint64 production_lead_us) {
    const gint64 requested_lead_us = production_lead_us + VERDE_BROWSER_LINUX_FRAME_TIMER_LEAD_US;
    const gint64 lead_us = CLAMP(requested_lead_us, 0, MIN(MAX(interval_us - 1, 0), VERDE_BROWSER_LINUX_FRAME_PRODUCTION_LEAD_MAX_US));
    return MAX(now_us, last_frame_us + interval_us - lead_us);
}

static void verde_browser_linux_note_frame_production_lead(struct verde_browser_linux *browser, gint64 now_us) {
    if (browser == NULL || browser->frame_complete_dispatched_us <= 0 || now_us <= browser->frame_complete_dispatched_us) return;
    const gint64 observed_us = now_us - browser->frame_complete_dispatched_us;
    browser->frame_complete_dispatched_us = 0;
    // A damage-free page can leave the last completion timestamp parked for
    // seconds. Do not treat that idle gap as frame-production latency when
    // input eventually damages the page again.
    if (observed_us > VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US * 2) return;
    const gint64 bounded_observed_us = MIN(observed_us, VERDE_BROWSER_LINUX_FRAME_PRODUCTION_LEAD_MAX_US);
    browser->frame_production_lead_us = browser->frame_production_lead_us == 0
        ? bounded_observed_us
        : (browser->frame_production_lead_us * 3 + bounded_observed_us) / 4;
}

static void verde_browser_linux_dispatch_frame_complete(struct verde_browser_linux *browser) {
    if (browser == NULL) return;
    if (browser->wpe_view != NULL) {
        WPEBuffer *buffer = browser->rendered_pending;
        if (buffer == NULL) return;
        browser->frame_complete_dispatched_us = g_get_monotonic_time();
        browser->rendered_pending = NULL;
        wpe_view_buffer_rendered(browser->wpe_view, buffer);
        if (browser->rendered_pending_release) wpe_view_buffer_released(browser->wpe_view, buffer);
        browser->rendered_pending_release = FALSE;
        g_object_unref(buffer);
        return;
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->exportable == NULL) return;
    browser->frame_complete_dispatched_us = g_get_monotonic_time();
    wpe_view_backend_exportable_fdo_dispatch_frame_complete(browser->exportable);
#endif
}

static gboolean verde_browser_linux_frame_complete_timer(gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    if (browser != NULL) {
        const gint64 now_us = g_get_monotonic_time();
        browser->frame_complete_timer_id = 0;
        browser->metric_frame_complete_fired += 1;
        if (browser->frame_complete_deadline_us > 0 && now_us - browser->frame_complete_deadline_us > 2000) {
            browser->metric_frame_complete_deadline_misses += 1;
        }
        browser->frame_complete_deadline_us = 0;
        verde_browser_linux_dispatch_frame_complete(browser);
    }
    return G_SOURCE_REMOVE;
}

static void verde_browser_linux_schedule_frame_complete_at(struct verde_browser_linux *browser, gint64 deadline_us) {
    if (browser == NULL) return;
    if (browser->frame_complete_timer_id != 0) {
        if (browser->frame_complete_deadline_us <= deadline_us) return;
        g_source_remove(browser->frame_complete_timer_id);
        browser->frame_complete_timer_id = 0;
    }
    const gint64 now_us = g_get_monotonic_time();
    if (deadline_us <= now_us) {
        browser->frame_complete_deadline_us = 0;
        browser->metric_frame_complete_fired += 1;
        verde_browser_linux_dispatch_frame_complete(browser);
        return;
    }
    const gint64 delay_us = deadline_us - now_us;
    guint delay_ms = (guint)((delay_us + 999) / 1000);
    if (delay_ms == 0) delay_ms = 1;
    browser->frame_complete_deadline_us = deadline_us;
    browser->frame_complete_timer_id = g_timeout_add(delay_ms, verde_browser_linux_frame_complete_timer, browser);
    browser->metric_frame_complete_scheduled += 1;
}

/* A hidden pane keeps painting briefly so MCP screenshots and agent actions
 * right after it leaves the screen still see a current frame. After this grace
 * WebKit is told the view is hidden: page timers and rAF throttle and no
 * frames are exported until the pane is shown or driven again. */
#define VERDE_BROWSER_LINUX_HIDDEN_PAINT_GRACE_MS 15000u

static gboolean verde_browser_linux_has_view(struct verde_browser_linux *browser) {
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->view_backend != NULL) return TRUE;
#endif
    return browser->wpe_view != NULL;
}

/* WebKit-side visibility: hidden views throttle timers/rAF and stop producing frames. */
static void verde_browser_linux_set_view_visible(struct verde_browser_linux *browser, gboolean visible) {
    if (browser->wpe_view != NULL) {
        wpe_view_set_visible(browser->wpe_view, visible);
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    else if (browser->view_backend != NULL) {
        if (visible) wpe_view_backend_add_activity_state(browser->view_backend, wpe_view_activity_state_visible | wpe_view_activity_state_in_window);
        else wpe_view_backend_remove_activity_state(browser->view_backend, wpe_view_activity_state_visible);
    }
#endif
}

static gboolean verde_browser_linux_hidden_pause_timer(gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    browser->hidden_pause_timer_id = 0;
    if (!browser->visible && !browser->painting_paused && verde_browser_linux_has_view(browser)) {
        browser->painting_paused = TRUE;
        verde_browser_linux_set_view_visible(browser, FALSE);
    }
    return G_SOURCE_REMOVE;
}

static void verde_browser_linux_schedule_hidden_pause(struct verde_browser_linux *browser) {
    if (browser->hidden_pause_timer_id != 0) g_source_remove(browser->hidden_pause_timer_id);
    browser->hidden_pause_timer_id = g_timeout_add(VERDE_BROWSER_LINUX_HIDDEN_PAINT_GRACE_MS, verde_browser_linux_hidden_pause_timer, browser);
}

/* Lets a paused hidden page paint again, e.g. when an agent drives it. */
static void verde_browser_linux_resume_painting(struct verde_browser_linux *browser) {
    if (browser == NULL || !browser->painting_paused || !verde_browser_linux_has_view(browser)) return;
    browser->painting_paused = FALSE;
    verde_browser_linux_set_view_visible(browser, TRUE);
    if (!browser->visible) verde_browser_linux_schedule_hidden_pause(browser);
}

static void verde_browser_linux_mark_active(struct verde_browser_linux *browser) {
    verde_browser_linux_resume_painting(browser);
    if (browser == NULL || browser->frame_complete_timer_id == 0) return;
    const gint64 now_us = g_get_monotonic_time();
    const gint64 active_deadline_us = verde_browser_linux_completion_deadline_us(
        browser->last_frame_published_us,
        now_us,
        VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US,
        browser->frame_production_lead_us
    );
    verde_browser_linux_schedule_frame_complete_at(browser, active_deadline_us);
}

static void verde_browser_linux_queue_event(struct verde_browser_linux *browser, int kind, const char *payload) {
    struct verde_browser_linux_event *event = g_new0(struct verde_browser_linux_event, 1);
    event->kind = kind;
    event->payload = payload != NULL ? g_strdup(payload) : NULL;
    g_queue_push_tail(browser->events, event);
}

static const char *verde_browser_linux_normalize_cursor_shape(const char *shape) {
    static const char *const shapes[] = {
        "default", "pointer", "text", "vertical_text", "crosshair", "wait", "progress", "help",
        "context_menu", "cell", "alias", "copy", "move", "grab", "grabbing", "no_drop",
        "not_allowed", "col_resize", "row_resize", "ew_resize", "ns_resize", "nwse_resize",
        "nesw_resize", "n_resize", "ne_resize", "e_resize", "se_resize", "s_resize", "sw_resize",
        "w_resize", "nw_resize", "all_scroll", "zoom_in", "zoom_out", "hidden", "custom",
    };
    if (shape == NULL) return "default";
    for (size_t index = 0; index < G_N_ELEMENTS(shapes); index += 1) {
        if (g_str_equal(shape, shapes[index])) return shapes[index];
    }
    return "default";
}

static void verde_browser_linux_queue_cursor(struct verde_browser_linux *browser, const char *shape) {
    if (browser == NULL) return;
    const char *normalized = verde_browser_linux_normalize_cursor_shape(shape);
    if (g_strcmp0(browser->cursor_shape, normalized) == 0) return;
    g_free(browser->cursor_shape);
    browser->cursor_shape = g_strdup(normalized);
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_CURSOR_CHANGED, browser->cursor_shape);
}

static gboolean verde_browser_linux_env_has_value(const char *name) {
    const char *value = getenv(name);
    return value != NULL && value[0] != '\0';
}

static gboolean verde_browser_linux_remote_inspector_configured(void) {
    return verde_browser_linux_env_has_value("WEBKIT_INSPECTOR_SERVER") ||
        verde_browser_linux_env_has_value("WEBKIT_INSPECTOR_HTTP_SERVER");
}

static char *verde_browser_linux_remote_inspector_uri(void) {
    const char *http_server = getenv("WEBKIT_INSPECTOR_HTTP_SERVER");
    if (http_server != NULL && http_server[0] != '\0') {
        return g_strdup_printf("http://%s", http_server);
    }

    const char *inspector_server = getenv("WEBKIT_INSPECTOR_SERVER");
    if (inspector_server != NULL && inspector_server[0] != '\0') {
        return g_strdup_printf("inspector://%s", inspector_server);
    }

    return NULL;
}

static void verde_browser_linux_open_remote_inspector(struct verde_browser_linux *browser) {
    char *uri = verde_browser_linux_remote_inspector_uri();
    if (uri == NULL) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "WPE remote inspector server is not configured.");
        return;
    }

    if (verde_browser_linux_frame_log_enabled()) {
        fprintf(stderr, "verde-browser-linux opening WPE inspector uri=%s\n", uri);
        fflush(stderr);
    }

    char *argv[] = { "xdg-open", uri, NULL };
    GError *error = NULL;
    if (!g_spawn_async(NULL, argv, NULL, G_SPAWN_SEARCH_PATH, NULL, NULL, NULL, &error)) {
        if (verde_browser_linux_frame_log_enabled() && error != NULL) {
            fprintf(stderr, "verde-browser-linux WPE inspector open failed: %s\n", error->message);
            fflush(stderr);
        }
        if (error != NULL) {
            verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, error->message);
            g_error_free(error);
        } else {
            verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to open WPE remote inspector.");
        }
    }
    g_free(uri);
}

static void verde_browser_linux_clear_context_items(struct verde_browser_linux *browser) {
    if (browser == NULL) return;
    for (guint index = 0; index < browser->context_item_count; index += 1) {
        struct verde_browser_linux_context_menu_item *item = &browser->context_items[index];
        g_clear_pointer(&item->label, g_free);
        if (item->action != NULL) {
            g_object_unref(item->action);
            item->action = NULL;
        }
        if (item->target != NULL) {
            g_variant_unref(item->target);
            item->target = NULL;
        }
    }
    browser->context_item_count = 0;
}

static void verde_browser_linux_clear_context_menu(struct verde_browser_linux *browser, gboolean notify) {
    if (browser == NULL) return;
    const gboolean had_menu = browser->context_menu != NULL || browser->option_menu != NULL || browser->context_item_count > 0;
    if (browser->option_menu != NULL) webkit_option_menu_close(browser->option_menu);
    g_clear_object(&browser->option_menu);
    g_clear_object(&browser->context_menu);
    verde_browser_linux_clear_context_items(browser);
    if (!had_menu) return;
    if (notify) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_CONTEXT_MENU_DISMISSED, NULL);
    }
}

static void verde_browser_linux_json_append_string(GString *json, const char *value) {
    g_string_append_c(json, '"');
    if (value != NULL) {
        for (const unsigned char *cursor = (const unsigned char *)value; *cursor != '\0'; cursor += 1) {
            switch (*cursor) {
            case '"':
                g_string_append(json, "\\\"");
                break;
            case '\\':
                g_string_append(json, "\\\\");
                break;
            case '\b':
                g_string_append(json, "\\b");
                break;
            case '\f':
                g_string_append(json, "\\f");
                break;
            case '\n':
                g_string_append(json, "\\n");
                break;
            case '\r':
                g_string_append(json, "\\r");
                break;
            case '\t':
                g_string_append(json, "\\t");
                break;
            default:
                if (*cursor < 0x20) {
                    g_string_append_printf(json, "\\u%04x", *cursor);
                } else {
                    g_string_append_c(json, (gchar)*cursor);
                }
                break;
            }
        }
    }
    g_string_append_c(json, '"');
}

static void verde_browser_linux_json_append_menu_label(GString *json, const char *value, gboolean preserve_underscores) {
    g_string_append_c(json, '"');
    if (value != NULL) {
        for (const unsigned char *cursor = (const unsigned char *)value; *cursor != '\0'; cursor += 1) {
            if (*cursor == '_' && !preserve_underscores) continue;
            switch (*cursor) {
            case '"':
                g_string_append(json, "\\\"");
                break;
            case '\\':
                g_string_append(json, "\\\\");
                break;
            case '\b':
                g_string_append(json, "\\b");
                break;
            case '\f':
                g_string_append(json, "\\f");
                break;
            case '\n':
                g_string_append(json, "\\n");
                break;
            case '\r':
                g_string_append(json, "\\r");
                break;
            case '\t':
                g_string_append(json, "\\t");
                break;
            default:
                if (*cursor < 0x20) {
                    g_string_append_printf(json, "\\u%04x", *cursor);
                } else {
                    g_string_append_c(json, (gchar)*cursor);
                }
                break;
            }
        }
    }
    g_string_append_c(json, '"');
}

static const char *verde_browser_linux_context_action_label(WebKitContextMenuAction action) {
    switch (action) {
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK: return "Open Link";
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW: return "Open Link in New Window";
    case WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_LINK_TO_DISK: return "Download Linked File";
    case WEBKIT_CONTEXT_MENU_ACTION_COPY_LINK_TO_CLIPBOARD: return "Copy Link";
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW: return "Open Image";
    case WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_IMAGE_TO_DISK: return "Download Image";
    case WEBKIT_CONTEXT_MENU_ACTION_COPY_IMAGE_TO_CLIPBOARD: return "Copy Image";
    case WEBKIT_CONTEXT_MENU_ACTION_GO_BACK: return "Back";
    case WEBKIT_CONTEXT_MENU_ACTION_GO_FORWARD: return "Forward";
    case WEBKIT_CONTEXT_MENU_ACTION_STOP: return "Stop";
    case WEBKIT_CONTEXT_MENU_ACTION_RELOAD: return "Reload";
    case WEBKIT_CONTEXT_MENU_ACTION_COPY: return "Copy";
    case WEBKIT_CONTEXT_MENU_ACTION_CUT: return "Cut";
    case WEBKIT_CONTEXT_MENU_ACTION_PASTE: return "Paste";
    case WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT: return "Inspect Element";
    default: return "Context Action";
    }
}

static gboolean verde_browser_linux_context_stock_action_is_supported(WebKitContextMenuAction action) {
    switch (action) {
    case WEBKIT_CONTEXT_MENU_ACTION_GO_BACK:
    case WEBKIT_CONTEXT_MENU_ACTION_GO_FORWARD:
    case WEBKIT_CONTEXT_MENU_ACTION_STOP:
    case WEBKIT_CONTEXT_MENU_ACTION_RELOAD:
    case WEBKIT_CONTEXT_MENU_ACTION_COPY:
    case WEBKIT_CONTEXT_MENU_ACTION_CUT:
    case WEBKIT_CONTEXT_MENU_ACTION_PASTE:
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT:
        return verde_browser_linux_remote_inspector_configured();
    default:
        return FALSE;
    }
}

static void verde_browser_linux_context_menu_get_position_compat(WebKitContextMenu *menu, gint *x, gint *y) {
    if (x != NULL) *x = 0;
    if (y != NULL) *y = 0;
#if VERDE_BROWSER_LINUX_HAS_CONTEXT_MENU_DETAILS
    (void)webkit_context_menu_get_position(menu, x, y);
#else
    (void)menu;
#endif
}

static const gchar *verde_browser_linux_context_menu_item_get_title_compat(WebKitContextMenuItem *item, WebKitContextMenuAction stock_action) {
#if VERDE_BROWSER_LINUX_HAS_CONTEXT_MENU_DETAILS
    const gchar *title = webkit_context_menu_item_get_title(item);
    if (title != NULL && title[0] != '\0') return title;
#else
    (void)item;
#endif
    return verde_browser_linux_context_action_label(stock_action);
}

static GVariant *verde_browser_linux_context_menu_item_get_target_compat(WebKitContextMenuItem *item) {
#if VERDE_BROWSER_LINUX_HAS_CONTEXT_MENU_DETAILS
    return webkit_context_menu_item_get_gaction_target(item);
#else
    (void)item;
    return NULL;
#endif
}

static void verde_browser_linux_context_menu_items_to_json(
    struct verde_browser_linux *browser,
    WebKitContextMenu *menu,
    GString *json,
    gboolean remote_inspector_configured
) {
    GList *items = webkit_context_menu_get_items(menu);
    gboolean first = TRUE;
    for (GList *node = items; node != NULL; node = node->next) {
        WebKitContextMenuItem *item = WEBKIT_CONTEXT_MENU_ITEM(node->data);
        if (item == NULL) continue;

        const gboolean separator = webkit_context_menu_item_is_separator(item);
        WebKitContextMenu *submenu = webkit_context_menu_item_get_submenu(item);
        GAction *action = webkit_context_menu_item_get_gaction(item);
        WebKitContextMenuAction stock_action = webkit_context_menu_item_get_stock_action(item);
        const gboolean inspect_setup_required = stock_action == WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT &&
            !remote_inspector_configured;
        const gchar *title = inspect_setup_required
            ? "Inspect Element (set WEBKIT_INSPECTOR_SERVER)"
            : verde_browser_linux_context_menu_item_get_title_compat(item, stock_action);
        const gboolean action_enabled = action != NULL && g_action_get_enabled(action);
        const gboolean has_submenu_items = submenu != NULL && webkit_context_menu_get_n_items(submenu) > 0;
        const gboolean stock_action_supported = stock_action == WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT
            ? remote_inspector_configured
            : verde_browser_linux_context_stock_action_is_supported(stock_action);
        const gboolean enabled = !separator && !inspect_setup_required &&
            (has_submenu_items || (submenu == NULL && (action_enabled || stock_action_supported)));

        // Decide whether the row can be represented before writing its comma.
        // This keeps skipped/overflow rows from leaving a trailing `,]` payload.
        if (browser == NULL || browser->context_item_count >= VERDE_BROWSER_LINUX_CONTEXT_MENU_ITEM_MAX) continue;
        const guint index = browser->context_item_count;
        struct verde_browser_linux_context_menu_item *stored = &browser->context_items[index];
        stored->label = g_strdup(title);
        stored->stock_action = stock_action;
        stored->action = action != NULL ? g_object_ref(action) : NULL;
        stored->target = verde_browser_linux_context_menu_item_get_target_compat(item);
        if (stored->target != NULL) stored->target = g_variant_ref(stored->target);
        stored->enabled = enabled;
        stored->separator = separator;
        stored->submenu = submenu != NULL;
        browser->context_item_count += 1;

        if (!first) g_string_append_c(json, ',');
        first = FALSE;
        g_string_append_printf(json, "{\"index\":%u,\"separator\":%s,\"enabled\":%s,\"submenu\":%s,\"label\":",
            index,
            separator ? "true" : "false",
            enabled ? "true" : "false",
            submenu != NULL ? "true" : "false");
        verde_browser_linux_json_append_menu_label(json, title, inspect_setup_required);
        if (submenu != NULL) {
            g_string_append(json, ",\"items\":[");
            verde_browser_linux_context_menu_items_to_json(browser, submenu, json, remote_inspector_configured);
            g_string_append_c(json, ']');
        }
        g_string_append_c(json, '}');
    }
}

static char *verde_browser_linux_context_menu_to_json_with_inspector(
    struct verde_browser_linux *browser,
    WebKitContextMenu *menu,
    gboolean remote_inspector_configured,
    const char *link_url
) {
    if (browser != NULL) verde_browser_linux_clear_context_items(browser);
    if (menu == NULL) return g_strdup("{\"x\":0,\"y\":0,\"items\":[]}");
    gint x = 0;
    gint y = 0;
    verde_browser_linux_context_menu_get_position_compat(menu, &x, &y);
    GString *json = g_string_new(NULL);
    g_string_append_printf(json, "{\"x\":%d,\"y\":%d,\"link_url\":", x, y);
    if (link_url != NULL && link_url[0] != '\0') {
        verde_browser_linux_json_append_string(json, link_url);
    } else {
        g_string_append(json, "null");
    }
    g_string_append(json, ",\"items\":[");
    verde_browser_linux_context_menu_items_to_json(browser, menu, json, remote_inspector_configured);
    g_string_append(json, "]}");
    return g_string_free(json, FALSE);
}

static char *verde_browser_linux_option_menu_to_json(
    struct verde_browser_linux *browser,
    WebKitOptionMenu *menu,
    WebKitRectangle *rectangle
) {
    if (browser != NULL) verde_browser_linux_clear_context_items(browser);
    const gint x = rectangle != NULL ? rectangle->x : 0;
    const gint y = rectangle != NULL ? rectangle->y + rectangle->height : 0;
    GString *json = g_string_new(NULL);
    g_string_append_printf(json, "{\"x\":%d,\"y\":%d,\"option_menu\":true,\"items\":[", x, y);

    const guint item_count = menu != NULL ? webkit_option_menu_get_n_items(menu) : 0;
    gboolean first = TRUE;
    for (guint index = 0; index < item_count && index < VERDE_BROWSER_LINUX_CONTEXT_MENU_ITEM_MAX; index += 1) {
        WebKitOptionMenuItem *item = webkit_option_menu_get_item(menu, index);
        if (item == NULL) continue;
        const gboolean group_label = webkit_option_menu_item_is_group_label(item);
        const gboolean enabled = webkit_option_menu_item_is_enabled(item) && !group_label;
        if (!first) g_string_append_c(json, ',');
        first = FALSE;
        g_string_append_printf(json, "{\"index\":%u,\"enabled\":%s,\"selected\":%s,\"label\":",
            index,
            enabled ? "true" : "false",
            webkit_option_menu_item_is_selected(item) ? "true" : "false");
        verde_browser_linux_json_append_string(json, webkit_option_menu_item_get_label(item));
        g_string_append_c(json, '}');
    }
    g_string_append(json, "]}");
    return g_string_free(json, FALSE);
}

#ifdef VERDE_BROWSER_LINUX_TESTING
static void verde_browser_linux_test_append_stock(WebKitContextMenu *menu, WebKitContextMenuAction action) {
    webkit_context_menu_append(menu, webkit_context_menu_item_new_from_stock_action(action));
}

char *verde_browser_linux_test_context_menu_payload(unsigned int scenario, int inspector_configured) {
    struct verde_browser_linux browser = {0};
    WebKitContextMenu *menu = webkit_context_menu_new();
    switch (scenario) {
    case 0:
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_GO_BACK);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_GO_FORWARD);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_STOP);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_RELOAD);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT);
        break;
    case 1:
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_LINK_TO_DISK);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_COPY_LINK_TO_CLIPBOARD);
        break;
    case 2:
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_IMAGE_TO_DISK);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_COPY_IMAGE_TO_CLIPBOARD);
        break;
    case 3:
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_CUT);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_COPY);
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_PASTE);
        break;
    case 4: {
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_COPY);
        webkit_context_menu_append(menu, webkit_context_menu_item_new_separator());
        verde_browser_linux_test_append_stock(menu, WEBKIT_CONTEXT_MENU_ACTION_PASTE);
        break;
    }
    case 5: {
        WebKitContextMenu *submenu = webkit_context_menu_new();
        verde_browser_linux_test_append_stock(submenu, WEBKIT_CONTEXT_MENU_ACTION_COPY);
        webkit_context_menu_append(menu, webkit_context_menu_item_new_with_submenu("More", submenu));
        g_object_unref(submenu);
        break;
    }
    default:
        break;
    }
    char *payload = verde_browser_linux_context_menu_to_json_with_inspector(
        &browser,
        menu,
        inspector_configured != 0,
        NULL
    );
    verde_browser_linux_clear_context_items(&browser);
    g_object_unref(menu);
    return payload;
}

int64_t verde_browser_linux_test_active_completion_deadline_us(int64_t last_frame_us, int64_t now_us) {
    return verde_browser_linux_completion_deadline_us(last_frame_us, now_us, VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US, 0);
}

int64_t verde_browser_linux_test_active_completion_deadline_with_lead_us(int64_t last_frame_us, int64_t now_us, int64_t production_lead_us) {
    return verde_browser_linux_completion_deadline_us(last_frame_us, now_us, VERDE_BROWSER_LINUX_ACTIVE_FRAME_MIN_INTERVAL_US, production_lead_us);
}

int64_t verde_browser_linux_test_updated_production_lead_us(int64_t existing_lead_us, int64_t dispatched_us, int64_t published_us) {
    struct verde_browser_linux browser = {0};
    browser.frame_production_lead_us = existing_lead_us;
    browser.frame_complete_dispatched_us = dispatched_us;
    verde_browser_linux_note_frame_production_lead(&browser, published_us);
    return browser.frame_production_lead_us;
}

int64_t verde_browser_linux_test_frame_interval_us(int visible) {
    struct verde_browser_linux browser = {0};
    browser.visible = visible != 0;
    return verde_browser_linux_frame_min_interval_us(&browser, 0);
}

int verde_browser_linux_test_disables_process_swapping(void) {
    WebKitSettings *settings = webkit_settings_new();
    if (settings == NULL) return 0;
    const gboolean disabled = verde_browser_linux_disable_process_swapping(settings);
    g_object_unref(settings);
    return disabled ? 1 : 0;
}

int verde_browser_linux_test_disables_async_overflow_scrolling(void) {
    WebKitSettings *settings = webkit_settings_new();
    if (settings == NULL) return 0;
    const gboolean disabled = verde_browser_linux_disable_async_overflow_scrolling(settings);
    g_object_unref(settings);
    return disabled ? 1 : 0;
}

int verde_browser_linux_test_wheel_event_is_smooth(double delta_x, double delta_y) {
    return verde_browser_linux_wheel_is_smooth(delta_x, delta_y) ? 1 : 0;
}

int verde_browser_linux_test_wheel_uses_smooth_2d(void) {
#if VERDE_BROWSER_LINUX_WITH_FDO
    const enum wpe_input_axis_event_type event_type = verde_browser_linux_wheel_dispatch_type();
    return (event_type & wpe_input_axis_event_type_mask_2d) != 0 &&
        (event_type & (wpe_input_axis_event_type_mask_2d - 1)) == wpe_input_axis_event_type_motion_smooth;
#else
    /* Only WPE Platform scroll events, which always carry precise 2D deltas. */
    return 1;
#endif
}

double verde_browser_linux_test_wheel_delta_scale(double delta_x, double delta_y, double wheel_multiplier) {
    return verde_browser_linux_wheel_delta_scale(verde_browser_linux_wheel_is_smooth(delta_x, delta_y), wheel_multiplier);
}

unsigned int verde_browser_linux_test_wheel_axis(double delta_x, double delta_y) {
    return verde_browser_linux_wheel_axis(delta_x, delta_y);
}

int32_t verde_browser_linux_test_wheel_value(double delta_x, double delta_y, double wheel_multiplier) {
    const gboolean smooth = verde_browser_linux_wheel_is_smooth(delta_x, delta_y);
    return verde_browser_linux_wheel_value(delta_x, delta_y, verde_browser_linux_wheel_delta_scale(smooth, wheel_multiplier));
}
#endif

static gboolean verde_browser_linux_frame_log_enabled(void) {
    const char *value = getenv("VERDE_BROWSER_FRAME_LOG");
    return value != NULL && strcmp(value, "1") == 0;
}

static int verde_browser_linux_compare_i64(const void *left, const void *right) {
    const gint64 a = *(const gint64 *)left;
    const gint64 b = *(const gint64 *)right;
    return (a > b) - (a < b);
}

static gint64 verde_browser_linux_percentile_us(const gint64 *sorted, guint count, guint percentile) {
    if (count == 0) return 0;
    const guint index = (guint)(((guint64)(count - 1) * percentile) / 100u);
    return sorted[index];
}

static void verde_browser_linux_note_export(struct verde_browser_linux *browser, gint64 now_us) {
    if (browser == NULL) return;
    browser->metric_exported_frames += 1;
    if (browser->metric_last_export_us > 0 &&
        browser->metric_export_interval_count < VERDE_BROWSER_LINUX_FRAME_INTERVAL_SAMPLE_MAX) {
        browser->metric_export_intervals_us[browser->metric_export_interval_count++] = now_us - browser->metric_last_export_us;
    }
    browser->metric_last_export_us = now_us;
}

static void verde_browser_linux_maybe_log_frame_metrics(struct verde_browser_linux *browser, gint64 now_us) {
    if (browser == NULL || !verde_browser_linux_frame_log_enabled()) return;
    if (browser->metric_last_report_us != 0 && now_us - browser->metric_last_report_us < G_USEC_PER_SEC) return;
    browser->metric_last_report_us = now_us;

    gint64 sorted[VERDE_BROWSER_LINUX_FRAME_INTERVAL_SAMPLE_MAX];
    const guint sample_count = browser->metric_export_interval_count;
    if (sample_count > 0) {
        memcpy(sorted, browser->metric_export_intervals_us, sample_count * sizeof(gint64));
        qsort(sorted, sample_count, sizeof(gint64), verde_browser_linux_compare_i64);
    }
    fprintf(stderr,
        "verde-browser-linux WPE metrics exported=%" G_GUINT64_FORMAT
        " published=%" G_GUINT64_FORMAT
        " delayed=%" G_GUINT64_FORMAT
        " deferred=%" G_GUINT64_FORMAT
        " dropped=%" G_GUINT64_FORMAT
        " complete_scheduled=%" G_GUINT64_FORMAT
        " complete_fired=%" G_GUINT64_FORMAT
        " deadline_missed=%" G_GUINT64_FORMAT
        " slot_overwrite=%" G_GUINT64_FORMAT
        " slot_contention=%" G_GUINT64_FORMAT
        " slot_release=%" G_GUINT64_FORMAT
        " production_lead_us=%" G_GINT64_FORMAT
        " interval_p50_us=%" G_GINT64_FORMAT
        " interval_p95_us=%" G_GINT64_FORMAT
        " interval_p99_us=%" G_GINT64_FORMAT "\n",
        browser->metric_exported_frames,
        browser->metric_published_frames,
        browser->metric_delayed_exports,
        browser->metric_deferred_exports,
        browser->metric_dropped_exports,
        browser->metric_frame_complete_scheduled,
        browser->metric_frame_complete_fired,
        browser->metric_frame_complete_deadline_misses,
        browser->metric_slot_overwrites,
        browser->metric_slot_contention,
        browser->metric_slot_releases,
        browser->frame_production_lead_us,
        verde_browser_linux_percentile_us(sorted, sample_count, 50),
        verde_browser_linux_percentile_us(sorted, sample_count, 95),
        verde_browser_linux_percentile_us(sorted, sample_count, 99));
    fflush(stderr);
    browser->metric_export_interval_count = 0;
}

static guint32 verde_browser_linux_now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (guint32)((ts.tv_sec * 1000u) + (ts.tv_nsec / 1000000u));
}

static gboolean verde_browser_linux_read_frame_fd(guint index, int *fd) {
    char name[64];
    snprintf(name, sizeof(name), "VERDE_BROWSER_LINUX_FRAME%u_FD", index);
    const char *value = getenv(name);
    if (value == NULL || value[0] == '\0') return FALSE;
    char *end = NULL;
    long parsed = strtol(value, &end, 10);
    if (end == value || *end != '\0' || parsed < 0) return FALSE;
    *fd = (int)parsed;
    return TRUE;
}

static gboolean verde_browser_linux_shared_frames_enabled(struct verde_browser_linux *browser) {
    if (browser == NULL) return FALSE;
    for (guint index = 0; index < VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT; index += 1) {
        if (!browser->frame_slots_ready[index] || browser->frame_slots[index] == NULL) return FALSE;
    }
    return TRUE;
}

static void verde_browser_linux_map_frame_slots(struct verde_browser_linux *browser) {
    if (browser == NULL) return;
    for (guint index = 0; index < VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT; index += 1) {
        int fd = -1;
        if (!verde_browser_linux_read_frame_fd(index, &fd)) return;
        void *mapping = mmap(NULL, VERDE_BROWSER_LINUX_FRAME_BYTES_MAX, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (mapping == MAP_FAILED) {
            browser->frame_slots[index] = NULL;
            browser->frame_slots_ready[index] = FALSE;
            return;
        }
        browser->frame_slots[index] = mapping;
        browser->frame_slots_ready[index] = TRUE;
    }
}

static void verde_browser_linux_unmap_frame_slots(struct verde_browser_linux *browser) {
    if (browser == NULL) return;
    for (guint index = 0; index < VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT; index += 1) {
        if (!browser->frame_slots_ready[index] || browser->frame_slots[index] == NULL) continue;
        munmap(browser->frame_slots[index], VERDE_BROWSER_LINUX_FRAME_BYTES_MAX);
        browser->frame_slots[index] = NULL;
        browser->frame_slots_ready[index] = FALSE;
    }
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static gboolean verde_browser_linux_init_egl(struct verde_browser_linux *browser) {
    browser->egl_display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (browser->egl_display == EGL_NO_DISPLAY) return FALSE;
    if (!eglInitialize(browser->egl_display, NULL, NULL)) return FALSE;
    if (!wpe_fdo_initialize_for_egl_display(browser->egl_display)) return FALSE;

    const EGLint config_attributes[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE,
    };
    EGLConfig config = NULL;
    EGLint config_count = 0;
    if (!eglChooseConfig(browser->egl_display, config_attributes, &config, 1, &config_count) || config_count == 0) return FALSE;

    const EGLint surface_attributes[] = {
        EGL_WIDTH, 1,
        EGL_HEIGHT, 1,
        EGL_NONE,
    };
    browser->egl_surface = eglCreatePbufferSurface(browser->egl_display, config, surface_attributes);
    if (browser->egl_surface == EGL_NO_SURFACE) return FALSE;

    const EGLint context_attributes[] = {
        EGL_CONTEXT_CLIENT_VERSION, 2,
        EGL_NONE,
    };
    browser->egl_context = eglCreateContext(browser->egl_display, config, EGL_NO_CONTEXT, context_attributes);
    if (browser->egl_context == EGL_NO_CONTEXT) return FALSE;
    if (!eglMakeCurrent(browser->egl_display, browser->egl_surface, browser->egl_surface, browser->egl_context)) return FALSE;

    glGenTextures(1, &browser->texture);
    browser->gl_egl_image_target_texture_2d = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (browser->gl_egl_image_target_texture_2d == NULL) return FALSE;
    glBindTexture(GL_TEXTURE_2D, browser->texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glGenFramebuffers(1, &browser->framebuffer);
    const char *extensions = (const char *)glGetString(GL_EXTENSIONS);
    browser->supports_bgra_read = extensions != NULL && strstr(extensions, "GL_EXT_read_format_bgra") != NULL;
    return browser->texture != 0 && browser->framebuffer != 0;
}

static void verde_browser_linux_deinit_egl(struct verde_browser_linux *browser) {
    if (browser == NULL || browser->egl_display == EGL_NO_DISPLAY) return;
    eglMakeCurrent(browser->egl_display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    if (browser->framebuffer != 0) glDeleteFramebuffers(1, &browser->framebuffer);
    if (browser->texture != 0) glDeleteTextures(1, &browser->texture);
    if (browser->egl_context != EGL_NO_CONTEXT) eglDestroyContext(browser->egl_display, browser->egl_context);
    if (browser->egl_surface != EGL_NO_SURFACE) eglDestroySurface(browser->egl_display, browser->egl_surface);
    eglTerminate(browser->egl_display);
    browser->egl_display = EGL_NO_DISPLAY;
    browser->egl_context = EGL_NO_CONTEXT;
    browser->egl_surface = EGL_NO_SURFACE;
}

#endif

enum verde_browser_linux_frame_export_result {
    VERDE_BROWSER_LINUX_FRAME_EXPORT_OK,
    VERDE_BROWSER_LINUX_FRAME_EXPORT_DEFERRED,
    VERDE_BROWSER_LINUX_FRAME_EXPORT_DROPPED,
    VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED,
};

static gint verde_browser_linux_acquire_frame_slot(struct verde_browser_linux *browser, size_t byte_len) {
    if (browser == NULL) return -1;
    if (!verde_browser_linux_shared_frames_enabled(browser) || byte_len > VERDE_BROWSER_LINUX_FRAME_BYTES_MAX) {
        if (!browser->frame_slots_failure_reported) {
            verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "WPE frame slots are unavailable or too small.");
            browser->frame_slots_failure_reported = TRUE;
        }
        return -1;
    }
    browser->frame_slots_failure_reported = FALSE;

    // A frame replaced before the helper emits its metadata was never visible
    // to the desktop and can be reclaimed locally. Published slots remain
    // producer-owned until the desktop acknowledges their sequence.
    if (browser->frame_dirty && browser->frame_ready_slot >= 0) {
        const guint previous = (guint)browser->frame_ready_slot;
        browser->frame_slots_owned[previous] = FALSE;
        browser->frame_slot_sequences[previous] = 0;
        browser->frame_dirty = FALSE;
        browser->metric_slot_overwrites += 1;
    }

    for (guint offset = 0; offset < VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT; offset += 1) {
        const guint frame_slot = (browser->frame_next_slot + offset) % VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT;
        if (browser->frame_slots_owned[frame_slot]) continue;
        browser->frame_next_slot = (guint8)((frame_slot + 1) % VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT);
        return (gint)frame_slot;
    }
    browser->metric_slot_contention += 1;
    return -2;
}

static void verde_browser_linux_publish_frame_slot(
    struct verde_browser_linux *browser,
    gint frame_slot,
    guint32 width,
    guint32 height,
    size_t byte_len,
    gint64 exported_at_us
) {
    const guint64 sequence = ++browser->frame_next_sequence;
    browser->frame_slots_owned[frame_slot] = TRUE;
    browser->frame_slot_sequences[frame_slot] = sequence;
    browser->frame_ready_sequence = sequence;
    browser->frame_ready_slot = frame_slot;
    browser->frame_width = (gint)width;
    browser->frame_height = (gint)height;
    browser->frame_byte_len = byte_len;
    browser->frame_exported_at_us = exported_at_us;
    browser->frame_published_at_us = g_get_monotonic_time();
    browser->last_frame_published_us = browser->frame_published_at_us;
    browser->frame_dirty = TRUE;
    browser->metric_published_frames += 1;
}

static unsigned char *verde_browser_linux_prepare_deferred_frame(
    struct verde_browser_linux *browser,
    size_t byte_len
) {
    if (browser->deferred_bgra_len < byte_len) {
        unsigned char *next = g_realloc(browser->deferred_bgra, byte_len);
        if (next == NULL) return NULL;
        browser->deferred_bgra = next;
        browser->deferred_bgra_len = byte_len;
    }
    return browser->deferred_bgra;
}

static void verde_browser_linux_retain_deferred_frame(
    struct verde_browser_linux *browser,
    guint32 width,
    guint32 height,
    size_t byte_len,
    gint64 exported_at_us
) {
    browser->deferred_frame_width = width;
    browser->deferred_frame_height = height;
    browser->deferred_frame_byte_len = byte_len;
    browser->deferred_frame_exported_at_us = exported_at_us;
    browser->deferred_frame_ready = TRUE;
    browser->metric_deferred_exports += 1;
}

static gboolean verde_browser_linux_publish_deferred_frame(
    struct verde_browser_linux *browser,
    guint frame_slot
) {
    if (!browser->deferred_frame_ready || browser->deferred_bgra == NULL) return FALSE;
    if (!browser->frame_slots_ready[frame_slot] || browser->frame_slots[frame_slot] == NULL) return FALSE;
    if (browser->deferred_frame_byte_len > VERDE_BROWSER_LINUX_FRAME_BYTES_MAX) return FALSE;

    memcpy(browser->frame_slots[frame_slot], browser->deferred_bgra, browser->deferred_frame_byte_len);
    browser->deferred_frame_ready = FALSE;
    verde_browser_linux_publish_frame_slot(
        browser,
        (gint)frame_slot,
        browser->deferred_frame_width,
        browser->deferred_frame_height,
        browser->deferred_frame_byte_len,
        browser->deferred_frame_exported_at_us
    );
    return TRUE;
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static enum verde_browser_linux_frame_export_result verde_browser_linux_export_egl_image(
    struct verde_browser_linux *browser,
    struct wpe_fdo_egl_exported_image *image,
    gint64 exported_at_us
) {
    if (browser == NULL || image == NULL) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    const guint32 width = wpe_fdo_egl_exported_image_get_width(image);
    const guint32 height = wpe_fdo_egl_exported_image_get_height(image);
    const size_t byte_len = (size_t)width * (size_t)height * 4u;
    if (width == 0 || height == 0 || byte_len > VERDE_BROWSER_LINUX_FRAME_BYTES_MAX) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    const gint frame_slot = verde_browser_linux_acquire_frame_slot(browser, byte_len);
    if (frame_slot < 0 && frame_slot != -2) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;

    if (!eglMakeCurrent(browser->egl_display, browser->egl_surface, browser->egl_surface, browser->egl_context)) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    glBindTexture(GL_TEXTURE_2D, browser->texture);
    browser->gl_egl_image_target_texture_2d(GL_TEXTURE_2D, wpe_fdo_egl_exported_image_get_egl_image(image));
    glBindFramebuffer(GL_FRAMEBUFFER, browser->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, browser->texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    glViewport(0, 0, (GLsizei)width, (GLsizei)height);

    unsigned char *bgra = frame_slot == -2
        ? verde_browser_linux_prepare_deferred_frame(browser, byte_len)
        : browser->frame_slots[frame_slot];
    if (bgra == NULL) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    gboolean read_directly = FALSE;
    // SDL_GPU exposes no portable external EGLImage/dmabuf texture import API.
    // Reading BGRA directly into the shared slot or retained frame buffer is
    // therefore the supported path; retain RGBA+swizzle as a fallback.
    if (browser->supports_bgra_read) {
        while (glGetError() != GL_NO_ERROR) {}
        glReadPixels(0, 0, (GLsizei)width, (GLsizei)height, GL_BGRA_EXT, GL_UNSIGNED_BYTE, bgra);
        read_directly = glGetError() == GL_NO_ERROR;
        if (!read_directly) browser->supports_bgra_read = FALSE;
    }
    if (!read_directly) {
        while (glGetError() != GL_NO_ERROR) {}
        if (browser->rgba_scratch_len < byte_len) {
            unsigned char *next = g_realloc(browser->rgba_scratch, byte_len);
            if (next == NULL) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
            browser->rgba_scratch = next;
            browser->rgba_scratch_len = byte_len;
        }
        glReadPixels(0, 0, (GLsizei)width, (GLsizei)height, GL_RGBA, GL_UNSIGNED_BYTE, browser->rgba_scratch);
        if (glGetError() != GL_NO_ERROR) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
        for (size_t index = 0; index < (size_t)width * (size_t)height; index += 1) {
            const size_t pixel = index * 4u;
            bgra[pixel + 0] = browser->rgba_scratch[pixel + 2];
            bgra[pixel + 1] = browser->rgba_scratch[pixel + 1];
            bgra[pixel + 2] = browser->rgba_scratch[pixel + 0];
            bgra[pixel + 3] = 255;
        }
    }

    if (frame_slot == -2) {
        verde_browser_linux_retain_deferred_frame(browser, width, height, byte_len, exported_at_us);
        browser->frame_import_failure_reported = FALSE;
        return VERDE_BROWSER_LINUX_FRAME_EXPORT_DEFERRED;
    }

    // A newly published frame is newer than any retained contention frame.
    browser->deferred_frame_ready = FALSE;
    verde_browser_linux_publish_frame_slot(browser, frame_slot, width, height, byte_len, exported_at_us);
    browser->frame_import_failure_reported = FALSE;
    return VERDE_BROWSER_LINUX_FRAME_EXPORT_OK;
}

static void verde_browser_linux_export_raw_egl_image(void *data, EGLImageKHR image) {
    struct verde_browser_linux *browser = data;
    (void)browser;
    (void)image;
}

/* The GUI finished sampling a zero-copy frame: WebKit may reuse the buffer. */
static void verde_browser_linux_release_held_image(void *user, void *held_image, int release_fence) {
    struct verde_browser_linux *browser = user;
    if (release_fence >= 0) close(release_fence); /* fdo: never forwarded */
    if (browser == NULL || browser->exportable == NULL || held_image == NULL) return;
    wpe_view_backend_exportable_fdo_egl_dispatch_release_exported_image(browser->exportable, held_image);
    browser->metric_slot_releases += 1;
}

#endif

static void verde_browser_linux_note_dmabuf_published(struct verde_browser_linux *browser, guint64 sequence, guint32 width, guint32 height, gint64 exported_at_us);

#if VERDE_BROWSER_LINUX_WITH_FDO
/* Sends the frame's dma-buf to the GUI instead of reading it back. FALSE = use readback. */
static gboolean verde_browser_linux_export_dmabuf(struct verde_browser_linux *browser, struct wpe_fdo_egl_exported_image *image, gint64 exported_at_us) {
    if (!vbf_socket_dmabuf_active(browser->frame_socket)) return FALSE;
    const guint32 width = wpe_fdo_egl_exported_image_get_width(image);
    const guint32 height = wpe_fdo_egl_exported_image_get_height(image);
    if (width == 0 || height == 0) return FALSE;
    const guint64 sequence = browser->frame_next_sequence + 1;
    if (!vbf_socket_send_frame(browser->frame_socket, wpe_fdo_egl_exported_image_get_egl_image(image), image, width, height,
            sequence, (uint64_t)MAX(exported_at_us, 0) * 1000u)) return FALSE;
    verde_browser_linux_note_dmabuf_published(browser, sequence, width, height, exported_at_us);
    return TRUE;
}

#endif

static void verde_browser_linux_note_dmabuf_published(struct verde_browser_linux *browser, guint64 sequence, guint32 width, guint32 height, gint64 exported_at_us) {
    browser->frame_next_sequence = sequence;
    browser->dmabuf_frame_dirty = TRUE;
    browser->dmabuf_frame_sequence = sequence;
    browser->dmabuf_frame_width = (gint)width;
    browser->dmabuf_frame_height = (gint)height;
    browser->dmabuf_frame_exported_at_us = exported_at_us;
    browser->dmabuf_frame_published_at_us = g_get_monotonic_time();
    browser->last_frame_published_us = browser->dmabuf_frame_published_at_us;
    browser->frame_published_at_us = browser->dmabuf_frame_published_at_us;
    browser->metric_published_frames += 1;
    browser->metric_dmabuf_frames += 1;
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static void verde_browser_linux_export_fdo_egl_image(void *data, struct wpe_fdo_egl_exported_image *image) {
    struct verde_browser_linux *browser = data;
    if (browser == NULL || image == NULL) return;
    const gint64 now_us = g_get_monotonic_time();
    verde_browser_linux_note_export(browser, now_us);
    const gint64 min_interval_us = verde_browser_linux_frame_min_interval_us(browser, now_us);
    if (verde_browser_linux_export_dmabuf(browser, image, now_us)) {
        /* Zero-copy: the image is held until the GUI's RELEASE; pacing is unchanged. */
        verde_browser_linux_note_frame_production_lead(browser, browser->frame_published_at_us);
        verde_browser_linux_schedule_frame_complete_at(browser, verde_browser_linux_completion_deadline_us(
            browser->last_frame_published_us,
            now_us,
            min_interval_us,
            browser->frame_production_lead_us
        ));
        browser->frame_import_failure_reported = FALSE;
        if (verde_browser_linux_frame_log_enabled()) {
            fprintf(stderr, "verde-browser-linux WPE frame seq=%" G_GUINT64_FORMAT " dmabuf size=%dx%d held=%u\n",
                browser->dmabuf_frame_sequence, browser->dmabuf_frame_width, browser->dmabuf_frame_height,
                vbf_socket_held_count(browser->frame_socket));
            fflush(stderr);
        }
        verde_browser_linux_maybe_log_frame_metrics(browser, now_us);
        return;
    }
    // Pace the next frame through completion below, never discard this damage.
    // A static page may not export another frame after an automated mutation.
    const enum verde_browser_linux_frame_export_result result = verde_browser_linux_export_egl_image(browser, image, now_us);
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_OK) {
        // Include EGL readback/publication work in the lead so dispatch occurs
        // early enough for the completed frame—not just the callback—to land
        // on the intended refresh interval.
        verde_browser_linux_note_frame_production_lead(browser, browser->frame_published_at_us);
    }
    wpe_view_backend_exportable_fdo_egl_dispatch_release_exported_image(browser->exportable, image);
    verde_browser_linux_schedule_frame_complete_at(browser, verde_browser_linux_completion_deadline_us(
        browser->last_frame_published_us,
        now_us,
        min_interval_us,
        browser->frame_production_lead_us
    ));
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_DROPPED) {
        browser->metric_dropped_exports += 1;
    }
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED) {
        if (!browser->frame_import_failure_reported) {
            verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to import WPE EGL frame.");
            browser->frame_import_failure_reported = TRUE;
        }
        verde_browser_linux_maybe_log_frame_metrics(browser, now_us);
        return;
    }
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_OK && verde_browser_linux_frame_log_enabled()) {
        fprintf(stderr, "verde-browser-linux WPE frame seq=%" G_GUINT64_FORMAT " shared_slot=%d size=%dx%d bytes=%zu exported_us=%" G_GINT64_FORMAT " published_us=%" G_GINT64_FORMAT "\n",
            browser->frame_ready_sequence,
            browser->frame_ready_slot,
            browser->frame_width,
            browser->frame_height,
            (size_t)browser->frame_byte_len,
            browser->frame_exported_at_us,
            browser->frame_published_at_us);
        fflush(stderr);
    }
    verde_browser_linux_maybe_log_frame_metrics(browser, now_us);
}

static void verde_browser_linux_export_shm_buffer(void *data, struct wpe_fdo_shm_exported_buffer *buffer) {
    struct verde_browser_linux *browser = data;
    wpe_view_backend_exportable_fdo_egl_dispatch_release_shm_exported_buffer(browser->exportable, buffer);
    const gint64 now_us = g_get_monotonic_time();
    verde_browser_linux_schedule_frame_complete_at(browser, now_us + verde_browser_linux_frame_min_interval_us(browser, now_us));
}

#endif

/* ---- WPE Platform API frames ------------------------------------------------------------ */

/* Copies a CPU frame (BGRA rows, any stride) into a shm slot, or retains it while every
 * slot is held by the GUI. */
static enum verde_browser_linux_frame_export_result verde_browser_linux_publish_pixels(
    struct verde_browser_linux *browser,
    const guint8 *pixels,
    gsize stride,
    guint32 width,
    guint32 height,
    gint64 exported_at_us
) {
    const size_t row = (size_t)width * 4u;
    const size_t byte_len = row * (size_t)height;
    if (pixels == NULL || width == 0 || height == 0 || stride < row || byte_len > VERDE_BROWSER_LINUX_FRAME_BYTES_MAX) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    const gint frame_slot = verde_browser_linux_acquire_frame_slot(browser, byte_len);
    if (frame_slot < 0 && frame_slot != -2) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    unsigned char *bgra = frame_slot == -2 ? verde_browser_linux_prepare_deferred_frame(browser, byte_len) : browser->frame_slots[frame_slot];
    if (bgra == NULL) return VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
    if (stride == row) {
        memcpy(bgra, pixels, byte_len);
    } else {
        for (guint32 y = 0; y < height; y += 1) memcpy(bgra + row * y, pixels + stride * y, row);
    }
    if (frame_slot == -2) {
        verde_browser_linux_retain_deferred_frame(browser, width, height, byte_len, exported_at_us);
        return VERDE_BROWSER_LINUX_FRAME_EXPORT_DEFERRED;
    }
    browser->deferred_frame_ready = FALSE;
    verde_browser_linux_publish_frame_slot(browser, frame_slot, width, height, byte_len, exported_at_us);
    return VERDE_BROWSER_LINUX_FRAME_EXPORT_OK;
}

/* The GUI finished with a WPEBufferDMABuf: its release fence goes to WebKit (explicit
 * sync), which waits on it before writing the buffer again. */
static void verde_browser_linux_release_platform_buffer(void *user, void *held, int release_fence) {
    struct verde_browser_linux *browser = user;
    WPEBuffer *buffer = held;
    if (buffer == NULL) {
        if (release_fence >= 0) close(release_fence);
        return;
    }
    if (release_fence >= 0) wpe_buffer_set_release_fence(buffer, release_fence);
    if (browser != NULL && browser->wpe_view != NULL) wpe_view_buffer_released(browser->wpe_view, buffer);
    if (browser != NULL) browser->metric_slot_releases += 1;
    g_object_unref(buffer);
}

static gboolean verde_browser_linux_send_platform_dmabuf(
    struct verde_browser_linux *browser,
    WPEBuffer *buffer,
    const WPERectangle *damage,
    guint n_damage,
    gint64 exported_at_us
) {
    if (!WPE_IS_BUFFER_DMA_BUF(buffer) || !vbf_socket_dmabuf_active(browser->frame_socket)) return FALSE;
    WPEBufferDMABuf *dmabuf = WPE_BUFFER_DMA_BUF(buffer);
    struct vbf_dmabuf desc = {
        .width = (uint32_t)wpe_buffer_get_width(buffer),
        .height = (uint32_t)wpe_buffer_get_height(buffer),
        .fourcc = wpe_buffer_dma_buf_get_format(dmabuf),
        .plane_count = wpe_buffer_dma_buf_get_n_planes(dmabuf),
        .modifier = wpe_buffer_dma_buf_get_modifier(dmabuf),
    };
    if (desc.width == 0 || desc.height == 0 || desc.plane_count == 0 || desc.plane_count > VBF_MAX_PLANES) return FALSE;
    for (guint32 plane = 0; plane < desc.plane_count; plane += 1) {
        desc.fds[plane] = wpe_buffer_dma_buf_get_fd(dmabuf, plane);
        desc.offsets[plane] = wpe_buffer_dma_buf_get_offset(dmabuf, plane);
        desc.strides[plane] = wpe_buffer_dma_buf_get_stride(dmabuf, plane);
    }
    struct vbf_rect rects[64];
    const guint n_rects = MIN(n_damage, G_N_ELEMENTS(rects));
    for (guint i = 0; i < n_rects; i += 1) rects[i] = (struct vbf_rect){ damage[i].x, damage[i].y, damage[i].width, damage[i].height };
    /* More rects than we keep: treat as a full frame. */
    const guint sent_rects = n_damage > G_N_ELEMENTS(rects) ? 0 : n_rects;
    const int fence = browser->explicit_sync ? wpe_buffer_get_rendering_fence(buffer) : -1;
    const guint64 sequence = browser->frame_next_sequence + 1;
    if (!vbf_socket_send_dmabuf(browser->frame_socket, &desc, fence, rects, sent_rects, g_object_ref(buffer),
            sequence, (uint64_t)MAX(exported_at_us, 0) * 1000u)) {
        g_object_unref(buffer);
        return FALSE;
    }
    verde_browser_linux_note_dmabuf_published(browser, sequence, desc.width, desc.height, exported_at_us);
    return TRUE;
}

static gboolean verde_browser_linux_platform_render_buffer(void *user, WPEView *view, WPEBuffer *buffer, const WPERectangle *damage, guint n_damage) {
    struct verde_browser_linux *browser = user;
    (void)view;
    if (browser == NULL || buffer == NULL) return FALSE;
    const gint64 now_us = g_get_monotonic_time();
    verde_browser_linux_note_export(browser, now_us);
    /* WebKit waits for buffer_rendered before the next frame, so nothing should be pending. */
    if (browser->rendered_pending != NULL) verde_browser_linux_dispatch_frame_complete(browser);
    const guint32 width = (guint32)wpe_buffer_get_width(buffer);
    const guint32 height = (guint32)wpe_buffer_get_height(buffer);
    browser->metric_frame_pixels += (guint64)width * height;
    if (n_damage > 0) {
        browser->metric_damage_frames += 1;
        browser->metric_damage_rects += n_damage;
        for (guint i = 0; i < n_damage; i += 1) browser->metric_damage_pixels += (guint64)MAX(damage[i].width, 0) * (guint64)MAX(damage[i].height, 0);
    } else {
        browser->metric_damage_pixels += (guint64)width * height;
    }

    gboolean sent = verde_browser_linux_send_platform_dmabuf(browser, buffer, damage, n_damage, now_us);
    enum verde_browser_linux_frame_export_result result = VERDE_BROWSER_LINUX_FRAME_EXPORT_OK;
    if (!sent) {
        if (WPE_IS_BUFFER_SHM(buffer)) {
            /* CPU-rendered frame (no DRM device offered: the GUI chose shm). */
            WPEBufferSHM *shm = WPE_BUFFER_SHM(buffer);
            GBytes *bytes = wpe_buffer_shm_get_data(shm);
            gsize size = 0;
            const guint8 *pixels = bytes != NULL ? g_bytes_get_data(bytes, &size) : NULL;
            const gsize stride = wpe_buffer_shm_get_stride(shm);
            result = size >= stride * height && wpe_buffer_shm_get_format(shm) == WPE_PIXEL_FORMAT_ARGB8888
                ? verde_browser_linux_publish_pixels(browser, pixels, stride, width, height, now_us)
                : VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
        } else {
            /* A dma-buf the GUI cannot take (socket gone or format refused): slow readback.
             * The GBytes is owned by the buffer (transfer none) and WebKit reuses buffers:
             * unreffing it here frees it under the buffer and the next readback crashes. */
            GError *error = NULL;
            GBytes *bytes = wpe_buffer_import_to_pixels(buffer, &error);
            if (bytes != NULL) {
                gsize size = 0;
                const guint8 *pixels = g_bytes_get_data(bytes, &size);
                result = height > 0 && size >= (gsize)width * 4u * height
                    ? verde_browser_linux_publish_pixels(browser, pixels, size / height, width, height, now_us)
                    : VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
            } else {
                result = VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED;
                g_clear_error(&error);
            }
        }
    }
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_OK) verde_browser_linux_note_frame_production_lead(browser, browser->frame_published_at_us);
    if (result == VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED && !browser->frame_import_failure_reported) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to publish WPE frame.");
        browser->frame_import_failure_reported = TRUE;
    } else if (result != VERDE_BROWSER_LINUX_FRAME_EXPORT_FAILED) {
        browser->frame_import_failure_reported = FALSE;
    }

    browser->rendered_pending = g_object_ref(buffer);
    browser->rendered_pending_release = !sent; /* copied out (or failed): WebKit may reuse it */
    verde_browser_linux_schedule_frame_complete_at(browser, verde_browser_linux_completion_deadline_us(
        browser->last_frame_published_us,
        now_us,
        verde_browser_linux_frame_min_interval_us(browser, now_us),
        browser->frame_production_lead_us
    ));
    if (verde_browser_linux_frame_log_enabled()) {
        fprintf(stderr, "verde-browser-linux WPE frame seq=%" G_GUINT64_FORMAT " %s size=%ux%u damage=%u",
            browser->frame_next_sequence, sent ? "dmabuf" : (WPE_IS_BUFFER_SHM(buffer) ? "shm-cpu" : "readback"), width, height, n_damage);
        for (guint i = 0; i < n_damage && i < 4; i += 1) fprintf(stderr, " [%d,%d %dx%d]", damage[i].x, damage[i].y, damage[i].width, damage[i].height);
        fprintf(stderr, " held=%u\n", vbf_socket_held_count(browser->frame_socket));
        fflush(stderr);
    }
    verde_browser_linux_maybe_log_frame_metrics(browser, now_us);
    return TRUE;
}

static void verde_browser_linux_platform_buffers_changed(void *user, WPEView *view) {
    (void)user;
    (void)view;
}

static char *verde_browser_linux_value_to_json_or_string(JSCValue *value) {
    if (jsc_value_is_string(value)) return jsc_value_to_string(value);
    char *json = jsc_value_to_json(value, 0);
    if (json != NULL) return json;
    return jsc_value_to_string(value);
}

static void verde_browser_linux_on_script_message(WebKitUserContentManager *manager, JSCValue *value, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    char *payload = verde_browser_linux_value_to_json_or_string(value);
    (void)manager;
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_JS_MESSAGE, payload);
    g_free(payload);
}

static void verde_browser_linux_on_cursor_message(WebKitUserContentManager *manager, JSCValue *value, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    char *payload = verde_browser_linux_value_to_json_or_string(value);
    (void)manager;
    verde_browser_linux_queue_cursor(browser, payload);
    g_free(payload);
}

static void verde_browser_linux_on_uri_changed(GObject *object, GParamSpec *pspec, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    const char *uri = webkit_web_view_get_uri(WEBKIT_WEB_VIEW(object));
    (void)pspec;
    if (uri == NULL) return;
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_NAVIGATED, uri);
}

static void verde_browser_linux_on_title_changed(GObject *object, GParamSpec *pspec, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    const char *title = webkit_web_view_get_title(WEBKIT_WEB_VIEW(object));
    (void)pspec;
    if (title == NULL) return;
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_TITLE_CHANGED, title);
}

static void verde_browser_linux_on_load_changed(WebKitWebView *web_view, WebKitLoadEvent load_event, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    (void)web_view;
    verde_browser_linux_mark_active(browser);
    if (load_event == WEBKIT_LOAD_STARTED) {
        browser->awaiting_load_start = FALSE;
        browser->document_committed = FALSE;
        verde_browser_linux_queue_cursor(browser, "default");
    }
    if (load_event == WEBKIT_LOAD_COMMITTED && !browser->awaiting_load_start) browser->document_committed = TRUE;
    // WebKit also finishes cancelled loads. They must not make a replacement
    // navigation ready before its own document has committed and loaded.
    if (load_event == WEBKIT_LOAD_FINISHED && !browser->awaiting_load_start && browser->document_committed) {
        browser->document_committed = FALSE;
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_DOCUMENT_LOADED, NULL);
    }
}

static gboolean verde_browser_linux_on_load_failed(WebKitWebView *web_view, WebKitLoadEvent load_event, const char *uri, GError *error, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    (void)web_view;
    (void)load_event;
    (void)uri;
    browser->document_committed = FALSE;
    if (!g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED)) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, error->message);
    }
    return TRUE;
}

static void verde_browser_linux_begin_navigation(struct verde_browser_linux *browser) {
    browser->document_requested = TRUE;
    browser->awaiting_load_start = TRUE;
    browser->document_committed = FALSE;
    // A completed old document may still be queued when a new command arrives.
    for (GList *link = browser->events->head; link != NULL;) {
        GList *next = link->next;
        struct verde_browser_linux_event *event = link->data;
        if (event->kind == VERDE_BROWSER_LINUX_EVENT_DOCUMENT_LOADED) {
            g_free(event->payload);
            g_free(event);
            g_queue_delete_link(browser->events, link);
        }
        link = next;
    }
}

typedef gboolean (*verde_browser_linux_gst_init_check_fn)(int *argc, char ***argv, GError **error);
typedef void *(*verde_browser_linux_gst_element_factory_find_fn)(const char *name);
typedef void (*verde_browser_linux_gst_object_unref_fn)(void *object);

/* WebKit's media pipeline creates GStreamer's autoaudiosink (gst-plugins-good);
 * when it is missing, any page with audio or video crashes the web process.
 * Returns 1 when the element is missing, 0 when present, -1 when unknown.
 * Looks through the libgstreamer WebKit already links, so the helper gains no
 * build dependency, and only runs after a crash, so launches pay nothing. */
static int verde_browser_linux_gst_element_missing(const char *element) {
    void *gst = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_NOLOAD);
    if (gst == NULL) gst = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (gst == NULL) return -1;
    verde_browser_linux_gst_init_check_fn init_check = NULL;
    verde_browser_linux_gst_element_factory_find_fn factory_find = NULL;
    verde_browser_linux_gst_object_unref_fn object_unref = NULL;
    *(void **)&init_check = dlsym(gst, "gst_init_check");
    *(void **)&factory_find = dlsym(gst, "gst_element_factory_find");
    *(void **)&object_unref = dlsym(gst, "gst_object_unref");
    int missing = -1;
    if (init_check != NULL && factory_find != NULL && object_unref != NULL) {
        GError *error = NULL;
        if (init_check(NULL, NULL, &error)) {
            void *factory = factory_find(element);
            missing = factory == NULL ? 1 : 0;
            if (factory != NULL) object_unref(factory);
        }
        g_clear_error(&error);
    }
    /* No dlclose: GStreamer registers GTypes on init and must never unload. */
    return missing;
}

/* Every message starts with "WPE web process "; the desktop keys crash
 * handling on that prefix (browser/types.zig WEB_PROCESS_TERMINATION_PREFIX). */
static char *verde_browser_linux_web_process_failure_message(WebKitWebProcessTerminationReason reason, int audio_sink_missing) {
    const char *message = "WPE web process terminated.";
    switch (reason) {
    case WEBKIT_WEB_PROCESS_CRASHED:
        message = "WPE web process crashed.";
        break;
    case WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT:
        message = "WPE web process exceeded its memory limit.";
        break;
    case WEBKIT_WEB_PROCESS_TERMINATED_BY_API:
        message = "WPE web process was terminated by API request.";
        break;
    default:
        break;
    }
    if (reason != WEBKIT_WEB_PROCESS_CRASHED || audio_sink_missing != 1) return g_strdup(message);
    return g_strdup_printf(
        "%s The GStreamer element autoaudiosink is missing, which crashes pages with audio or video. "
        "Install gst-plugins-good (Debian/Ubuntu: gstreamer1.0-plugins-good, Fedora: gstreamer1-plugins-good), then reload.",
        message);
}

#ifdef VERDE_BROWSER_LINUX_TESTING
char *verde_browser_linux_test_web_process_failure_message(int crashed, int audio_sink_missing) {
    return verde_browser_linux_web_process_failure_message(
        crashed ? WEBKIT_WEB_PROCESS_CRASHED : WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT,
        audio_sink_missing);
}
#endif

static void verde_browser_linux_on_web_process_terminated(WebKitWebView *web_view, WebKitWebProcessTerminationReason reason, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    (void)web_view;
    int audio_sink_missing = reason == WEBKIT_WEB_PROCESS_CRASHED ? verde_browser_linux_gst_element_missing("autoaudiosink") : -1;
    char *message = verde_browser_linux_web_process_failure_message(reason, audio_sink_missing);
    fprintf(stderr, "verde-browser-linux WPE: %s\n", message);
    fflush(stderr);
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, message);
    g_free(message);
}

static gboolean verde_browser_linux_on_context_menu(WebKitWebView *web_view, WebKitContextMenu *menu, WebKitHitTestResult *hit_test, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    (void)web_view;
    if (browser == NULL || menu == NULL) return FALSE;

    verde_browser_linux_clear_context_menu(browser, FALSE);
    browser->context_menu = g_object_ref(menu);
    const gchar *link_url = hit_test != NULL ? webkit_hit_test_result_get_link_uri(hit_test) : NULL;
    char *payload = verde_browser_linux_context_menu_to_json_with_inspector(
        browser,
        menu,
        verde_browser_linux_remote_inspector_configured(),
        link_url
    );
    if (verde_browser_linux_frame_log_enabled()) {
        fprintf(stderr, "verde-browser-linux WPE context-menu items=%u\n", browser->context_item_count);
        fflush(stderr);
    }
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_CONTEXT_MENU, payload);
    g_free(payload);
    return TRUE;
}

// WPE has no built-in file dialog, so <input type=file> requests are routed
// through the XDG desktop portal (org.freedesktop.portal.FileChooser).
struct verde_browser_linux_file_chooser {
    WebKitFileChooserRequest *request;
    GDBusConnection *connection;
    char *handle_path;
    guint response_subscription;
    gboolean call_pending;
    gboolean answered;
};

static void verde_browser_linux_file_chooser_maybe_free(struct verde_browser_linux_file_chooser *chooser) {
    if (chooser->call_pending || !chooser->answered) return;
    if (chooser->response_subscription != 0) {
        g_dbus_connection_signal_unsubscribe(chooser->connection, chooser->response_subscription);
    }
    g_object_unref(chooser->request);
    g_object_unref(chooser->connection);
    g_free(chooser->handle_path);
    g_free(chooser);
}

static void verde_browser_linux_file_chooser_answer(struct verde_browser_linux_file_chooser *chooser, const gchar *const *uris) {
    if (chooser->answered) return;
    chooser->answered = TRUE;

    GPtrArray *paths = g_ptr_array_new_with_free_func(g_free);
    for (guint index = 0; uris != NULL && uris[index] != NULL; index += 1) {
        gchar *path = g_filename_from_uri(uris[index], NULL, NULL);
        if (path != NULL) g_ptr_array_add(paths, path);
    }
    if (paths->len > 0) {
        g_ptr_array_add(paths, NULL);
        webkit_file_chooser_request_select_files(chooser->request, (const gchar *const *)paths->pdata);
    } else {
        webkit_file_chooser_request_cancel(chooser->request);
    }
    g_ptr_array_unref(paths);
}

static void verde_browser_linux_on_file_chooser_response(
    GDBusConnection *connection,
    const gchar *sender_name,
    const gchar *object_path,
    const gchar *interface_name,
    const gchar *signal_name,
    GVariant *parameters,
    gpointer user_data
) {
    struct verde_browser_linux_file_chooser *chooser = user_data;
    (void)connection;
    (void)sender_name;
    (void)object_path;
    (void)interface_name;
    (void)signal_name;

    guint32 response = 2;
    GVariant *results = NULL;
    g_variant_get(parameters, "(u@a{sv})", &response, &results);
    const gchar **uris = NULL;
    if (response == 0 && results != NULL) (void)g_variant_lookup(results, "uris", "^a&s", &uris);
    verde_browser_linux_file_chooser_answer(chooser, uris);
    g_free(uris);
    if (results != NULL) g_variant_unref(results);
    verde_browser_linux_file_chooser_maybe_free(chooser);
}

static guint verde_browser_linux_file_chooser_subscribe(struct verde_browser_linux_file_chooser *chooser) {
    return g_dbus_connection_signal_subscribe(
        chooser->connection,
        "org.freedesktop.portal.Desktop",
        "org.freedesktop.portal.Request",
        "Response",
        chooser->handle_path,
        NULL,
        G_DBUS_SIGNAL_FLAGS_NO_MATCH_RULE,
        verde_browser_linux_on_file_chooser_response,
        chooser,
        NULL
    );
}

static void verde_browser_linux_on_file_chooser_opened(GObject *source, GAsyncResult *result, gpointer user_data) {
    struct verde_browser_linux_file_chooser *chooser = user_data;
    GError *error = NULL;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
    chooser->call_pending = FALSE;
    if (reply == NULL) {
        g_warning("verde browser: file chooser portal unavailable: %s", error != NULL ? error->message : "unknown error");
        g_clear_error(&error);
        verde_browser_linux_file_chooser_answer(chooser, NULL);
    } else {
        const gchar *handle_path = NULL;
        g_variant_get(reply, "(&o)", &handle_path);
        // Portals older than 0.9 ignore handle_token and pick their own path.
        if (!chooser->answered && g_strcmp0(handle_path, chooser->handle_path) != 0) {
            g_dbus_connection_signal_unsubscribe(chooser->connection, chooser->response_subscription);
            g_free(chooser->handle_path);
            chooser->handle_path = g_strdup(handle_path);
            chooser->response_subscription = verde_browser_linux_file_chooser_subscribe(chooser);
        }
        g_variant_unref(reply);
    }
    verde_browser_linux_file_chooser_maybe_free(chooser);
}

static gboolean verde_browser_linux_on_run_file_chooser(WebKitWebView *web_view, WebKitFileChooserRequest *request, gpointer user_data) {
    (void)web_view;
    (void)user_data;
    GError *error = NULL;
    GDBusConnection *connection = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    if (connection == NULL) {
        g_warning("verde browser: file chooser needs a session bus: %s", error != NULL ? error->message : "unknown error");
        g_clear_error(&error);
        webkit_file_chooser_request_cancel(request);
        return TRUE;
    }

    struct verde_browser_linux_file_chooser *chooser = g_new0(struct verde_browser_linux_file_chooser, 1);
    chooser->request = g_object_ref(request);
    chooser->connection = connection;
    chooser->call_pending = TRUE;

    gchar *token = g_strdup_printf("verde%u", g_random_int());
    gchar *sender = g_strdup(g_dbus_connection_get_unique_name(connection) + 1);
    g_strdelimit(sender, ".", '_');
    chooser->handle_path = g_strdup_printf("/org/freedesktop/portal/desktop/request/%s/%s", sender, token);
    g_free(sender);
    // Subscribe before calling so a fast Response can never be missed.
    chooser->response_subscription = verde_browser_linux_file_chooser_subscribe(chooser);

    GVariantBuilder options;
    g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(token));
    g_variant_builder_add(&options, "{sv}", "modal", g_variant_new_boolean(TRUE));
    g_variant_builder_add(&options, "{sv}", "multiple", g_variant_new_boolean(webkit_file_chooser_request_get_select_multiple(request)));
    const gchar *const *mime_types = webkit_file_chooser_request_get_mime_types(request);
    if (mime_types != NULL && mime_types[0] != NULL) {
        GVariantBuilder accepted;
        g_variant_builder_init(&accepted, G_VARIANT_TYPE("a(us)"));
        for (guint index = 0; mime_types[index] != NULL; index += 1) {
            g_variant_builder_add(&accepted, "(us)", 1u, mime_types[index]);
        }
        GVariant *accepted_filter = g_variant_ref_sink(g_variant_new("(s@a(us))", "Accepted files", g_variant_builder_end(&accepted)));
        GVariantBuilder filters;
        g_variant_builder_init(&filters, G_VARIANT_TYPE("a(sa(us))"));
        g_variant_builder_add_value(&filters, accepted_filter);
        g_variant_builder_add(&filters, "(s@a(us))", "All files", g_variant_new_parsed("[(uint32 0, '*')]"));
        g_variant_builder_add(&options, "{sv}", "filters", g_variant_builder_end(&filters));
        g_variant_builder_add(&options, "{sv}", "current_filter", accepted_filter);
        g_variant_unref(accepted_filter);
    }
    g_free(token);

    g_dbus_connection_call(
        connection,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
        "OpenFile",
        g_variant_new("(ssa{sv})", "", webkit_file_chooser_request_get_select_multiple(request) ? "Upload files" : "Upload file", &options),
        G_VARIANT_TYPE("(o)"),
        G_DBUS_CALL_FLAGS_NONE,
        -1,
        NULL,
        verde_browser_linux_on_file_chooser_opened,
        chooser
    );
    return TRUE;
}

static void verde_browser_linux_on_context_menu_dismissed(WebKitWebView *web_view, gpointer user_data) {
    (void)web_view;
    (void)user_data;
    // WPE emits this for the suppressed native menu. Verde owns the visible
    // menu, so the action handles must remain alive until the app sends an
    // explicit activate or dismiss command.
}

static gboolean verde_browser_linux_on_show_option_menu(
    WebKitWebView *web_view,
    WebKitOptionMenu *menu,
    WebKitRectangle *rectangle,
    gpointer user_data
) {
    struct verde_browser_linux *browser = user_data;
    (void)web_view;
    if (browser == NULL || menu == NULL) return FALSE;
    if (webkit_option_menu_get_n_items(menu) == 0) {
        webkit_option_menu_close(menu);
        return TRUE;
    }

    verde_browser_linux_clear_context_menu(browser, FALSE);
    browser->option_menu = g_object_ref(menu);
    char *payload = verde_browser_linux_option_menu_to_json(browser, menu, rectangle);
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_CONTEXT_MENU, payload);
    g_free(payload);
    return TRUE;
}

static void verde_browser_linux_on_eval_finished(GObject *object, GAsyncResult *result, gpointer user_data) {
    struct verde_browser_linux *browser = user_data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(object), result, &error);
    if (error != NULL) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, error->message);
        g_error_free(error);
        return;
    }
    if (value == NULL) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_EVAL_RESULT, "null");
        return;
    }
    char *payload = verde_browser_linux_value_to_json_or_string(value);
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_EVAL_RESULT, payload);
    g_free(payload);
    g_object_unref(value);
}

static void verde_browser_linux_on_internal_script_finished(GObject *object, GAsyncResult *result, gpointer user_data) {
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(object), result, &error);
    if (error != NULL) {
        g_error_free(error);
        return;
    }
    if (value != NULL) g_object_unref(value);
    (void)user_data;
}

static void verde_browser_linux_on_internal_async_js_finished(GObject *object, GAsyncResult *result, gpointer user_data) {
    GError *error = NULL;
    JSCValue *value = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(object), result, &error);
    if (error != NULL) {
        g_error_free(error);
        return;
    }
    if (value != NULL) g_object_unref(value);
    (void)user_data;
}

static void verde_browser_linux_run_internal_script(struct verde_browser_linux *browser, const char *script) {
    if (browser == NULL || script == NULL) return;
    webkit_web_view_evaluate_javascript(browser->web_view, script, -1, NULL, "app://verde-browser-input.js", NULL, verde_browser_linux_on_internal_script_finished, browser);
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static guint32 verde_browser_linux_encode_modifiers(unsigned int modifiers) {
    guint32 mask = 0;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_CTRL) != 0) mask |= wpe_input_keyboard_modifier_control;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_SHIFT) != 0) mask |= wpe_input_keyboard_modifier_shift;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_ALT) != 0) mask |= wpe_input_keyboard_modifier_alt;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_SUPER) != 0) mask |= wpe_input_keyboard_modifier_meta;
    return mask;
}

static guint32 verde_browser_linux_pointer_button_modifier(unsigned int button) {
    switch (button) {
    case 1: return wpe_input_pointer_modifier_button1;
    case 2: return wpe_input_pointer_modifier_button2;
    case 3: return wpe_input_pointer_modifier_button3;
    case 4: return wpe_input_pointer_modifier_button4;
    case 5: return wpe_input_pointer_modifier_button5;
    default: return 0;
    }
}

static unsigned int verde_browser_linux_protocol_to_wpe_button(unsigned int button) {
    switch (button) {
    case 2: return 3;
    case 3: return 2;
    default: return button;
    }
}

static guint32 verde_browser_linux_key_code_to_hardware(unsigned int key_code) {
    if (key_code >= 0xff00u) return key_code;
    return wpe_unicode_to_key_code(key_code);
}

static void verde_browser_linux_destroy_exportable(gpointer user_data) {
    struct wpe_view_backend_exportable_fdo *exportable = user_data;
    if (exportable != NULL) wpe_view_backend_exportable_fdo_destroy(exportable);
}

#endif

/* Every helper process opens the same Verde-owned data directory so browser
 * panes share one login state. WebKit's default session keeps cookies in
 * memory only, which signed users out whenever a helper restarted; the
 * SQLite cookie jar persists them. Created once per process and never freed:
 * web views in this helper keep referencing it until exit. */
/* The embedded browser is a preview pane, not a daily-driver browser. Ask
 * WebKit to shed caches early: conservative pressure at ~340 MB and strict at
 * ~512 MB per process instead of the default 80%-of-RAM limit. The kill
 * threshold stays disabled so a busy page is never terminated. */
#define VERDE_BROWSER_LINUX_MEMORY_LIMIT_MB 1024u

static WebKitMemoryPressureSettings *verde_browser_linux_memory_pressure_settings(void) {
    WebKitMemoryPressureSettings *settings = webkit_memory_pressure_settings_new();
    webkit_memory_pressure_settings_set_memory_limit(settings, VERDE_BROWSER_LINUX_MEMORY_LIMIT_MB);
    return settings;
}

static WebKitWebContext *verde_browser_linux_web_context(void) {
    static WebKitWebContext *context = NULL;
    if (context != NULL) return context;
    WebKitMemoryPressureSettings *pressure = verde_browser_linux_memory_pressure_settings();
    context = WEBKIT_WEB_CONTEXT(g_object_new(WEBKIT_TYPE_WEB_CONTEXT, "memory-pressure-settings", pressure, NULL));
    webkit_memory_pressure_settings_free(pressure);
    // Smaller in-memory caches and no large back/forward page cache.
    webkit_web_context_set_cache_model(context, WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);
    return context;
}

static WebKitNetworkSession *verde_browser_linux_network_session(void) {
    static WebKitNetworkSession *session = NULL;
    if (session != NULL) return session;

    // Must precede the first network session for the NetworkProcess to use it.
    WebKitMemoryPressureSettings *pressure = verde_browser_linux_memory_pressure_settings();
    webkit_network_session_set_memory_pressure_settings(pressure);
    webkit_memory_pressure_settings_free(pressure);

    gchar *data_dir = g_build_filename(g_get_user_data_dir(), "verde", "browser", NULL);
    gchar *cache_dir = g_build_filename(g_get_user_cache_dir(), "verde", "browser", NULL);
    if (g_mkdir_with_parents(data_dir, 0700) != 0) {
        fprintf(stderr, "verde-browser-linux WPE: failed to create browser data directory\n");
        fflush(stderr);
    }
    session = webkit_network_session_new(data_dir, cache_dir);

    gchar *cookie_path = g_build_filename(data_dir, "cookies.sqlite", NULL);
    WebKitCookieManager *cookies = webkit_network_session_get_cookie_manager(session);
    webkit_cookie_manager_set_persistent_storage(cookies, cookie_path, WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);

    g_free(cookie_path);
    g_free(cache_dir);
    g_free(data_dir);
    return session;
}

// Injects a single cookie into the shared network session's cookie store.
// Cookie names/values are never logged. Returns 0 on dispatch, -1 on bad args.
// The `browser` argument is unused: all panes share one network session so the
// import is visible everywhere.
int verde_browser_linux_add_cookie(
    struct verde_browser_linux *browser,
    const char *name,
    const char *value,
    const char *domain,
    const char *path,
    int64_t expires_unix,
    int secure,
    int http_only,
    int same_site) {
    (void)browser;
    if (name == NULL || value == NULL || domain == NULL) return -1;
    const char *cookie_path = (path != NULL && path[0] != '\0') ? path : "/";

    SoupCookie *cookie = soup_cookie_new(name, value, domain, cookie_path, -1);
    if (cookie == NULL) return -1;
    if (expires_unix > 0) {
        GDateTime *expires = g_date_time_new_from_unix_utc(expires_unix);
        if (expires != NULL) {
            soup_cookie_set_expires(cookie, expires);
            g_date_time_unref(expires);
        }
    }
    soup_cookie_set_secure(cookie, secure != 0);
    soup_cookie_set_http_only(cookie, http_only != 0);
    SoupSameSitePolicy policy = SOUP_SAME_SITE_POLICY_LAX;
    switch (same_site) {
        case 0: policy = SOUP_SAME_SITE_POLICY_NONE; break;
        case 1: policy = SOUP_SAME_SITE_POLICY_LAX; break;
        case 2: policy = SOUP_SAME_SITE_POLICY_STRICT; break;
        default: policy = SOUP_SAME_SITE_POLICY_LAX; break;
    }
    soup_cookie_set_same_site_policy(cookie, policy);

    WebKitCookieManager *manager =
        webkit_network_session_get_cookie_manager(verde_browser_linux_network_session());
    webkit_cookie_manager_add_cookie(manager, cookie, NULL, NULL, NULL);
    soup_cookie_free(cookie);
    return 0;
}

// Queues the completion event carrying the number of imported cookies.
void verde_browser_linux_queue_cookies_imported(struct verde_browser_linux *browser, int count) {
    char payload[32];
    snprintf(payload, sizeof(payload), "%d", count);
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_COOKIES_IMPORTED, payload);
}


/* VERDE_BROWSER_LINUX_BACKEND=fdo selects the legacy wpebackend-fdo + EGL export path
 * (kept as a fallback); the default is the WPE Platform API. */
static gboolean verde_browser_linux_use_fdo_backend(void) {
    const char *value = getenv("VERDE_BROWSER_LINUX_BACKEND");
    return value != NULL && strcmp(value, "fdo") == 0;
}

static gboolean verde_browser_linux_env_disabled(const char *name) {
    const char *value = getenv(name);
    return value != NULL && strcmp(value, "0") == 0;
}

static gboolean verde_browser_linux_init_platform(struct verde_browser_linux *browser) {
    browser->frame_socket = vbf_socket_open_from_env(NULL, verde_browser_linux_release_platform_buffer, browser);
    unsigned count = 0;
    const struct vbf_format *formats = vbf_socket_dmabuf_active(browser->frame_socket) ? vbf_socket_formats(browser->frame_socket, &count) : NULL;
    browser->explicit_sync = count > 0 && !verde_browser_linux_env_disabled("VERDE_BROWSER_LINUX_EXPLICIT_SYNC");
    vbf_socket_forward_release_fences(browser->frame_socket, browser->explicit_sync);
    const struct verde_wpe_sink sink = {
        .render_buffer = verde_browser_linux_platform_render_buffer,
        .buffers_changed = verde_browser_linux_platform_buffers_changed,
        .user = browser,
    };
    GError *error = NULL;
    browser->wpe_display = verde_wpe_display_new(formats, count, browser->explicit_sync, &sink, &error);
    if (browser->wpe_display == NULL) {
        char *message = g_strdup_printf("Failed to create the WPE platform display: %s", error != NULL ? error->message : "unknown error");
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, message);
        g_free(message);
        g_clear_error(&error);
        return FALSE;
    }
    const char *node = verde_wpe_display_render_node(browser->wpe_display);
    if (node == NULL) browser->explicit_sync = FALSE;
    fprintf(stderr, "verde-browser-linux: WPE Platform API backend, %s rendering%s%s, %s sync\n",
        node != NULL ? "GPU (dma-buf)" : "CPU (shm)", node != NULL ? " on " : "", node != NULL ? node : "",
        browser->explicit_sync ? "explicit" : "implicit");
    fflush(stderr);
    return TRUE;
}

static void verde_browser_linux_platform_apply_geometry(struct verde_browser_linux *browser) {
    if (browser->wpe_view == NULL) return;
    WPEToplevel *toplevel = wpe_view_get_toplevel(browser->wpe_view);
    if (toplevel != NULL) {
        wpe_toplevel_resized(toplevel, browser->target_width, browser->target_height);
        wpe_toplevel_scale_changed(toplevel, browser->device_scale);
    }
    wpe_view_resized(browser->wpe_view, browser->target_width, browser->target_height);
}

#if VERDE_BROWSER_LINUX_WITH_FDO
static gboolean verde_browser_linux_init_fdo(struct verde_browser_linux *browser) {
    if (!verde_browser_linux_init_egl(browser)) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to initialize WPE EGL rendering.");
        return FALSE;
    }
    browser->frame_socket = vbf_socket_open_from_env(browser->egl_display, verde_browser_linux_release_held_image, browser);
    browser->export_client = (struct wpe_view_backend_exportable_fdo_egl_client){
        .export_egl_image = verde_browser_linux_export_raw_egl_image,
        .export_fdo_egl_image = verde_browser_linux_export_fdo_egl_image,
        .export_shm_buffer = verde_browser_linux_export_shm_buffer,
    };
    browser->exportable = wpe_view_backend_exportable_fdo_egl_create(&browser->export_client, browser, browser->target_width, browser->target_height);
    if (browser->exportable == NULL) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to create WPE exportable backend.");
        return FALSE;
    }
    browser->view_backend = wpe_view_backend_exportable_fdo_get_view_backend(browser->exportable);
    wpe_view_backend_dispatch_set_size(browser->view_backend, browser->target_width, browser->target_height);
    wpe_view_backend_dispatch_set_device_scale_factor(browser->view_backend, (float)browser->device_scale);
    wpe_view_backend_set_target_refresh_rate(browser->view_backend, 60000);
    wpe_view_backend_add_activity_state(browser->view_backend, wpe_view_activity_state_visible | wpe_view_activity_state_in_window);

    return TRUE;
}

#endif

struct verde_browser_linux *verde_browser_linux_create(void) {
    struct verde_browser_linux *browser = g_new0(struct verde_browser_linux, 1);
    browser->events = g_queue_new();
    browser->cursor_shape = g_strdup("default");
    browser->target_width = 1280;
    browser->target_height = 720;
    browser->device_scale = 1.0;
    browser->frame_ready_slot = -1;
#if VERDE_BROWSER_LINUX_WITH_FDO
    browser->egl_display = EGL_NO_DISPLAY;
    browser->egl_context = EGL_NO_CONTEXT;
    browser->egl_surface = EGL_NO_SURFACE;
#endif
    verde_browser_linux_map_frame_slots(browser);

    const gboolean use_fdo = verde_browser_linux_use_fdo_backend();
    if (!use_fdo) {
        if (!verde_browser_linux_init_platform(browser)) return browser;
    } else {
#if VERDE_BROWSER_LINUX_WITH_FDO
        if (!wpe_loader_init("libWPEBackend-fdo-1.0.so")) {
            verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to initialize WPEBackend-fdo.");
            return browser;
        }
        if (!verde_browser_linux_init_fdo(browser)) return browser;
#else
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "This helper was built without the fdo backend (-Dfdo=false).");
        return browser;
#endif
    }

    WebKitSettings *settings = webkit_settings_new();
    webkit_settings_set_enable_developer_extras(settings, TRUE);
    if (!verde_browser_linux_disable_async_overflow_scrolling(settings)) {
        fprintf(stderr, "verde-browser-linux WPE: failed to disable asynchronous overflow scrolling\n");
        fflush(stderr);
    }
    if (!verde_browser_linux_disable_process_swapping(settings)) {
        fprintf(stderr, "verde-browser-linux WPE: failed to disable cross-site WebProcess swapping\n");
        fflush(stderr);
    }

    if (!use_fdo && !verde_browser_linux_env_disabled("VERDE_BROWSER_LINUX_DAMAGE") &&
        !verde_browser_linux_set_feature_enabled(settings, VERDE_BROWSER_LINUX_DAMAGE_FEATURE, TRUE)) {
        fprintf(stderr, "verde-browser-linux WPE: failed to enable damage propagation; frames are sent whole\n");
        fflush(stderr);
    }

#if VERDE_BROWSER_LINUX_WITH_FDO
    if (use_fdo) {
        browser->webkit_backend = webkit_web_view_backend_new(browser->view_backend, verde_browser_linux_destroy_exportable, browser->exportable);
        browser->web_view = WEBKIT_WEB_VIEW(g_object_new(
            WEBKIT_TYPE_WEB_VIEW,
            "backend", browser->webkit_backend,
            "web-context", verde_browser_linux_web_context(),
            "network-session", verde_browser_linux_network_session(),
            "settings", settings,
            NULL
        ));
    } else
#endif
    {
        browser->web_view = WEBKIT_WEB_VIEW(g_object_new(
            WEBKIT_TYPE_WEB_VIEW,
            "display", browser->wpe_display,
            "web-context", verde_browser_linux_web_context(),
            "network-session", verde_browser_linux_network_session(),
            "settings", settings,
            NULL
        ));
        browser->wpe_view = webkit_web_view_get_wpe_view(browser->web_view);
        verde_browser_linux_platform_apply_geometry(browser);
        wpe_view_map(browser->wpe_view);
    }
    g_object_unref(settings);
    browser->content_manager = webkit_web_view_get_user_content_manager(browser->web_view);
    g_object_ref(browser->content_manager);

    WebKitColor background = { 1.0, 1.0, 1.0, 1.0 };
    webkit_web_view_set_background_color(browser->web_view, &background);

    WebKitUserScript *bridge_script = webkit_user_script_new(
        "(function(){"
        "const bridge={postMessage:function(payload){window.webkit.messageHandlers.verde.postMessage(String(payload));}};"
        "window.__VERDE_BROWSER_IPC__=bridge;"
        "window.verde=bridge;"
        "})();",
        WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
        WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
        NULL,
        NULL
    );
    webkit_user_content_manager_add_script(browser->content_manager, bridge_script);
    webkit_user_script_unref(bridge_script);

    // The legacy libwpe exportable API does not expose WebKit's selected
    // cursor. Observe computed cursor values inside every frame instead.
    WebKitUserScript *cursor_script = webkit_user_script_new(
        "(function(){"
        "if(window.__VERDE_CURSOR_OBSERVER__)return;"
        "window.__VERDE_CURSOR_OBSERVER__=true;"
        "const channel=window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.verdeCursor;"
        "if(!channel)return;"
        "const names={"
        "'default':'default','pointer':'pointer','text':'text','vertical-text':'vertical_text',"
        "'crosshair':'crosshair','wait':'wait','progress':'progress','help':'help',"
        "'context-menu':'context_menu','cell':'cell','alias':'alias','copy':'copy','move':'move',"
        "'grab':'grab','grabbing':'grabbing','no-drop':'no_drop','not-allowed':'not_allowed',"
        "'col-resize':'col_resize','row-resize':'row_resize','ew-resize':'ew_resize','ns-resize':'ns_resize',"
        "'nwse-resize':'nwse_resize','nesw-resize':'nesw_resize','n-resize':'n_resize',"
        "'ne-resize':'ne_resize','e-resize':'e_resize','se-resize':'se_resize','s-resize':'s_resize',"
        "'sw-resize':'sw_resize','w-resize':'w_resize','nw-resize':'nw_resize','all-scroll':'all_scroll',"
        "'zoom-in':'zoom_in','zoom-out':'zoom_out','none':'hidden',"
        "'-webkit-grab':'grab','-webkit-grabbing':'grabbing','-webkit-zoom-in':'zoom_in','-webkit-zoom-out':'zoom_out'"
        "};"
        "const clickable=\"a[href],area[href],button:not(:disabled),summary,[role='button'],[onclick],"
        "input[type='button']:not(:disabled),input[type='submit']:not(:disabled),"
        "input[type='reset']:not(:disabled),input[type='image']:not(:disabled)\";"
        "const editable=\"textarea,input:not([type]),input[type='text'],input[type='search'],"
        "input[type='email'],input[type='url'],input[type='tel'],input[type='password'],"
        "input[type='number'],[contenteditable]:not([contenteditable='false'])\";"
        "function automatic(element,event){"
        "if(element.closest(clickable))return 'pointer';"
        "if(element.closest(editable))return 'text';"
        "let node=null;"
        "if(document.caretPositionFromPoint){const position=document.caretPositionFromPoint(event.clientX,event.clientY);node=position&&position.offsetNode;}"
        "else if(document.caretRangeFromPoint){const range=document.caretRangeFromPoint(event.clientX,event.clientY);node=range&&range.startContainer;}"
        "if(node&&node.nodeType===Node.TEXT_NODE){"
        "const parent=node.parentElement;"
        "if(parent&&getComputedStyle(parent).userSelect!=='none')return 'text';"
        "}"
        "return 'default';"
        "}"
        "function normalize(element,event){"
        "let value=getComputedStyle(element).cursor.trim().toLowerCase();"
        "if(value.indexOf('url(')!==-1){const comma=value.lastIndexOf(',');value=comma===-1?'default':value.slice(comma+1).trim();}"
        "if(value==='auto')return automatic(element,event);"
        "return names[value]||'default';"
        "}"
        "let last='';"
        "function update(event){"
        "const element=event.target instanceof Element?event.target:null;"
        "if(!element)return;"
        "if(element.localName==='iframe'){last='';return;}"
        "const next=normalize(element,event);"
        "if(next===last)return;"
        "last=next;"
        "channel.postMessage(next);"
        "}"
        "addEventListener('mouseout',function(event){if(!event.relatedTarget)last='';},true);"
        "for(const name of ['pointerover','pointermove','pointerdown','pointerup','pointercancel',"
        "'mouseover','mousemove','mousedown','mouseup','dragstart','dragover','dragend','drop'])"
        "addEventListener(name,update,true);"
        "})();",
        WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES,
        WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
        NULL,
        NULL
    );
    webkit_user_content_manager_add_script(browser->content_manager, cursor_script);
    webkit_user_script_unref(cursor_script);

    g_signal_connect(browser->content_manager, "script-message-received::verde", G_CALLBACK(verde_browser_linux_on_script_message), browser);
    if (!webkit_user_content_manager_register_script_message_handler(browser->content_manager, "verde", NULL)) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to register WPE script message handler.");
    }
    g_signal_connect(browser->content_manager, "script-message-received::verdeCursor", G_CALLBACK(verde_browser_linux_on_cursor_message), browser);
    if (!webkit_user_content_manager_register_script_message_handler(browser->content_manager, "verdeCursor", NULL)) {
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_FAILED, "Failed to register WPE cursor message handler.");
    }

    g_signal_connect(browser->web_view, "notify::uri", G_CALLBACK(verde_browser_linux_on_uri_changed), browser);
    g_signal_connect(browser->web_view, "notify::title", G_CALLBACK(verde_browser_linux_on_title_changed), browser);
    g_signal_connect(browser->web_view, "load-changed", G_CALLBACK(verde_browser_linux_on_load_changed), browser);
    g_signal_connect(browser->web_view, "load-failed", G_CALLBACK(verde_browser_linux_on_load_failed), browser);
    g_signal_connect(browser->web_view, "web-process-terminated", G_CALLBACK(verde_browser_linux_on_web_process_terminated), browser);
    g_signal_connect(browser->web_view, "context-menu", G_CALLBACK(verde_browser_linux_on_context_menu), browser);
    g_signal_connect(browser->web_view, "context-menu-dismissed", G_CALLBACK(verde_browser_linux_on_context_menu_dismissed), browser);
    g_signal_connect(browser->web_view, "show-option-menu", G_CALLBACK(verde_browser_linux_on_show_option_menu), browser);
    g_signal_connect(browser->web_view, "run-file-chooser", G_CALLBACK(verde_browser_linux_on_run_file_chooser), browser);
    // The first show or navigate owns the initial document. An eager blank
    // load here can finish after the host has requested its actual URL.
    return browser;
}

void verde_browser_linux_destroy(struct verde_browser_linux *browser) {
    if (browser == NULL) return;
    vbf_socket_close(browser->frame_socket);
    browser->frame_socket = NULL;
    if (browser->frame_complete_timer_id != 0) {
        g_source_remove(browser->frame_complete_timer_id);
        browser->frame_complete_timer_id = 0;
    }
    if (browser->hidden_pause_timer_id != 0) {
        g_source_remove(browser->hidden_pause_timer_id);
        browser->hidden_pause_timer_id = 0;
    }
    if (browser->paint_ack_source_id != 0) {
        // The poll source owns (and frees) its ack.
        g_source_remove(browser->paint_ack_source_id);
        browser->paint_ack_source_id = 0;
    }
    browser->paint_ack_pending = NULL;
    if (browser->content_manager != NULL) {
        webkit_user_content_manager_unregister_script_message_handler(browser->content_manager, "verde", NULL);
        webkit_user_content_manager_unregister_script_message_handler(browser->content_manager, "verdeCursor", NULL);
        g_object_unref(browser->content_manager);
    }
    verde_browser_linux_clear_context_menu(browser, FALSE);
    while (!g_queue_is_empty(browser->events)) {
        struct verde_browser_linux_event *event = g_queue_pop_head(browser->events);
        if (event != NULL) {
            g_free(event->payload);
            g_free(event);
        }
    }
    if (browser->rendered_pending != NULL) {
        if (browser->rendered_pending_release && browser->wpe_view != NULL) wpe_view_buffer_released(browser->wpe_view, browser->rendered_pending);
        g_clear_object(&browser->rendered_pending);
    }
    browser->wpe_view = NULL; /* owned by the web view */
    if (browser->web_view != NULL) g_object_unref(browser->web_view);
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->webkit_backend != NULL) g_object_unref(browser->webkit_backend);
#endif
    g_clear_object(&browser->wpe_display);
    g_free(browser->cursor_shape);
    g_free(browser->rgba_scratch);
    g_free(browser->deferred_bgra);
#if VERDE_BROWSER_LINUX_WITH_FDO
    verde_browser_linux_deinit_egl(browser);
#endif
    verde_browser_linux_unmap_frame_slots(browser);
    g_queue_free(browser->events);
    g_free(browser);
}

int verde_browser_linux_set_host_window(struct verde_browser_linux *browser, size_t host_window) {
    (void)browser;
    (void)host_window;
    return 1;
}

int verde_browser_linux_set_device_scale(struct verde_browser_linux *browser, double scale) {
    if (browser == NULL) return 0;
    if (!(scale >= 0.05 && scale <= 5.0)) scale = 1.0;
    const double diff = browser->device_scale > scale ? browser->device_scale - scale : scale - browser->device_scale;
    if (diff <= 0.001) return 1;
    browser->device_scale = scale;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        /* Toplevel scale: WebKit renders scale x logical size buffers and reports it as
         * devicePixelRatio; CSS px stay logical. */
        WPEToplevel *toplevel = wpe_view_get_toplevel(browser->wpe_view);
        if (toplevel != NULL) wpe_toplevel_scale_changed(toplevel, browser->device_scale);
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    else if (browser->view_backend != NULL) {
        wpe_view_backend_dispatch_set_device_scale_factor(browser->view_backend, (float)browser->device_scale);
    }
#endif
    return 1;
}

int verde_browser_linux_show(struct verde_browser_linux *browser, int width, int height, const char *url) {
    if (browser == NULL || browser->web_view == NULL) return 0; /* creation failed (reported) */
    verde_browser_linux_mark_active(browser);
    if (width > 0 && height > 0) {
        verde_browser_linux_set_bounds(browser, 0, 0, width, height);
    }
    if (browser->hidden_pause_timer_id != 0) {
        g_source_remove(browser->hidden_pause_timer_id);
        browser->hidden_pause_timer_id = 0;
    }
    browser->painting_paused = FALSE;
    if (!browser->visible) {
        browser->visible = TRUE;
        verde_browser_linux_set_view_visible(browser, TRUE);
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_OPENED, NULL);
    }
    if (url != NULL || !browser->document_requested) {
        verde_browser_linux_begin_navigation(browser);
        webkit_web_view_load_uri(browser->web_view, url != NULL ? url : "about:blank");
    }
    return 1;
}

int verde_browser_linux_hide(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    if (browser->visible) {
        browser->visible = FALSE;
        // This backend only exports offscreen pixels. Keep WebKit painting
        // for a grace period so background MCP screenshots remain current;
        // `visible` above selects the lower hidden-frame cadence without
        // revealing or focusing a pane. The pause timer then stops painting.
        verde_browser_linux_schedule_hidden_pause(browser);
        verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_CLOSED, NULL);
    }
    return 1;
}

/* Paint acknowledgement for captures of a hidden page whose painting was
 * paused. "No new frame arrived" is not proof the held frame is current (a
 * hung web process also produces none), so the helper only acks once:
 *   1. the page completed two animation frames after painting resumed, i.e.
 *      WebKit ran a full rendering update for any pending damage, and
 *   2. the helper has no frame in flight (no deferred frame, no pending
 *      frame-complete) for VERDE_BROWSER_LINUX_PAINT_ACK_QUIET_US.
 * The ack carries the newest published frame sequence; the desktop treats a
 * frame at or past it as current and reports a timeout when no ack arrives. */
#define VERDE_BROWSER_LINUX_PAINT_ACK_QUIET_US 40000
#define VERDE_BROWSER_LINUX_PAINT_ACK_POLL_MS 8u
#define VERDE_BROWSER_LINUX_PAINT_ACK_SCRIPT \
    "new Promise(function(r){requestAnimationFrame(function(){requestAnimationFrame(function(){r(1);});});})"

struct verde_browser_linux_paint_ack {
    struct verde_browser_linux *browser;
    guint64 token;
    guint64 last_seen_sequence;
    gint64 quiet_since_us;
};

/* Newest published frame over either transport (shm slot or dma-buf). */
static guint64 verde_browser_linux_latest_sequence(struct verde_browser_linux *browser) {
    return MAX(browser->frame_ready_sequence, browser->dmabuf_frame_sequence);
}

static gboolean verde_browser_linux_frame_in_flight(struct verde_browser_linux *browser) {
    return browser->deferred_frame_ready || browser->frame_complete_timer_id != 0;
}

static gboolean verde_browser_linux_paint_ack_poll(gpointer user_data) {
    struct verde_browser_linux_paint_ack *ack = user_data;
    struct verde_browser_linux *browser = ack->browser;
    const gint64 now_us = g_get_monotonic_time();
    if (verde_browser_linux_frame_in_flight(browser) || verde_browser_linux_latest_sequence(browser) != ack->last_seen_sequence) {
        ack->last_seen_sequence = verde_browser_linux_latest_sequence(browser);
        ack->quiet_since_us = now_us;
        return G_SOURCE_CONTINUE;
    }
    if (now_us - ack->quiet_since_us < VERDE_BROWSER_LINUX_PAINT_ACK_QUIET_US) return G_SOURCE_CONTINUE;
    char payload[64];
    g_snprintf(payload, sizeof payload, "%" G_GUINT64_FORMAT ":%" G_GUINT64_FORMAT, ack->token, (guint64)verde_browser_linux_latest_sequence(browser));
    verde_browser_linux_queue_event(browser, VERDE_BROWSER_LINUX_EVENT_PAINT_ACK, payload);
    browser->paint_ack_source_id = 0;
    return G_SOURCE_REMOVE;
}

static void verde_browser_linux_on_paint_ack_script(GObject *object, GAsyncResult *result, gpointer user_data) {
    struct verde_browser_linux_paint_ack *ack = user_data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(object), result, &error);
    if (value != NULL) g_object_unref(value);
    if (error != NULL || ack->browser->paint_ack_pending != ack) {
        // Failed page script or a superseded request: no ack; the desktop
        // reports the capture as unavailable after its bound.
        if (error != NULL) g_error_free(error);
        if (ack->browser->paint_ack_pending == ack) ack->browser->paint_ack_pending = NULL;
        g_free(ack);
        return;
    }
    ack->browser->paint_ack_pending = NULL;
    ack->last_seen_sequence = verde_browser_linux_latest_sequence(ack->browser);
    ack->quiet_since_us = g_get_monotonic_time();
    ack->browser->paint_ack_source_id = g_timeout_add_full(G_PRIORITY_DEFAULT, VERDE_BROWSER_LINUX_PAINT_ACK_POLL_MS, verde_browser_linux_paint_ack_poll, ack, g_free);
}

/* Screenshot support: a hidden page past its paint grace renders again (and
 * re-arms the grace), then acks `token` once its frame is provably current. */
int verde_browser_linux_request_paint(struct verde_browser_linux *browser, guint64 token) {
    if (browser == NULL || browser->web_view == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (!browser->visible) verde_browser_linux_schedule_hidden_pause(browser);
    if (browser->paint_ack_source_id != 0) {
        g_source_remove(browser->paint_ack_source_id);
        browser->paint_ack_source_id = 0;
    }
    struct verde_browser_linux_paint_ack *ack = g_new0(struct verde_browser_linux_paint_ack, 1);
    ack->browser = browser;
    ack->token = token;
    // A superseded in-flight script frees its own ack when it finishes.
    browser->paint_ack_pending = ack;
    webkit_web_view_evaluate_javascript(browser->web_view, VERDE_BROWSER_LINUX_PAINT_ACK_SCRIPT, -1, NULL, "app://verde-paint-ack.js", NULL, verde_browser_linux_on_paint_ack_script, ack);
    return 1;
}

int verde_browser_linux_set_bounds(struct verde_browser_linux *browser, int x, int y, int width, int height) {
    if (browser == NULL || width <= 0 || height <= 0) return 0;
    (void)x;
    (void)y;
    if (browser->target_width == width && browser->target_height == height) return 1;
    verde_browser_linux_mark_active(browser);
    browser->target_width = width;
    browser->target_height = height;
    if (browser->wpe_view != NULL) verde_browser_linux_platform_apply_geometry(browser);
#if VERDE_BROWSER_LINUX_WITH_FDO
    else if (browser->view_backend != NULL) wpe_view_backend_dispatch_set_size(browser->view_backend, (uint32_t)width, (uint32_t)height);
#endif
    return 1;
}

int verde_browser_linux_resize(struct verde_browser_linux *browser, int width, int height) {
    return verde_browser_linux_set_bounds(browser, 0, 0, width, height);
}

int verde_browser_linux_navigate(struct verde_browser_linux *browser, const char *url) {
    if (browser == NULL || url == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    verde_browser_linux_begin_navigation(browser);
    webkit_web_view_load_uri(browser->web_view, url);
    return 1;
}

int verde_browser_linux_eval(struct verde_browser_linux *browser, const char *js) {
    if (browser == NULL || js == NULL) return 0;
    webkit_web_view_evaluate_javascript(browser->web_view, js, -1, NULL, "app://verde-eval.js", NULL, verde_browser_linux_on_eval_finished, browser);
    return 1;
}

int verde_browser_linux_post_json(struct verde_browser_linux *browser, const char *json) {
    if (browser == NULL || json == NULL) return 0;
    char *script = g_strdup_printf("(function(){const payload=%s;window.dispatchEvent(new MessageEvent('verde-host-message',{data:payload}));})()", json);
    verde_browser_linux_run_internal_script(browser, script);
    g_free(script);
    return 1;
}

int verde_browser_linux_go_back(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (webkit_web_view_can_go_back(browser->web_view)) {
        verde_browser_linux_begin_navigation(browser);
        webkit_web_view_go_back(browser->web_view);
    }
    return 1;
}

int verde_browser_linux_go_forward(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (webkit_web_view_can_go_forward(browser->web_view)) {
        verde_browser_linux_begin_navigation(browser);
        webkit_web_view_go_forward(browser->web_view);
    }
    return 1;
}

int verde_browser_linux_reload(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    verde_browser_linux_begin_navigation(browser);
    webkit_web_view_reload(browser->web_view);
    return 1;
}

/* libwpe's focused activity state sets both IsFocused and WindowIsActive; WPE Platform
 * splits them into view focus and the toplevel ACTIVE state. WebKit only shows the caret
 * and focus ring in an active window, so toggle both together. */
static void verde_browser_linux_platform_set_active(struct verde_browser_linux *browser, gboolean active) {
    WPEToplevel *toplevel = wpe_view_get_toplevel(browser->wpe_view);
    if (toplevel == NULL) return;
    const WPEToplevelState state = wpe_toplevel_get_state(toplevel);
    const WPEToplevelState next = active ? (WPEToplevelState)(state | WPE_TOPLEVEL_STATE_ACTIVE) : (WPEToplevelState)(state & ~WPE_TOPLEVEL_STATE_ACTIVE);
    if (next != state) wpe_toplevel_state_changed(toplevel, next);
}

int verde_browser_linux_focus(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        verde_browser_linux_platform_set_active(browser, TRUE);
        wpe_view_focus_in(browser->wpe_view);
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    else if (browser->view_backend != NULL) wpe_view_backend_add_activity_state(browser->view_backend, wpe_view_activity_state_focused);
#endif
    return 1;
}

int verde_browser_linux_blur(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    if (browser->wpe_view != NULL) {
        wpe_view_focus_out(browser->wpe_view);
        verde_browser_linux_platform_set_active(browser, FALSE);
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    else if (browser->view_backend != NULL) wpe_view_backend_remove_activity_state(browser->view_backend, wpe_view_activity_state_focused);
#endif
    return 1;
}

static gboolean verde_browser_linux_wait_timeout(gpointer data) {
    (void)data;
    return G_SOURCE_REMOVE;
}

/* Blocks the helper's main thread until a GLib source dispatches (WebKit IPC,
 * frame timers), the stdin reader calls verde_browser_linux_wakeup, or
 * max_wait_ms elapses. Replaces a 1ms sleep/poll loop that kept every idle
 * helper waking ~1000 times a second. */
void verde_browser_linux_wait_for_work(unsigned int max_wait_ms) {
    GMainContext *context = g_main_context_default();
    GSource *timeout = g_timeout_source_new(max_wait_ms);
    g_source_set_callback(timeout, verde_browser_linux_wait_timeout, NULL, NULL);
    g_source_attach(timeout, context);
    g_main_context_iteration(context, TRUE);
    g_source_destroy(timeout);
    g_source_unref(timeout);
}

/* Thread-safe: interrupts verde_browser_linux_wait_for_work. The wakeup is
 * latched, so a call that lands before the wait starts is not lost. */
void verde_browser_linux_wakeup(void) {
    g_main_context_wakeup(g_main_context_default());
}

int verde_browser_linux_poll_event(struct verde_browser_linux *browser, int *kind, char **payload) {
    if (browser == NULL || kind == NULL || payload == NULL) return 0;
    while (g_main_context_pending(NULL)) {
        g_main_context_iteration(NULL, FALSE);
    }
    struct verde_browser_linux_event *event = g_queue_pop_head(browser->events);
    if (event == NULL) return 0;
    *kind = event->kind;
    *payload = event->payload;
    g_free(event);
    return 1;
}

int verde_browser_linux_poll_frame(
    struct verde_browser_linux *browser,
    char **path,
    uint64_t *sequence,
    int *slot,
    int *width,
    int *height,
    size_t *byte_len,
    uint64_t *exported_at_ns,
    uint64_t *published_at_ns
) {
    if (browser == NULL || path == NULL || sequence == NULL || slot == NULL || width == NULL || height == NULL ||
        byte_len == NULL || exported_at_ns == NULL || published_at_ns == NULL) return 0;
    while (g_main_context_pending(NULL)) {
        g_main_context_iteration(NULL, FALSE);
    }
    const gboolean shm_ready = browser->frame_dirty && browser->frame_ready_slot >= 0;
    if (browser->dmabuf_frame_dirty && (!shm_ready || browser->dmabuf_frame_sequence < browser->frame_ready_sequence)) {
        /* Zero-copy frame: pixels and fds went over the frame socket (same sequence). */
        *path = NULL;
        *sequence = browser->dmabuf_frame_sequence;
        *slot = VBF_DMABUF_FRAME_SLOT;
        *width = browser->dmabuf_frame_width;
        *height = browser->dmabuf_frame_height;
        *byte_len = 0;
        *exported_at_ns = (uint64_t)MAX(browser->dmabuf_frame_exported_at_us, 0) * 1000u;
        *published_at_ns = (uint64_t)MAX(browser->dmabuf_frame_published_at_us, 0) * 1000u;
        browser->dmabuf_frame_dirty = FALSE;
        return 1;
    }
    if (!shm_ready) return 0;
    *path = NULL;
    *sequence = (uint64_t)browser->frame_ready_sequence;
    *slot = browser->frame_ready_slot;
    *width = browser->frame_width;
    *height = browser->frame_height;
    *byte_len = browser->frame_byte_len;
    *exported_at_ns = (uint64_t)MAX(browser->frame_exported_at_us, 0) * 1000u;
    *published_at_ns = (uint64_t)MAX(browser->frame_published_at_us, 0) * 1000u;
    browser->frame_dirty = FALSE;
    return 1;
}

int verde_browser_linux_release_frame_slot(struct verde_browser_linux *browser, unsigned int slot, uint64_t sequence) {
    if (browser == NULL || slot >= VERDE_BROWSER_LINUX_FRAME_SLOT_COUNT) return 0;
    if (!browser->frame_slots_owned[slot] || browser->frame_slot_sequences[slot] != sequence) return 0;
    browser->frame_slots_owned[slot] = FALSE;
    browser->frame_slot_sequences[slot] = 0;
    browser->metric_slot_releases += 1;
    (void)verde_browser_linux_publish_deferred_frame(browser, slot);
    return 1;
}

int verde_browser_linux_test_deferred_frame_publishes_on_release(void) {
    struct verde_browser_linux browser = {0};
    unsigned char slot_pixels[4] = {0};
    unsigned char deferred_pixels[4] = {11, 22, 33, 44};

    browser.frame_slots[1] = slot_pixels;
    browser.frame_slots_ready[1] = TRUE;
    browser.frame_slots_owned[1] = TRUE;
    browser.frame_slot_sequences[1] = 7;
    browser.frame_next_sequence = 7;
    browser.deferred_bgra = deferred_pixels;
    browser.deferred_bgra_len = sizeof(deferred_pixels);
    browser.deferred_frame_width = 1;
    browser.deferred_frame_height = 1;
    browser.deferred_frame_byte_len = sizeof(deferred_pixels);
    browser.deferred_frame_exported_at_us = 123;
    browser.deferred_frame_ready = TRUE;

    if (!verde_browser_linux_release_frame_slot(&browser, 1, 7)) return 0;
    return browser.frame_dirty &&
        browser.frame_ready_slot == 1 &&
        browser.frame_ready_sequence == 8 &&
        browser.frame_slots_owned[1] &&
        browser.frame_slot_sequences[1] == 8 &&
        !browser.deferred_frame_ready &&
        memcmp(slot_pixels, deferred_pixels, sizeof(slot_pixels)) == 0;
}

/* ---- WPE Platform API input. Coordinates are logical (CSS) pixels of the view, the
 * same space as resize/show sizes; WebKit maps them to device pixels with the toplevel
 * scale. */

static WPEModifiers verde_browser_linux_platform_modifiers(struct verde_browser_linux *browser, unsigned int modifiers) {
    guint mask = 0;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_CTRL) != 0) mask |= WPE_MODIFIER_KEYBOARD_CONTROL;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_SHIFT) != 0) mask |= WPE_MODIFIER_KEYBOARD_SHIFT;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_ALT) != 0) mask |= WPE_MODIFIER_KEYBOARD_ALT;
    if ((modifiers & VERDE_BROWSER_LINUX_MOD_SUPER) != 0) mask |= WPE_MODIFIER_KEYBOARD_META;
    /* pointer_modifiers holds WPE platform button bits on this backend. */
    return (WPEModifiers)(mask | browser->pointer_modifiers);
}

static guint verde_browser_linux_platform_button_modifier(guint button) {
    switch (button) {
    case WPE_BUTTON_PRIMARY: return WPE_MODIFIER_POINTER_BUTTON1;
    case WPE_BUTTON_MIDDLE: return WPE_MODIFIER_POINTER_BUTTON2;
    case WPE_BUTTON_SECONDARY: return WPE_MODIFIER_POINTER_BUTTON3;
    case 4: return WPE_MODIFIER_POINTER_BUTTON4;
    case 5: return WPE_MODIFIER_POINTER_BUTTON5;
    default: return 0;
    }
}

static void verde_browser_linux_platform_dispatch(struct verde_browser_linux *browser, WPEEvent *event) {
    if (event == NULL) return;
    wpe_view_event(browser->wpe_view, event);
    wpe_event_unref(event);
}

static void verde_browser_linux_platform_mouse_move(struct verde_browser_linux *browser, double x, double y, unsigned int modifiers) {
    const double dx = x - browser->pointer_x;
    const double dy = y - browser->pointer_y;
    browser->pointer_x = x;
    browser->pointer_y = y;
    verde_browser_linux_platform_dispatch(browser, wpe_event_pointer_move_new(WPE_EVENT_POINTER_MOVE, browser->wpe_view, WPE_INPUT_SOURCE_MOUSE,
        verde_browser_linux_now_ms(), verde_browser_linux_platform_modifiers(browser, modifiers), x, y, dx, dy));
}

static void verde_browser_linux_platform_mouse_button(struct verde_browser_linux *browser, double x, double y, unsigned int button, int down, unsigned int modifiers) {
    /* Protocol buttons follow X11 (1 left, 2 middle, 3 right) like WPE_BUTTON_*; only
     * libwpe swaps 2 and 3 (protocol_to_wpe_button). */
    const guint wpe_button = button;
    const guint32 time = verde_browser_linux_now_ms();
    const guint button_modifier = verde_browser_linux_platform_button_modifier(wpe_button);
    browser->pointer_x = x;
    browser->pointer_y = y;
    guint press_count = 0; /* only DOWN events carry a press count */
    if (down != 0) {
        press_count = wpe_view_compute_press_count(browser->wpe_view, x, y, wpe_button, time);
        browser->pointer_modifiers |= button_modifier;
    } else {
        browser->pointer_modifiers &= ~button_modifier;
    }
    verde_browser_linux_platform_dispatch(browser, wpe_event_pointer_button_new(down != 0 ? WPE_EVENT_POINTER_DOWN : WPE_EVENT_POINTER_UP,
        browser->wpe_view, WPE_INPUT_SOURCE_MOUSE, time, verde_browser_linux_platform_modifiers(browser, modifiers), wpe_button, x, y, press_count));
}

static void verde_browser_linux_platform_mouse_wheel(struct verde_browser_linux *browser, double x, double y, double delta_x, double delta_y, double wheel_multiplier, unsigned int modifiers) {
    /* Same distance as the fdo path: integral (notch) deltas move 40 px per notch, fractional
     * (touchpad) deltas 96 px per unit, both times the user's multiplier. Positive protocol
     * deltas scroll up/left, as with the libwpe axis events. WebKit multiplies precise
     * scroll deltas by 2.5 (VERDE_BROWSER_LINUX_PRECISE_SCROLL_MULTIPLIER, as in WebKitGTK);
     * divide it out so both backends scroll the same distance. */
    const gboolean smooth = verde_browser_linux_wheel_is_smooth(delta_x, delta_y);
    /* WPE Platform deltas are logical px; divide by the device scale to match the fdo
     * path, where WebKit converts device px deltas to CSS px. */
    const double device_scale = browser->device_scale > 0.0 ? browser->device_scale : 1.0;
    const double delta_scale = verde_browser_linux_wheel_delta_scale(smooth, wheel_multiplier) / VERDE_BROWSER_LINUX_PRECISE_SCROLL_MULTIPLIER / device_scale;
    verde_browser_linux_platform_dispatch(browser, wpe_event_scroll_new(browser->wpe_view, WPE_INPUT_SOURCE_MOUSE, verde_browser_linux_now_ms(),
        verde_browser_linux_platform_modifiers(browser, modifiers), delta_x * delta_scale, delta_y * delta_scale, TRUE, FALSE, x, y));
}

static void verde_browser_linux_platform_key(struct verde_browser_linux *browser, unsigned int key_code, int down, unsigned int modifiers) {
    /* Protocol key codes are X keysyms (>= 0xff00) or Unicode code points. */
    const guint keyval = key_code >= 0xff00u ? key_code : wpe_unicode_to_keyval(key_code);
    guint keycode = 0;
    WPEKeymap *keymap = wpe_display_get_keymap(browser->wpe_display);
    WPEKeymapEntry *entries = NULL;
    guint n_entries = 0;
    if (keymap != NULL && wpe_keymap_get_entries_for_keyval(keymap, keyval, &entries, &n_entries) && n_entries > 0) keycode = entries[0].keycode;
    g_free(entries);
    verde_browser_linux_platform_dispatch(browser, wpe_event_keyboard_new(down != 0 ? WPE_EVENT_KEYBOARD_KEY_DOWN : WPE_EVENT_KEYBOARD_KEY_UP,
        browser->wpe_view, WPE_INPUT_SOURCE_KEYBOARD, verde_browser_linux_now_ms(), verde_browser_linux_platform_modifiers(browser, modifiers), keycode, keyval));
}

/* Pointer input arrives in device px: the GUI sends physical pane coordinates for scaled
 * WPE textures (see browserPointerCoordinate) and automation multiplies logical coordinates
 * by the device scale. libwpe (fdo) pointer events take device px as-is (WebKit divides by
 * the device scale factor); WPE Platform events are logical, so divide here. */
#if VERDE_BROWSER_LINUX_WITH_FDO
static int verde_browser_linux_fdo_coord(const struct verde_browser_linux *browser, double v) {
    (void)browser;
    return (int)v;
}
#endif

static double verde_browser_linux_platform_coord(const struct verde_browser_linux *browser, double v) {
    return browser->device_scale > 0.0 ? v / browser->device_scale : v;
}

int verde_browser_linux_mouse_move(struct verde_browser_linux *browser, double x, double y, unsigned int modifiers) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        verde_browser_linux_platform_mouse_move(browser, verde_browser_linux_platform_coord(browser, x), verde_browser_linux_platform_coord(browser, y), modifiers);
        return 1;
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->view_backend == NULL) return 0;
    struct wpe_input_pointer_event event = {
        .type = wpe_input_pointer_event_type_motion,
        .time = verde_browser_linux_now_ms(),
        .x = verde_browser_linux_fdo_coord(browser, x),
        .y = verde_browser_linux_fdo_coord(browser, y),
        .button = 0,
        .state = 0,
        .modifiers = verde_browser_linux_encode_modifiers(modifiers) | browser->pointer_modifiers,
    };
    wpe_view_backend_dispatch_pointer_event(browser->view_backend, &event);
    return 1;
#else
    return 0;
#endif
}

int verde_browser_linux_mouse_button(struct verde_browser_linux *browser, double x, double y, unsigned int button, int down, unsigned int modifiers) {
    if (browser == NULL || button == 0) return 0;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        verde_browser_linux_platform_mouse_button(browser, verde_browser_linux_platform_coord(browser, x), verde_browser_linux_platform_coord(browser, y), button, down, modifiers);
        return 1;
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->view_backend == NULL) return 0;
    const unsigned int wpe_button = verde_browser_linux_protocol_to_wpe_button(button);
    const guint32 button_modifier = verde_browser_linux_pointer_button_modifier(wpe_button);
    if (down != 0) browser->pointer_modifiers |= button_modifier;
    else browser->pointer_modifiers &= ~button_modifier;
    struct wpe_input_pointer_event event = {
        .type = wpe_input_pointer_event_type_button,
        .time = verde_browser_linux_now_ms(),
        .x = verde_browser_linux_fdo_coord(browser, x),
        .y = verde_browser_linux_fdo_coord(browser, y),
        .button = wpe_button,
        .state = down != 0 ? 1u : 0u,
        .modifiers = verde_browser_linux_encode_modifiers(modifiers) | browser->pointer_modifiers,
    };
    wpe_view_backend_dispatch_pointer_event(browser->view_backend, &event);
    return 1;
#else
    return 0;
#endif
}

int verde_browser_linux_mouse_wheel(struct verde_browser_linux *browser, double x, double y, double delta_x, double delta_y, double wheel_multiplier, unsigned int modifiers) {
    if (browser == NULL) return 0;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        verde_browser_linux_platform_mouse_wheel(browser, verde_browser_linux_platform_coord(browser, x), verde_browser_linux_platform_coord(browser, y), delta_x, delta_y, wheel_multiplier, modifiers);
        return 1;
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->view_backend == NULL) return 0;
    const double delta_scale = verde_browser_linux_wheel_delta_scale(verde_browser_linux_wheel_is_smooth(delta_x, delta_y), wheel_multiplier);
    // Smooth 2D events preserve their magnitude in WebKit. Legacy discrete
    // events preserve only direction, making every configured speed identical.
    struct wpe_input_axis_2d_event event = {
        .base = {
            .type = verde_browser_linux_wheel_dispatch_type(),
            .time = verde_browser_linux_now_ms(),
            .x = verde_browser_linux_fdo_coord(browser, x),
            .y = verde_browser_linux_fdo_coord(browser, y),
            .axis = 0,
            .value = 0,
            .modifiers = verde_browser_linux_encode_modifiers(modifiers) | browser->pointer_modifiers,
        },
        /* As before the port: WebKit divides these by the device scale, so a notch
         * scrolls (40 px x multiplier) / scale CSS px. */
        .x_axis = delta_x * delta_scale,
        .y_axis = delta_y * delta_scale,
    };
    wpe_view_backend_dispatch_axis_event(browser->view_backend, &event.base);
    return 1;
#else
    return 0;
#endif
}

int verde_browser_linux_key_input(struct verde_browser_linux *browser, unsigned int key_code, int down, unsigned int modifiers) {
    if (browser == NULL || key_code == 0) return 0;
    verde_browser_linux_mark_active(browser);
    if (browser->wpe_view != NULL) {
        verde_browser_linux_platform_key(browser, key_code, down, modifiers);
        return 1;
    }
#if VERDE_BROWSER_LINUX_WITH_FDO
    if (browser->view_backend == NULL) return 0;
    struct wpe_input_keyboard_event event = {
        .time = verde_browser_linux_now_ms(),
        .key_code = key_code,
        .hardware_key_code = verde_browser_linux_key_code_to_hardware(key_code),
        .pressed = down != 0,
        .modifiers = verde_browser_linux_encode_modifiers(modifiers),
    };
    wpe_view_backend_dispatch_keyboard_event(browser->view_backend, &event);
    return 1;
#else
    return 0;
#endif
}

int verde_browser_linux_text_input(struct verde_browser_linux *browser, const char *text, unsigned int modifiers) {
    static const char script[] =
        "const el=document.activeElement;"
        "if(!el)return false;"
        "if(el.isContentEditable){document.execCommand('insertText',false,text);return true;}"
        "if(el instanceof HTMLInputElement||el instanceof HTMLTextAreaElement){"
        "const start=el.selectionStart??el.value.length;"
        "const end=el.selectionEnd??el.value.length;"
        "const before=el.value.slice(0,start);"
        "const after=el.value.slice(end);"
        "el.value=before+text+after;"
        "const next=start+text.length;"
        "if(el.setSelectionRange)el.setSelectionRange(next,next);"
        "el.dispatchEvent(new InputEvent('input',{bubbles:true,data:text,inputType:'insertText'}));"
        "return true;"
        "}"
        "return true;";
    if (browser == NULL || browser->web_view == NULL || text == NULL || text[0] == '\0') return 0;
    verde_browser_linux_mark_active(browser);
    char *sanitized = NULL;
    const char *valid_text = text;
    if (!g_utf8_validate(text, -1, NULL)) {
        sanitized = g_utf8_make_valid(text, -1);
        valid_text = sanitized;
    }
    GVariantBuilder builder;
    g_variant_builder_init(&builder, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&builder, "{sv}", "text", g_variant_new_string(valid_text));
    GVariant *arguments = g_variant_ref_sink(g_variant_builder_end(&builder));
    webkit_web_view_call_async_javascript_function(
        browser->web_view,
        script,
        -1,
        arguments,
        NULL,
        "app://verde-browser-input.js",
        NULL,
        verde_browser_linux_on_internal_async_js_finished,
        browser
    );
    g_variant_unref(arguments);
    g_free(sanitized);
    (void)modifiers;
    return 1;
}

static gboolean verde_browser_linux_perform_context_menu_stock_action(struct verde_browser_linux *browser, WebKitContextMenuAction action) {
    if (browser == NULL || browser->web_view == NULL) return FALSE;
    switch (action) {
    case WEBKIT_CONTEXT_MENU_ACTION_GO_BACK:
        if (webkit_web_view_can_go_back(browser->web_view)) webkit_web_view_go_back(browser->web_view);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_GO_FORWARD:
        if (webkit_web_view_can_go_forward(browser->web_view)) webkit_web_view_go_forward(browser->web_view);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_STOP:
        webkit_web_view_stop_loading(browser->web_view);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_RELOAD:
        webkit_web_view_reload(browser->web_view);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_COPY:
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_COPY);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_CUT:
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_CUT);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_PASTE:
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_PASTE);
        return TRUE;
    case WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT:
        // Only WebKit's supplied GAction retains the clicked-node hit test.
        // A generic inspector toggle would open developer tools at no element.
        return FALSE;
    default:
        return FALSE;
    }
}

static gboolean verde_browser_linux_context_label_equals(const gchar *label, const char *expected) {
    if (label == NULL || expected == NULL) return FALSE;
    const unsigned char *cursor = (const unsigned char *)label;
    const unsigned char *target = (const unsigned char *)expected;
    while (*cursor != '\0' && *target != '\0') {
        if (*cursor == '_') {
            cursor += 1;
            continue;
        }
        if (g_ascii_tolower(*cursor) != g_ascii_tolower(*target)) return FALSE;
        cursor += 1;
        target += 1;
    }
    while (*cursor == '_') cursor += 1;
    return *cursor == '\0' && *target == '\0';
}

static gboolean verde_browser_linux_perform_context_menu_label_action(struct verde_browser_linux *browser, const gchar *label) {
    if (browser == NULL || browser->web_view == NULL || label == NULL) return FALSE;
    if (verde_browser_linux_context_label_equals(label, "Back")) {
        if (webkit_web_view_can_go_back(browser->web_view)) webkit_web_view_go_back(browser->web_view);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Forward")) {
        if (webkit_web_view_can_go_forward(browser->web_view)) webkit_web_view_go_forward(browser->web_view);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Stop")) {
        webkit_web_view_stop_loading(browser->web_view);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Reload")) {
        webkit_web_view_reload(browser->web_view);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Copy")) {
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_COPY);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Cut")) {
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_CUT);
        return TRUE;
    }
    if (verde_browser_linux_context_label_equals(label, "Paste")) {
        webkit_web_view_execute_editing_command(browser->web_view, WEBKIT_EDITING_COMMAND_PASTE);
        return TRUE;
    }
    return FALSE;
}

int verde_browser_linux_context_menu_activate(struct verde_browser_linux *browser, unsigned int index) {
    if (browser == NULL) return 0;
    if (browser->option_menu != NULL) {
        if (index >= webkit_option_menu_get_n_items(browser->option_menu)) return 0;
        WebKitOptionMenuItem *item = webkit_option_menu_get_item(browser->option_menu, index);
        if (item == NULL || !webkit_option_menu_item_is_enabled(item) || webkit_option_menu_item_is_group_label(item)) return 0;
        webkit_option_menu_activate_item(browser->option_menu, index);
        verde_browser_linux_mark_active(browser);
        verde_browser_linux_clear_context_menu(browser, TRUE);
        return 1;
    }
    if (index >= browser->context_item_count) {
        if (verde_browser_linux_frame_log_enabled()) {
            fprintf(stderr, "verde-browser-linux WPE context-menu activate ignored index=%u count=%u\n", index, browser->context_item_count);
            fflush(stderr);
        }
        return 0;
    }
    struct verde_browser_linux_context_menu_item *item = &browser->context_items[index];
    if (!item->enabled || item->separator || item->submenu) {
        if (verde_browser_linux_frame_log_enabled()) {
            fprintf(stderr, "verde-browser-linux WPE context-menu activate disabled index=%u enabled=%d separator=%d submenu=%d\n",
                index,
                item->enabled,
                item->separator,
                item->submenu
            );
            fflush(stderr);
        }
        return 0;
    }

    gboolean handled = FALSE;
    const gboolean is_inspect = item->stock_action == WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT ||
        verde_browser_linux_context_label_equals(item->label, "Inspect Element");
    if (item->action != NULL && g_action_get_enabled(item->action)) {
        g_action_activate(item->action, item->target);
        handled = TRUE;
    }
    if (!handled) handled = verde_browser_linux_perform_context_menu_stock_action(browser, item->stock_action);
    if (!handled) handled = verde_browser_linux_perform_context_menu_label_action(browser, item->label);
    if (handled && is_inspect) verde_browser_linux_open_remote_inspector(browser);
    verde_browser_linux_mark_active(browser);
    if (verde_browser_linux_frame_log_enabled()) {
        fprintf(stderr, "verde-browser-linux WPE context-menu activate index=%u handled=%d label=%s\n",
            index,
            handled,
            item->label != NULL ? item->label : ""
        );
        fflush(stderr);
    }
    verde_browser_linux_clear_context_menu(browser, TRUE);
    return 1;
}

int verde_browser_linux_context_menu_dismiss(struct verde_browser_linux *browser) {
    if (browser == NULL) return 0;
    verde_browser_linux_clear_context_menu(browser, TRUE);
    return 1;
}

void verde_browser_linux_free_string(char *payload) {
    g_free(payload);
}

#ifdef VERDE_BROWSER_LINUX_TESTING
struct verde_browser_linux_test_eval_state {
    gboolean done;
    char *result;
};

static gboolean verde_browser_linux_test_noop_render_buffer(void *user, WPEView *view, WPEBuffer *buffer, const WPERectangle *damage, guint n_damage) {
    (void)user;
    (void)damage;
    (void)n_damage;
    wpe_view_buffer_rendered(view, buffer);
    wpe_view_buffer_released(view, buffer);
    return TRUE;
}

static void verde_browser_linux_test_on_load_changed(WebKitWebView *web_view, WebKitLoadEvent load_event, gpointer user_data) {
    (void)web_view;
    gboolean *finished = user_data;
    if (load_event == WEBKIT_LOAD_FINISHED) *finished = TRUE;
}

static void verde_browser_linux_test_on_eval_done(GObject *object, GAsyncResult *result, gpointer user_data) {
    struct verde_browser_linux_test_eval_state *state = user_data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(object), result, &error);
    if (error != NULL) {
        state->result = g_strdup_printf("EVAL_ERROR:%s", error->message);
        g_error_free(error);
    } else if (value != NULL) {
        state->result = verde_browser_linux_value_to_json_or_string(value);
        g_object_unref(value);
    } else {
        state->result = g_strdup("null");
    }
    state->done = TRUE;
}

static gboolean verde_browser_linux_test_wait_until(const gboolean *flag, gint64 timeout_us) {
    const gint64 deadline = g_get_monotonic_time() + timeout_us;
    while (!(*flag)) {
        if (g_get_monotonic_time() >= deadline) return FALSE;
        g_main_context_iteration(NULL, FALSE);
        if (!(*flag)) g_usleep(1000);
    }
    return TRUE;
}

static char *verde_browser_linux_test_eval_sync(WebKitWebView *web_view, const char *script) {
    struct verde_browser_linux_test_eval_state *state = g_new0(struct verde_browser_linux_test_eval_state, 1);
    webkit_web_view_evaluate_javascript(web_view, script, -1, NULL, "app://verde-test.js", NULL, verde_browser_linux_test_on_eval_done, state);
    /* After a timeout the callback may still run, so the state is left to it. */
    if (!verde_browser_linux_test_wait_until(&state->done, 10 * G_USEC_PER_SEC)) return g_strdup("EVAL_TIMEOUT");
    char *result = state->result;
    g_free(state);
    return result;
}

char *verde_browser_linux_test_text_input_roundtrip(void) {
    struct verde_browser_linux *browser = g_new0(struct verde_browser_linux, 1);
    browser->events = g_queue_new();
    browser->target_width = 640;
    browser->target_height = 480;
    browser->device_scale = 1.0;

    const struct verde_wpe_sink sink = {
        .render_buffer = verde_browser_linux_test_noop_render_buffer,
        .buffers_changed = NULL,
        .user = NULL,
    };
    GError *error = NULL;
    browser->wpe_display = verde_wpe_display_new(NULL, 0, FALSE, &sink, &error);
    if (browser->wpe_display == NULL) {
        char *msg = g_strdup_printf("DISPLAY_ERROR:%s", error != NULL ? error->message : "unknown");
        g_clear_error(&error);
        g_queue_free(browser->events);
        g_free(browser);
        return msg;
    }

    WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
    WebKitSettings *settings = webkit_settings_new();
    browser->web_view = WEBKIT_WEB_VIEW(g_object_new(
        WEBKIT_TYPE_WEB_VIEW,
        "display", browser->wpe_display,
        "web-context", verde_browser_linux_web_context(),
        "network-session", session,
        "settings", settings,
        NULL
    ));
    g_object_unref(settings);
    browser->wpe_view = webkit_web_view_get_wpe_view(browser->web_view);
    verde_browser_linux_platform_apply_geometry(browser);
    wpe_view_map(browser->wpe_view);

    gboolean loaded = FALSE;
    gulong load_sig = g_signal_connect(browser->web_view, "load-changed", G_CALLBACK(verde_browser_linux_test_on_load_changed), &loaded);
    webkit_web_view_load_html(
        browser->web_view,
        "<!doctype html><html><body>"
        "<textarea id=\"ta\"></textarea>"
        /* pre-wrap: with normal white space the editor itself turns a tab into a space. */
        "<div id=\"ce\" contenteditable=\"true\" style=\"white-space:pre-wrap\"></div>"
        "<script>window.__pwned=0;</script>"
        "</body></html>",
        "http://localhost/"
    );
    if (!verde_browser_linux_test_wait_until(&loaded, 10 * G_USEC_PER_SEC)) {
        g_signal_handler_disconnect(browser->web_view, load_sig);
        g_object_unref(browser->web_view);
        g_object_unref(session);
        g_object_unref(browser->wpe_display);
        g_queue_free(browser->events);
        g_free(browser);
        return g_strdup("LOAD_TIMEOUT");
    }
    g_signal_handler_disconnect(browser->web_view, load_sig);

    char *focus_ta = verde_browser_linux_test_eval_sync(browser->web_view, "document.getElementById('ta').focus(); true");
    g_free(focus_ta);
    verde_browser_linux_text_input(browser, "it's \"quoted\" `tick` \\slash\nline2\ttab", 0);
    verde_browser_linux_text_input(browser, "\xF0\x9F\x98\x80\xE2\x80\xA8\xE2\x80\xA9</script>';window.__pwned=1;const _='", 0);
    verde_browser_linux_text_input(browser, "\xFF\xFEok", 0);

    char *focus_ce = verde_browser_linux_test_eval_sync(
        browser->web_view,
        "(() => { const ce = document.getElementById('ce'); ce.focus(); const r = document.createRange(); r.selectNodeContents(ce); r.collapse(true); const s = window.getSelection(); s.removeAllRanges(); s.addRange(r); return true; })()"
    );
    g_free(focus_ce);
    verde_browser_linux_text_input(browser, "a'b\"c`d\\e\t", 0);
    verde_browser_linux_text_input(browser, "\xF0\x9F\x98\x80\xE2\x80\xA8\xE2\x80\xA9</script>';window.__pwned=2;const _='", 0);
    verde_browser_linux_text_input(browser, "\x80tail", 0);

    char *snapshot = verde_browser_linux_test_eval_sync(
        browser->web_view,
        "JSON.stringify({ ta: document.getElementById('ta').value, ce: document.getElementById('ce').textContent, pwned: window.__pwned })"
    );

    g_object_unref(browser->web_view);
    g_object_unref(session);
    g_object_unref(browser->wpe_display);
    while (!g_queue_is_empty(browser->events)) {
        struct verde_browser_linux_event *ev = g_queue_pop_head(browser->events);
        if (ev != NULL) {
            g_free(ev->payload);
            g_free(ev);
        }
    }
    g_queue_free(browser->events);
    g_free(browser);
    return snapshot;
}
#endif
