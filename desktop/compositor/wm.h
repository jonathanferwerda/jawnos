/* The compositor's window-manager policy, kept free of wlroots and I/O.
 *
 * The wlroots glue in main.c owns surfaces, seats and the scene graph; this
 * model owns the rules every window shares: which window is the JawnOS page,
 * what floats, the stack order, desks and the usable area left by the session
 * bar. Keeping it pure lets the policy be unit-tested without a compositor.
 */
#ifndef JAWNOS_WM_H
#define JAWNOS_WM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define JW_MAX_WINDOWS 128
#define JW_MAX_PAGE_WINDOWS 128
#define JW_APP_MAX 128
#define JW_TITLE_MAX 256
#define JW_PAGE_ID_MAX 64
#define JW_MAX_PAGE_ACTIONS 32
#define JW_PAGE_ACTION_MAX 24

/* A content surface for one page-reported window sets this app_id prefix
 * followed by the page window id. The compositor binds the toplevel to that
 * registry row instead of treating it as a native window. */
#define JW_PAGE_SURFACE_PREFIX "jawnos-window:"

/* The native jawn-ui coordinator bar sets this xdg app_id. It is a bar, not a
 * window: the model pins it to a strip across the bottom of the usable area
 * rather than the floating 70% default, keeps it on every desk, and leaves it
 * out of the window list and cycle. */
#define JW_COORDINATOR_APP "jawnos-coordinator"
#define JW_COORDINATOR_BAR_HEIGHT 32

struct jw_rect {
	int x, y, width, height;
};

typedef struct jw_window {
	uint32_t id;
	char app_id[JW_APP_MAX];
	char title[JW_TITLE_MAX];
	struct jw_rect geometry;
	struct jw_rect restore_geometry;
	bool mapped;
	bool floating;
	bool minimized;
	bool fullscreen;
	bool focused;
	uint32_t desk;
	uint64_t stack; /* higher is nearer the top */
} jw_window;

/* An in-page window reported by the Manager page. The model keeps its
 * identity, geometry, desk and stack so the page and native windows can be
 * ordered together; a dedicated content surface may bind to the row. */
typedef struct jw_page_window {
	char id[JW_PAGE_ID_MAX];
	char app_id[JW_APP_MAX];
	char title[JW_TITLE_MAX];
	struct jw_rect geometry;
	uint32_t desk;
	uint64_t stack; /* the page's reported z/order */
	bool visible;
	bool focused;
	bool surface; /* a compositor toplevel is bound to this row */
} jw_page_window;

typedef struct jw_stack_row {
	bool page;
	const jw_window *window;
	const jw_page_window *page_window;
	uint64_t stack;
	bool occluded; /* a higher visible row covers this rect completely */
} jw_stack_row;

/* One window-control action a page-surface title bar asked the page to run.
 * The page drains these over IPC and applies them to its DOM windows. */
typedef struct jw_page_action {
	char id[JW_PAGE_ID_MAX];
	char action[JW_PAGE_ACTION_MAX];
} jw_page_action;

typedef struct jw_wm {
	jw_window windows[JW_MAX_WINDOWS];
	size_t count;
	jw_page_window page_windows[JW_MAX_PAGE_WINDOWS];
	size_t page_count;
	jw_page_action page_actions[JW_MAX_PAGE_ACTIONS];
	size_t page_action_count;
	uint32_t next_id;
	uint64_t next_stack;
	uint32_t active_desk;
	/* The page window id whose row held focus, so a page-windows clear
	 * followed by the page's re-report keeps focus on the same row. */
	char focused_page_id[JW_PAGE_ID_MAX];
	struct jw_rect output;
	struct jw_rect usable;
} jw_wm;

void jw_wm_init(jw_wm *wm, int width, int height);
bool jw_is_page_app(const char *app_id);
/* True when app_id names the native coordinator bar (JW_COORDINATOR_APP). */
bool jw_is_coordinator_app(const char *app_id);

/* Parse a page-surface app_id (JW_PAGE_SURFACE_PREFIX + page window id). */
bool jw_page_surface_id(const char *app_id, char *out, size_t outlen);

