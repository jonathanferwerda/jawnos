#include "wm.h"

#include <stdio.h>
#include <string.h>

static void copy_string(char *dst, size_t size, const char *src) {
	if (src == NULL) {
		src = "";
	}
	snprintf(dst, size, "%s", src);
}

bool jw_is_page_app(const char *app_id) {
	if (app_id == NULL) {
		return false;
	}
	return strcmp(app_id, "jawnos") == 0
		|| strcmp(app_id, "jawnos-desktop") == 0;
}

bool jw_is_coordinator_app(const char *app_id) {
	if (app_id == NULL) {
		return false;
	}
	return strcmp(app_id, JW_COORDINATOR_APP) == 0;
}

struct jw_rect jw_wm_coordinator_bar_rect(struct jw_rect usable) {
	if (usable.width < 1) {
		usable.width = 1;
	}
	if (usable.height < 1) {
		usable.height = 1;
	}
	int height = JW_COORDINATOR_BAR_HEIGHT;
	if (height > usable.height) {
		height = usable.height;
	}
	return (struct jw_rect){
		usable.x,
		usable.y + usable.height - height,
		usable.width,
		height,
	};
}

bool jw_page_surface_id(const char *app_id, char *out, size_t outlen) {
	if (app_id == NULL || out == NULL || outlen == 0) {
		return false;
	}
	size_t plen = strlen(JW_PAGE_SURFACE_PREFIX);
	if (strncmp(app_id, JW_PAGE_SURFACE_PREFIX, plen) != 0) {
		return false;
	}
	const char *id = app_id + plen;
	if (*id == '\0') {
		return false;
	}
	copy_string(out, outlen, id);
	return true;
}

bool jw_page_surface_title_id(const char *title, char *out, size_t outlen) {
	if (title == NULL || out == NULL || outlen == 0) {
		return false;
	}
	size_t plen = strlen(JW_PAGE_SURFACE_PREFIX);
	if (strncmp(title, JW_PAGE_SURFACE_PREFIX, plen) != 0) {
		return false;
	}
	const char *id = title + plen;
	size_t n = 0;
	while (id[n] != '\0' && id[n] != ' ' && id[n] != '\t'
			&& id[n] != '\n' && id[n] != '\r') {
		n++;
	}
	if (n == 0) {
		return false;
	}
	if (n >= outlen) {
		n = outlen - 1;
	}
	memcpy(out, id, n);
	out[n] = '\0';
	return true;
}

void jw_wm_init(jw_wm *wm, int width, int height) {
	memset(wm, 0, sizeof(*wm));
	if (width < 1) {
		width = 1;
	}
	if (height < 1) {
		height = 1;
	}
	wm->output = (struct jw_rect){0, 0, width, height};
	wm->usable = wm->output;
	wm->active_desk = 1;
	wm->next_id = 1;
	wm->next_stack = 1;
}

static void clamp_floating_windows(jw_wm *wm) {
	struct jw_rect usable = wm->usable;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (jw_is_page_app(win->app_id) || !win->floating
				|| win->fullscreen) {
			continue;
		}
		if (win->geometry.width <= 0 || win->geometry.height <= 0) {
			continue;
		}
		int max_x = usable.x + usable.width - win->geometry.width;
		int max_y = usable.y + usable.height - win->geometry.height;
		if (max_x < usable.x) {
			max_x = usable.x;
		}
		if (max_y < usable.y) {
			max_y = usable.y;
		}
		if (win->geometry.x > max_x) {
			win->geometry.x = max_x;
		}
		if (win->geometry.x < usable.x) {
			win->geometry.x = usable.x;
		}
		if (win->geometry.y > max_y) {
			win->geometry.y = max_y;
		}
		if (win->geometry.y < usable.y) {
			win->geometry.y = usable.y;
		}
	}
}

void jw_wm_set_usable(jw_wm *wm, struct jw_rect usable) {
	if (usable.width < 1) {
		usable.width = 1;
	}
	if (usable.height < 1) {
		usable.height = 1;
	}
	wm->usable = usable;
	clamp_floating_windows(wm);
	jw_wm_layout(wm);
}

struct jw_rect jw_wm_usable_area(const jw_wm *wm) {
	return wm->usable;
}