/* Legacy content views cannot set a per-window app_id; they may name the row
 * in their xdg title instead: "jawnos-window:<id> [title]". */
bool jw_page_surface_title_id(const char *title, char *out, size_t outlen);

void jw_wm_set_usable(jw_wm *wm, struct jw_rect usable);
struct jw_rect jw_wm_usable_area(const jw_wm *wm);
/* The coordinator bar's geometry: a full-width strip at the bottom of usable. */
struct jw_rect jw_wm_coordinator_bar_rect(struct jw_rect usable);

jw_window *jw_wm_add(jw_wm *wm, uint32_t id, const char *app_id,
		const char *title);
jw_window *jw_wm_find(jw_wm *wm, uint32_t id);
jw_window *jw_wm_focused(const jw_wm *wm);
void jw_wm_update(jw_wm *wm, uint32_t id, const char *app_id,
		const char *title);
bool jw_wm_remove(jw_wm *wm, uint32_t id);
bool jw_wm_set_mapped(jw_wm *wm, uint32_t id, bool mapped);

bool jw_wm_focus(jw_wm *wm, uint32_t id);
bool jw_wm_set_geometry(jw_wm *wm, uint32_t id, struct jw_rect rect);
bool jw_wm_toggle_floating(jw_wm *wm, uint32_t id);
bool jw_wm_toggle_fullscreen(jw_wm *wm, uint32_t id);
bool jw_wm_set_minimized(jw_wm *wm, uint32_t id, bool minimized);

bool jw_wm_cycle(jw_wm *wm, int direction);
bool jw_wm_switch_desk(jw_wm *wm, uint32_t desk);

void jw_wm_layout(jw_wm *wm);
jw_window *jw_wm_at(jw_wm *wm, int x, int y);

/* Resize edges returned by jw_wm_resize_at (same bit positions as wlroots). */
#define JW_EDGE_NONE 0u
#define JW_EDGE_TOP (1u << 0)
#define JW_EDGE_BOTTOM (1u << 1)
#define JW_EDGE_LEFT (1u << 2)
#define JW_EDGE_RIGHT (1u << 3)

/* The topmost visible floating native window whose edge is within border
 * pixels of (x, y), with the matching resize edges in *edges. */
jw_window *jw_wm_resize_at(jw_wm *wm, int x, int y, int border,
	uint32_t *edges);

/* Visible windows on the active desk, bottom to top. Returns the count. */
size_t jw_wm_stack_order(const jw_wm *wm, jw_window **out, size_t max);

/* Page-window registry (reported over IPC by the Manager page). */
bool jw_wm_page_set(jw_wm *wm, const jw_page_window *row);
bool jw_wm_page_clear(jw_wm *wm);
jw_page_window *jw_wm_page_find(jw_wm *wm, const char *id);
size_t jw_wm_page_count(const jw_wm *wm);
const jw_page_window *jw_wm_page_at(const jw_wm *wm, size_t index);
bool jw_wm_page_is_visible(const jw_wm *wm, const jw_page_window *row);
bool jw_wm_page_set_surface(jw_wm *wm, const char *id, bool bound);
/* Focus one page window (clearing native focus); id NULL clears page focus. */
bool jw_wm_page_focus(jw_wm *wm, const char *id);
/* After a page report settles, refocus the top visible row if the focused
 * page row vanished or stayed hidden across a clear and re-report. */
void jw_wm_page_settle_focus(jw_wm *wm);

/* Queue a close/minimize/fullscreen action from a page-surface title bar.
 * take copies the pending actions FIFO (up to max) and removes them. */
bool jw_wm_page_action_add(jw_wm *wm, const char *id, const char *action);
size_t jw_wm_page_action_take(jw_wm *wm, jw_page_action *out, size_t max);
size_t jw_wm_page_action_take_for(jw_wm *wm, const char *id,
	jw_page_action *out, size_t max);

/* Every native and page window, bottom to top by stack. */
size_t jw_wm_stack_rows(const jw_wm *wm, jw_stack_row *out, size_t max);

#endif