jw_window *jw_wm_find(jw_wm *wm, uint32_t id) {
	for (size_t i = 0; i < wm->count; i++) {
		if (wm->windows[i].id == id) {
			return &wm->windows[i];
		}
	}
	return NULL;
}

jw_window *jw_wm_focused(const jw_wm *wm) {
	for (size_t i = 0; i < wm->count; i++) {
		if (wm->windows[i].focused) {
			return (jw_window *)&wm->windows[i];
		}
	}
	return NULL;
}

static void focus_window(jw_wm *wm, jw_window *win) {
	for (size_t i = 0; i < wm->count; i++) {
		wm->windows[i].focused = false;
	}
	for (size_t i = 0; i < wm->page_count; i++) {
		wm->page_windows[i].focused = false;
	}
	wm->focused_page_id[0] = '\0';
	win->focused = true;
	win->stack = wm->next_stack++;
}

static bool visible_on(const jw_window *win, uint32_t desk) {
	return win->mapped && !win->minimized && win->desk == desk;
}

static jw_window *top_visible(jw_wm *wm, uint32_t desk, uint32_t skip_id) {
	jw_window *best = NULL;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (skip_id != 0 && win->id == skip_id) {
			continue;
		}
		if (jw_is_coordinator_app(win->app_id)) {
			continue;
		}
		if (!visible_on(win, desk)) {
			continue;
		}
		if (best == NULL || win->stack > best->stack) {
			best = win;
		}
	}
	return best;
}

static void refocus(jw_wm *wm, uint32_t desk, uint32_t skip_id) {
	wm->focused_page_id[0] = '\0';
	jw_window *next = top_visible(wm, desk, skip_id);
	jw_page_window *page = NULL;
	for (size_t i = 0; i < wm->page_count; i++) {
		jw_page_window *row = &wm->page_windows[i];
		if (!row->surface || !row->visible || row->desk != desk) {
			continue;
		}
		if (page == NULL || row->stack > page->stack) {
			page = row;
		}
	}
	if (page != NULL && (next == NULL || page->stack > next->stack)) {
		for (size_t i = 0; i < wm->count; i++) {
			wm->windows[i].focused = false;
		}
		for (size_t i = 0; i < wm->page_count; i++) {
			wm->page_windows[i].focused = false;
		}
		page->focused = true;
		copy_string(wm->focused_page_id, sizeof(wm->focused_page_id),
			page->id);
		return;
	}
	if (next != NULL) {
		focus_window(wm, next);
	}
}

jw_window *jw_wm_add(jw_wm *wm, uint32_t id, const char *app_id,
		const char *title) {
	if (wm->count >= JW_MAX_WINDOWS) {
		return NULL;
	}
	if (id == 0) {
		id = wm->next_id;
	} else if (jw_wm_find(wm, id) != NULL) {
		return NULL;
	}
	if (id >= wm->next_id) {
		wm->next_id = id + 1;
	}
	jw_window *win = &wm->windows[wm->count++];
	memset(win, 0, sizeof(*win));
	win->id = id;
	copy_string(win->app_id, sizeof(win->app_id), app_id);
	copy_string(win->title, sizeof(win->title), title);
	win->desk = wm->active_desk;
	win->floating = !jw_is_page_app(win->app_id)
		&& !jw_is_coordinator_app(win->app_id);
	win->stack = wm->next_stack++;
	jw_wm_layout(wm);
	return win;
}

void jw_wm_update(jw_wm *wm, uint32_t id, const char *app_id,
		const char *title) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL) {
		return;
	}
	if (app_id != NULL) {
		copy_string(win->app_id, sizeof(win->app_id), app_id);
		if (jw_is_page_app(win->app_id)) {
			win->floating = false;
			win->fullscreen = false;
		}
		if (jw_is_coordinator_app(win->app_id)) {
			win->floating = false;
			win->fullscreen = false;
			win->minimized = false;
		}
	}
	if (title != NULL) {
		copy_string(win->title, sizeof(win->title), title);
	}
	jw_wm_layout(wm);
}

bool jw_wm_remove(jw_wm *wm, uint32_t id) {
	for (size_t i = 0; i < wm->count; i++) {
		if (wm->windows[i].id != id) {
			continue;
		}
		bool was_focused = wm->windows[i].focused;
		for (size_t j = i; j + 1 < wm->count; j++) {
			wm->windows[j] = wm->windows[j + 1];
		}
		wm->count--;
		if (was_focused) {
			refocus(wm, wm->active_desk, 0);
		}
		jw_wm_layout(wm);
		return true;
	}
	return false;
}

bool jw_wm_set_mapped(jw_wm *wm, uint32_t id, bool mapped) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL) {
		return false;
	}
	win->mapped = mapped;
	if (!mapped && win->focused) {
		win->focused = false;
		refocus(wm, wm->active_desk, id);
	}
	jw_wm_layout(wm);
	return true;
}

bool jw_wm_focus(jw_wm *wm, uint32_t id) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL) {
		return false;
	}
	win->minimized = false;
	wm->active_desk = win->desk;
	focus_window(wm, win);
	return true;
}

bool jw_wm_set_geometry(jw_wm *wm, uint32_t id, struct jw_rect rect) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)
			|| jw_is_coordinator_app(win->app_id)) {
		return false;
	}
	if (rect.width < 1) {
		rect.width = 1;
	}
	if (rect.height < 1) {
		rect.height = 1;
	}
	win->floating = true;
	win->fullscreen = false;
	win->geometry = rect;
	return true;
}

bool jw_wm_toggle_floating(jw_wm *wm, uint32_t id) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)
			|| jw_is_coordinator_app(win->app_id)) {
		return false;
	}
	if (win->floating) {
		win->restore_geometry = win->geometry;
		win->floating = false;
	} else {
		win->floating = true;
		if (win->restore_geometry.width > 0
				&& win->restore_geometry.height > 0) {
			win->geometry = win->restore_geometry;
		} else {
			win->geometry = (struct jw_rect){0, 0, 0, 0};
		}
	}
	jw_wm_layout(wm);
	return true;
}

bool jw_wm_toggle_fullscreen(jw_wm *wm, uint32_t id) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)
			|| jw_is_coordinator_app(win->app_id)) {
		return false;
	}
	if (win->fullscreen) {
		win->fullscreen = false;
		if (win->restore_geometry.width > 0
				&& win->restore_geometry.height > 0) {
			win->geometry = win->restore_geometry;
		}
	} else {
		win->restore_geometry = win->geometry;
		win->fullscreen = true;
	}
	jw_wm_layout(wm);
	return true;
}

bool jw_wm_set_minimized(jw_wm *wm, uint32_t id, bool minimized) {
	jw_window *win = jw_wm_find(wm, id);
	if (win == NULL || jw_is_coordinator_app(win->app_id)) {
		return false;
	}
	win->minimized = minimized;
	if (minimized && win->focused) {
		win->focused = false;
		refocus(wm, wm->active_desk, id);
	}
	jw_wm_layout(wm);
	return true;
}

size_t jw_wm_stack_order(const jw_wm *wm, jw_window **out, size_t max) {
	size_t count = 0;
	for (size_t i = 0; i < wm->count && count < max; i++) {
		jw_window *win = (jw_window *)&wm->windows[i];
		if (jw_is_coordinator_app(win->app_id)
				|| !visible_on(win, wm->active_desk)) {
			continue;
		}
		size_t pos = count;
		while (pos > 0 && out[pos - 1]->stack > win->stack) {
			out[pos] = out[pos - 1];
			pos--;
		}
		out[pos] = win;
		count++;
	}
	return count;
}

typedef struct jw_cycle_row {
	bool page;
	jw_window *window;
	jw_page_window *page_window;
	uint64_t stack;
} jw_cycle_row;

static void cycle_insert(jw_cycle_row *rows, size_t *count, size_t max,
		jw_cycle_row row) {
	if (*count >= max) {
		return;
	}
	size_t pos = *count;
	while (pos > 0 && rows[pos - 1].stack > row.stack) {
		rows[pos] = rows[pos - 1];
		pos--;
	}
	rows[pos] = row;
	(*count)++;
}

bool jw_wm_cycle(jw_wm *wm, int direction) {
	jw_cycle_row order[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t count = 0;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (jw_is_coordinator_app(win->app_id)
				|| !visible_on(win, wm->active_desk)) {
			continue;
		}
		cycle_insert(order, &count,
			sizeof(order) / sizeof(order[0]),
			(jw_cycle_row){false, win, NULL, win->stack});
	}
	/* A bound page content surface joins the cycle beside the native rows
	 * in the page's reported stack order. */
	for (size_t i = 0; i < wm->page_count; i++) {
		jw_page_window *row = &wm->page_windows[i];
		if (!row->surface || !jw_wm_page_is_visible(wm, row)) {
			continue;
		}
		cycle_insert(order, &count,
			sizeof(order) / sizeof(order[0]),
			(jw_cycle_row){true, NULL, row, row->stack});
	}
	if (count == 0) {
		return false;
	}
	size_t focused = count;
	for (size_t i = 0; i < count; i++) {
		if ((order[i].page && order[i].page_window->focused)
				|| (!order[i].page && order[i].window->focused)) {
			focused = i;
			break;
		}
	}
	size_t next;
	if (focused == count) {
		next = direction >= 0 ? count - 1 : 0;
	} else if (direction >= 0) {
		next = (focused + 1) % count;
	} else {
		next = (focused + count - 1) % count;
	}
	for (size_t i = 0; i < wm->count; i++) {
		wm->windows[i].focused = false;
	}
	for (size_t i = 0; i < wm->page_count; i++) {
		wm->page_windows[i].focused = false;
	}
	if (order[next].page) {
		order[next].page_window->focused = true;
		copy_string(wm->focused_page_id, sizeof(wm->focused_page_id),
			order[next].page_window->id);
	} else {
		/* Cycling walks the stack order without raising the choice, so the
		 * next cycle resumes from the same place. */
		order[next].window->focused = true;
		wm->focused_page_id[0] = '\0';
	}
	return true;
}

bool jw_wm_switch_desk(jw_wm *wm, uint32_t desk) {
	if (desk == 0) {
		return false;
	}
	if (desk == wm->active_desk) {
		return true;
	}
	wm->active_desk = desk;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		win->focused = false;
		if (jw_is_page_app(win->app_id)
				|| jw_is_coordinator_app(win->app_id)) {
			win->desk = desk;
		}
	}
	for (size_t i = 0; i < wm->page_count; i++) {
		wm->page_windows[i].focused = false;
	}
	jw_wm_layout(wm);
	refocus(wm, desk, 0);
	return true;
}

void jw_wm_layout(jw_wm *wm) {
	struct jw_rect usable = wm->usable;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (win->desk != wm->active_desk) {
			continue;
		}
		if (jw_is_page_app(win->app_id)) {
			win->floating = false;
		}
		if (jw_is_coordinator_app(win->app_id)) {
			win->floating = false;
			win->fullscreen = false;
			win->minimized = false;
			win->geometry = jw_wm_coordinator_bar_rect(usable);
			continue;
		}
		if (win->minimized) {
			continue;
		}
		if (!win->floating || win->fullscreen
				|| jw_is_page_app(win->app_id)) {
			win->geometry = usable;
			continue;
		}
		if (win->geometry.width <= 0 || win->geometry.height <= 0) {
			int width = usable.width * 7 / 10;
			int height = usable.height * 7 / 10;
			if (width < 1) {
				width = 1;
			}
			if (height < 1) {
				height = 1;
			}
			win->geometry = (struct jw_rect){
				usable.x + (usable.width - width) / 2,
				usable.y + (usable.height - height) / 2,
				width,
				height,
			};
		}
	}
}

jw_window *jw_wm_at(jw_wm *wm, int x, int y) {
	jw_window *best = NULL;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (!visible_on(win, wm->active_desk)) {
			continue;
		}
		if (x < win->geometry.x || y < win->geometry.y
				|| x >= win->geometry.x + win->geometry.width
				|| y >= win->geometry.y + win->geometry.height) {
			continue;
		}
		uint64_t stack = jw_is_coordinator_app(win->app_id)
			? UINT64_MAX : win->stack;
		if (best == NULL || stack > (jw_is_coordinator_app(best->app_id)
				? UINT64_MAX : best->stack)) {
			best = win;
		}
	}
	return best;
}

static bool resize_eligible(jw_window *win, uint32_t active_desk) {
	return visible_on(win, active_desk) && win->floating
		&& !win->fullscreen && !jw_is_page_app(win->app_id);
}

/* Resize edge flags for point (x,y) around r, with the nearest-edge tie-break
 * when a tiny window's opposite zones overlap. NONE in the interior or well
 * outside the border margin. */
static uint32_t resize_edges_at(const struct jw_rect *r, int x, int y,
		int border) {
	bool left = x >= r->x - border && x < r->x + border;
	bool right = x >= r->x + r->width - border
		&& x < r->x + r->width + border;
	if (left && right) {
		left = (x - r->x) <= ((r->x + r->width) - x);
		right = !left;
	}
	bool top = y >= r->y - border && y < r->y + border;
	bool bottom = y >= r->y + r->height - border
		&& y < r->y + r->height + border;
	if (top && bottom) {
		top = (y - r->y) <= ((r->y + r->height) - y);
		bottom = !top;
	}
	uint32_t e = JW_EDGE_NONE;
	if (left) {
		e |= JW_EDGE_LEFT;
	}
	if (right) {
		e |= JW_EDGE_RIGHT;
	}
	if (top) {
		e |= JW_EDGE_TOP;
	}
	if (bottom) {
		e |= JW_EDGE_BOTTOM;
	}
	return e;
}

jw_window *jw_wm_resize_at(jw_wm *wm, int x, int y, int border,
		uint32_t *edges) {
	if (edges != NULL) {
		*edges = JW_EDGE_NONE;
	}
	if (wm == NULL || border < 1) {
		return NULL;
	}
	/* The topmost eligible window whose content rect contains the point is
	 * the only window the pointer can reach there. Its interior occludes a
	 * lower window's edge underneath, so a hidden edge must not start a
	 * resize or raise that lower window over the one being interacted with. */
	jw_window *cover = NULL;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (!resize_eligible(win, wm->active_desk)) {
			continue;
		}
		struct jw_rect r = win->geometry;
		if (r.width <= 0 || r.height <= 0) {
			continue;
		}
		if (x >= r.x && y >= r.y && x < r.x + r.width
				&& y < r.y + r.height
				&& (cover == NULL || win->stack > cover->stack)) {
			cover = win;
		}
	}
	if (cover != NULL) {
		struct jw_rect cr = cover->geometry;
		uint32_t e = resize_edges_at(&cr, x, y, border);
		if (e != JW_EDGE_NONE) {
			if (edges != NULL) {
				*edges = e;
			}
			return cover;
		}
		return NULL;
	}
	/* Outside every window rect the expanded border margin can still grab
	 * the nearest visible edge (e.g. just beyond a window's right side). */
	jw_window *best = NULL;
	uint32_t best_edges = JW_EDGE_NONE;
	for (size_t i = 0; i < wm->count; i++) {
		jw_window *win = &wm->windows[i];
		if (!resize_eligible(win, wm->active_desk)) {
			continue;
		}
		struct jw_rect r = win->geometry;
		if (r.width <= 0 || r.height <= 0) {
			continue;
		}
		if (x < r.x - border || y < r.y - border
				|| x >= r.x + r.width + border
				|| y >= r.y + r.height + border) {
			continue;
		}
		uint32_t e = resize_edges_at(&r, x, y, border);
		if (e == JW_EDGE_NONE) {
			continue;
		}
		if (best == NULL || win->stack > best->stack) {
			best = win;
			best_edges = e;
		}
	}
	if (best != NULL && edges != NULL) {
		*edges = best_edges;
	}
	return best;
}

bool jw_wm_page_set(jw_wm *wm, const jw_page_window *row) {
	if (wm == NULL || row == NULL || row->id[0] == '\0') {
		return false;
	}
	bool was_focused = wm->focused_page_id[0] != '\0'
		&& strcmp(wm->focused_page_id, row->id) == 0;
	jw_page_window *slot = jw_wm_page_find(wm, row->id);
	if (slot == NULL) {
		if (wm->page_count >= JW_MAX_PAGE_WINDOWS) {
			return false;
		}
		slot = &wm->page_windows[wm->page_count++];
		memset(slot, 0, sizeof(*slot));
	}
	if (slot->focused) {
		was_focused = true;
	}
	copy_string(slot->id, sizeof(slot->id), row->id);
	copy_string(slot->app_id, sizeof(slot->app_id), row->app_id);
	copy_string(slot->title, sizeof(slot->title), row->title);
	slot->geometry = row->geometry;
	slot->desk = row->desk ? row->desk : wm->active_desk;
	slot->stack = row->stack;
	slot->visible = row->visible;
	if (was_focused) {
		if (jw_wm_page_is_visible(wm, slot)) {
			/* Keep focus on the row across a clear and re-report. */
			for (size_t i = 0; i < wm->page_count; i++) {
				wm->page_windows[i].focused = false;
			}
			slot->focused = true;
			copy_string(wm->focused_page_id,
				sizeof(wm->focused_page_id), slot->id);
		} else {
			/* A hidden focused row gives focus to the top visible row. */
			slot->focused = false;
			wm->focused_page_id[0] = '\0';
			refocus(wm, wm->active_desk, 0);
		}
	} else {
		slot->focused = false;
	}
	return true;
}

bool jw_wm_page_clear(jw_wm *wm) {
	if (wm == NULL) {
		return false;
	}
	wm->page_count = 0;
	return true;
}

jw_page_window *jw_wm_page_find(jw_wm *wm, const char *id) {
	if (wm == NULL || id == NULL || *id == '\0') {
		return NULL;
	}
	for (size_t i = 0; i < wm->page_count; i++) {
		if (strcmp(wm->page_windows[i].id, id) == 0) {
			return &wm->page_windows[i];
		}
	}
	return NULL;
}

size_t jw_wm_page_count(const jw_wm *wm) {
	return wm != NULL ? wm->page_count : 0;
}

const jw_page_window *jw_wm_page_at(const jw_wm *wm, size_t index) {
	if (wm == NULL || index >= wm->page_count) {
		return NULL;
	}
	return &wm->page_windows[index];
}

bool jw_wm_page_is_visible(const jw_wm *wm, const jw_page_window *row) {
	if (wm == NULL || row == NULL || !row->visible) {
		return false;
	}
	return row->desk == wm->active_desk;
}

bool jw_wm_page_set_surface(jw_wm *wm, const char *id, bool bound) {
	jw_page_window *row = jw_wm_page_find(wm, id);
	if (row == NULL) {
		return false;
	}
	row->surface = bound;
	return true;
}

bool jw_wm_page_focus(jw_wm *wm, const char *id) {
	if (wm == NULL) {
		return false;
	}
	if (id == NULL || *id == '\0') {
		for (size_t i = 0; i < wm->page_count; i++) {
			wm->page_windows[i].focused = false;
		}
		wm->focused_page_id[0] = '\0';
		return true;
	}
	jw_page_window *row = jw_wm_page_find(wm, id);
	if (row == NULL) {
		return false;
	}
	if (row->desk != 0 && row->desk != wm->active_desk) {
		/* Follow a page window to its desk, as focusing a native window
		 * does. */
		wm->active_desk = row->desk;
		for (size_t i = 0; i < wm->count; i++) {
			jw_window *win = &wm->windows[i];
			if (jw_is_page_app(win->app_id)
					|| jw_is_coordinator_app(win->app_id)) {
				win->desk = row->desk;
			}
		}
		jw_wm_layout(wm);
	}
	for (size_t i = 0; i < wm->count; i++) {
		wm->windows[i].focused = false;
	}
	for (size_t i = 0; i < wm->page_count; i++) {
		wm->page_windows[i].focused = false;
	}
	row->focused = true;
	copy_string(wm->focused_page_id, sizeof(wm->focused_page_id), row->id);
	return true;
}

void jw_wm_page_settle_focus(jw_wm *wm) {
	if (wm == NULL || wm->focused_page_id[0] == '\0') {
		return;
	}
	jw_page_window *row = jw_wm_page_find(wm, wm->focused_page_id);
	if (row != NULL && row->focused) {
		return;
	}
	if (row != NULL && jw_wm_page_is_visible(wm, row)) {
		for (size_t i = 0; i < wm->page_count; i++) {
			wm->page_windows[i].focused = false;
		}
		row->focused = true;
		return;
	}
	wm->focused_page_id[0] = '\0';
	bool held = jw_wm_focused(wm) != NULL;
	for (size_t i = 0; i < wm->page_count; i++) {
		if (wm->page_windows[i].focused) {
			held = true;
		}
	}
	if (!held) {
		refocus(wm, wm->active_desk, 0);
	}
}

static bool page_action_valid(const char *action) {
	return action != NULL
		&& (strcmp(action, "close") == 0
			|| strcmp(action, "minimize") == 0
			|| strcmp(action, "fullscreen") == 0);
}

bool jw_wm_page_action_add(jw_wm *wm, const char *id, const char *action) {
	if (wm == NULL || id == NULL || *id == '\0'
			|| !page_action_valid(action)) {
		return false;
	}
	if (wm->page_action_count >= JW_MAX_PAGE_ACTIONS) {
		return false;
	}
	jw_page_action *slot = &wm->page_actions[wm->page_action_count++];
	copy_string(slot->id, sizeof(slot->id), id);
	copy_string(slot->action, sizeof(slot->action), action);
	return true;
}

size_t jw_wm_page_action_take(jw_wm *wm, jw_page_action *out, size_t max) {
	if (wm == NULL || out == NULL || max == 0
			|| wm->page_action_count == 0) {
		return 0;
	}
	size_t count = wm->page_action_count < max
		? wm->page_action_count : max;
	for (size_t i = 0; i < count; i++) {
		out[i] = wm->page_actions[i];
	}
	size_t left = wm->page_action_count - count;
	if (left > 0) {
		memmove(wm->page_actions, wm->page_actions + count,
			left * sizeof(wm->page_actions[0]));
	}
	wm->page_action_count = left;
	return count;
}

/* Take only the queued actions for one page id, leaving the others queued. */
size_t jw_wm_page_action_take_for(jw_wm *wm, const char *id,
		jw_page_action *out, size_t max) {
	if (wm == NULL || id == NULL || out == NULL || max == 0
			|| wm->page_action_count == 0) {
		return 0;
	}
	size_t count = 0;
	size_t keep = 0;
	for (size_t i = 0; i < wm->page_action_count; i++) {
		if (strcmp(wm->page_actions[i].id, id) == 0) {
			if (count < max) {
				out[count++] = wm->page_actions[i];
			}
			continue;
		}
		if (keep != i) {
			wm->page_actions[keep] = wm->page_actions[i];
		}
		keep++;
	}
	wm->page_action_count = keep;
	return count;
}

size_t jw_wm_stack_rows(const jw_wm *wm, jw_stack_row *out, size_t max) {
	if (wm == NULL || out == NULL || max == 0) {
		return 0;
	}
	size_t count = 0;
	for (size_t i = 0; i < wm->count && count < max; i++) {
		jw_stack_row row = {
			.page = false,
			.window = &wm->windows[i],
			.page_window = NULL,
			.stack = jw_is_coordinator_app(wm->windows[i].app_id)
				? UINT64_MAX : wm->windows[i].stack,
			.occluded = false,
		};
		size_t pos = count;
		while (pos > 0 && out[pos - 1].stack > row.stack) {
			out[pos] = out[pos - 1];
			pos--;
		}
		out[pos] = row;
		count++;
	}
	for (size_t i = 0; i < wm->page_count && count < max; i++) {
		jw_stack_row row = {
			.page = true,
			.window = NULL,
			.page_window = &wm->page_windows[i],
			.stack = wm->page_windows[i].stack,
			.occluded = false,
		};
		size_t pos = count;
		while (pos > 0 && out[pos - 1].stack > row.stack) {
			out[pos] = out[pos - 1];
			pos--;
		}
		out[pos] = row;
		count++;
	}
	/* Mark a row occluded when one higher visible row covers it whole. */
	for (size_t i = 0; i < count; i++) {
		out[i].occluded = false;
		const jw_stack_row *lower = &out[i];
		bool lower_visible = lower->page
			? jw_wm_page_is_visible(wm, lower->page_window)
			: visible_on(lower->window, wm->active_desk);
		if (!lower_visible) {
			continue;
		}
		struct jw_rect lr = lower->page
			? lower->page_window->geometry : lower->window->geometry;
		if (lr.width <= 0 || lr.height <= 0) {
			continue;
		}
		for (size_t j = i + 1; j < count; j++) {
			const jw_stack_row *higher = &out[j];
			bool higher_visible = higher->page
				? jw_wm_page_is_visible(wm, higher->page_window)
				: visible_on(higher->window, wm->active_desk);
			if (!higher_visible) {
				continue;
			}
			struct jw_rect hr = higher->page
				? higher->page_window->geometry : higher->window->geometry;
			if (hr.width <= 0 || hr.height <= 0) {
				continue;
			}
			if (hr.x <= lr.x && hr.y <= lr.y
					&& hr.x + hr.width >= lr.x + lr.width
					&& hr.y + hr.height >= lr.y + lr.height) {
				out[i].occluded = true;
				break;
			}
		}
	}
	return count;
}
