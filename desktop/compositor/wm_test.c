#define _POSIX_C_SOURCE 200809L

#include "wm.h"
#include "config.h"
#include "background.h"
#include "titlebar.h"
#include "input_config.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures = 0;

#define CHECK(expr) do { \
	if (!(expr)) { \
		fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #expr); \
		failures++; \
	} \
} while (0)

static bool rect_eq(struct jw_rect a, struct jw_rect b) {
	return a.x == b.x && a.y == b.y
		&& a.width == b.width && a.height == b.height;
}

static void test_page_fills_usable_and_native_floats(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});

	jw_window *page = jw_wm_add(&wm, 0, "jawnos", "JawnOS");
	CHECK(page != NULL);
	CHECK(!page->floating);
	CHECK(rect_eq(page->geometry, (struct jw_rect){0, 30, 1000, 670}));

	jw_window *term = jw_wm_add(&wm, 0, "foot", "Terminal");
	CHECK(term != NULL);
	CHECK(term->floating);
	CHECK(term->geometry.width == 700);
	CHECK(term->geometry.height == 469);
	CHECK(term->geometry.x == 150);
	CHECK(term->geometry.y == 130);

	jw_window *page2 = jw_wm_add(&wm, 0, "jawnos-desktop", "JawnOS");
	CHECK(page2 != NULL);
	CHECK(!page2->floating);
	CHECK(rect_eq(page2->geometry, wm.usable));
}

static void test_app_id_update_makes_page(void) {
	jw_wm wm;
	jw_wm_init(&wm, 800, 600);
	jw_window *win = jw_wm_add(&wm, 42, "", "");
	CHECK(win != NULL);
	CHECK(win->floating);
	jw_wm_update(&wm, 42, "jawnos", "JawnOS");
	win = jw_wm_find(&wm, 42);
	CHECK(win != NULL);
	CHECK(!win->floating);
	CHECK(rect_eq(win->geometry, wm.usable));
	CHECK(jw_wm_add(&wm, 42, "foot", "duplicate") == NULL);
}

static void test_stack_focus_and_hit_test(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *one = jw_wm_add(&wm, 2, "foot", "One");
	jw_window *two = jw_wm_add(&wm, 3, "foot", "Two");
	(void)page;
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	CHECK(jw_wm_set_mapped(&wm, 3, true));

	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_focused(&wm) == jw_wm_find(&wm, 2));
	CHECK(jw_wm_at(&wm, 500, 300) == one);
	CHECK(jw_wm_focus(&wm, 3));
	CHECK(jw_wm_at(&wm, 500, 300) == two);

	jw_window *order[JW_MAX_WINDOWS];
	size_t count = jw_wm_stack_order(&wm, order, JW_MAX_WINDOWS);
	CHECK(count == 3);
	CHECK(order[0] == page);
	CHECK(order[1] == one);
	CHECK(order[2] == two);

	/* cycle wraps through the visible stack */
	CHECK(jw_wm_cycle(&wm, -1));
	CHECK(jw_wm_focused(&wm) == one);
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == two);
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == page);
}

static void test_close_refocuses_top(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_remove(&wm, 2));
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(jw_wm_find(&wm, 2) == NULL);
	CHECK(jw_wm_remove(&wm, 1));
	CHECK(jw_wm_focused(&wm) == NULL);
	CHECK(!jw_wm_remove(&wm, 999));
	(void)term;
}

static void test_floating_and_fullscreen_restore(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	struct jw_rect floating = term->geometry;
	CHECK(!jw_wm_toggle_floating(&wm, 1));
	CHECK(jw_wm_toggle_floating(&wm, 2));
	CHECK(!term->floating);
	CHECK(rect_eq(term->geometry, wm.usable));
	CHECK(jw_wm_toggle_floating(&wm, 2));
	CHECK(term->floating);
	CHECK(rect_eq(term->geometry, floating));

	CHECK(jw_wm_toggle_fullscreen(&wm, 2));
	CHECK(term->fullscreen);
	CHECK(rect_eq(term->geometry, wm.usable));
	CHECK(jw_wm_toggle_fullscreen(&wm, 2));
	CHECK(!term->fullscreen);
	CHECK(rect_eq(term->geometry, floating));
	CHECK(!jw_wm_toggle_fullscreen(&wm, 1));
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){10, 40, 300, 200}));
	CHECK(rect_eq(term->geometry, (struct jw_rect){10, 40, 300, 200}));
	CHECK(!jw_wm_set_geometry(&wm, 1, (struct jw_rect){0, 0, 10, 10}));
	(void)page;
}

static void test_minimized_hides_and_restores_focus(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_set_minimized(&wm, 2, true));
	CHECK(term->minimized);
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(jw_wm_at(&wm, 500, 300) == page);
	CHECK(jw_wm_set_minimized(&wm, 2, false));
	CHECK(!term->minimized);
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_focused(&wm) == term);
}

static void test_desks_move_page_and_keep_native(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	CHECK(jw_wm_switch_desk(&wm, 2));
	CHECK(wm.active_desk == 2);
	CHECK(page->desk == 2);
	CHECK(term->desk == 1);
	jw_window *order[JW_MAX_WINDOWS];
	CHECK(jw_wm_stack_order(&wm, order, JW_MAX_WINDOWS) == 1);
	CHECK(order[0] == page);
	CHECK(jw_wm_at(&wm, 500, 300) == page);
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(!jw_wm_switch_desk(&wm, 0));
	CHECK(jw_wm_switch_desk(&wm, 1));
	CHECK(page->desk == 1);
	CHECK(jw_wm_find(&wm, 2) == term);
	CHECK(jw_wm_stack_order(&wm, order, JW_MAX_WINDOWS) == 2);
}

static void test_output_mode_config(void) {
	char name[64];
	int w = 0, h = 0;
	CHECK(jw_parse_output_mode_line("output DP-3 mode 1366x768\n",
		name, sizeof(name), &w, &h));
	CHECK(strcmp(name, "DP-3") == 0 && w == 1366 && h == 768);
	CHECK(!jw_parse_output_mode_line("# output DP-3 mode 1366x768",
		name, sizeof(name), &w, &h));
	CHECK(!jw_parse_output_mode_line("output DP-3 mode bad",
		name, sizeof(name), &w, &h));

	char dir[] = "/tmp/jw-config-test-XXXXXX";
	CHECK(mkdtemp(dir) != NULL);
	char sub[300];
	snprintf(sub, sizeof(sub), "%s/config.d", dir);
	CHECK(mkdir(sub, 0700) == 0);
	char path[400];
	snprintf(path, sizeof(path), "%s/10-output.conf", sub);
	FILE *fh = fopen(path, "w");
	CHECK(fh != NULL);
	if (fh != NULL) {
		fputs("output DP-3 mode 1366x768\n", fh);
		fclose(fh);
	}
	setenv("JAWNOS_COMPOSITOR_CONFIG_DIR", dir, 1);
	CHECK(jw_config_mode_for_output("DP-3", &w, &h));
	CHECK(w == 1366 && h == 768);
	CHECK(!jw_config_mode_for_output("HDMI-1", &w, &h));
	unlink(path);
	rmdir(sub);
	rmdir(dir);
}

static void test_output_layout_config(void) {
	char name[64];
	struct jw_output_config cfg;
	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output DP-3 mode 1366x768\n", name,
		sizeof(name), &cfg));
	CHECK(strcmp(name, "DP-3") == 0);
	CHECK(cfg.has_mode && cfg.width == 1366 && cfg.height == 768);
	CHECK(!cfg.has_position && !cfg.has_scale);

	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output HDMI-1 position 1366 0\n", name,
		sizeof(name), &cfg));
	CHECK(strcmp(name, "HDMI-1") == 0);
	CHECK(cfg.has_position && cfg.x == 1366 && cfg.y == 0);
	CHECK(!cfg.has_mode && !cfg.has_scale);

	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output HDMI-1 scale 1.5\n", name,
		sizeof(name), &cfg));
	CHECK(cfg.has_scale && cfg.scale > 1.49 && cfg.scale < 1.51);
	CHECK(!jw_parse_output_line("output HDMI-1 scale 9", name,
		sizeof(name), &cfg));
	CHECK(!jw_parse_output_line("output HDMI-1 position 5", name,
		sizeof(name), &cfg));
	CHECK(!jw_parse_output_line("# output HDMI-1 scale 2", name,
		sizeof(name), &cfg));
	CHECK(!jw_parse_output_line("output HDMI-1 mode 1366x768 junk", name,
		sizeof(name), &cfg));
	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output HDMI-1 enable\n", name,
		sizeof(name), &cfg));
	CHECK(cfg.has_enabled && cfg.enabled);
	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output HDMI-1 disable\n", name,
		sizeof(name), &cfg));
	CHECK(cfg.has_enabled && !cfg.enabled);
	CHECK(!jw_parse_output_line("output HDMI-1 enable junk", name,
		sizeof(name), &cfg));
	memset(&cfg, 0, sizeof(cfg));
	CHECK(jw_parse_output_line("output DP-1 transform 90\n", name,
		sizeof(name), &cfg));
	CHECK(cfg.has_transform && cfg.transform == JW_TRANSFORM_90);
	CHECK(strcmp(jw_output_transform_name(cfg.transform), "90") == 0);
	CHECK(!jw_parse_output_line("output DP-1 transform spin", name,
		sizeof(name), &cfg));
	CHECK(!jw_parse_output_line("output DP-1 transform 90 junk", name,
		sizeof(name), &cfg));
	jw_output_transform transform = JW_TRANSFORM_UNSET;
	CHECK(jw_output_transform_from_string("flipped-270", &transform));
	CHECK(transform == JW_TRANSFORM_FLIPPED_270);
	CHECK(strcmp(jw_output_transform_name(transform), "flipped-270") == 0);
	CHECK(!jw_output_transform_from_string("spin", &transform));
	CHECK(jw_output_transform_from_string("normal", &transform));
	CHECK(transform == JW_TRANSFORM_NORMAL);
	CHECK(strcmp(jw_output_transform_name(JW_TRANSFORM_UNSET), "normal")
		== 0);

	char dir[] = "/tmp/jw-output-cfg-XXXXXX";
	CHECK(mkdtemp(dir) != NULL);
	char sub[300];
	snprintf(sub, sizeof(sub), "%s/config.d", dir);
	CHECK(mkdir(sub, 0700) == 0);
	char first[400], second[400];
	snprintf(first, sizeof(first), "%s/10-left.conf", sub);
	snprintf(second, sizeof(second), "%s/20-right.conf", sub);
	FILE *fh = fopen(first, "w");
	CHECK(fh != NULL);
	if (fh != NULL) {
		fputs("output HDMI-1 position 1366 0\n"
			"output HDMI-1 mode 1920x1080\n"
			"output HDMI-1 scale 1.5\n"
			"output HDMI-1 transform flipped-90\n", fh);
		fclose(fh);
	}
	fh = fopen(second, "w");
	CHECK(fh != NULL);
	if (fh != NULL) {
		fputs("output HDMI-1 mode 1280x720\n", fh);
		fclose(fh);
	}
	setenv("JAWNOS_COMPOSITOR_CONFIG_DIR", dir, 1);
	CHECK(jw_config_for_output("HDMI-1", &cfg));
	CHECK(cfg.has_mode && cfg.width == 1280 && cfg.height == 720);
	CHECK(cfg.has_position && cfg.x == 1366 && cfg.y == 0);
	CHECK(cfg.has_scale && cfg.scale > 1.49 && cfg.scale < 1.51);
	CHECK(cfg.has_transform && cfg.transform == JW_TRANSFORM_FLIPPED_90);
	CHECK(!jw_config_for_output("DP-3", &cfg));
	CHECK(cfg.has_mode == false);
	CHECK(!jw_config_mode_for_output("DP-3", &cfg.width, &cfg.height));
	unlink(first);
	unlink(second);
	rmdir(sub);
	rmdir(dir);

	char wdir[] = "/tmp/jw-output-wild-XXXXXX";
	CHECK(mkdtemp(wdir) != NULL);
	char wpath[400];
	snprintf(wpath, sizeof(wpath), "%s/config", wdir);
	fh = fopen(wpath, "w");
	CHECK(fh != NULL);
	if (fh != NULL) {
		fputs("output * enable\noutput HDMI-1 disable\n", fh);
		fclose(fh);
	}
	setenv("JAWNOS_COMPOSITOR_CONFIG_DIR", wdir, 1);
	CHECK(jw_config_for_output("DP-3", &cfg));
	CHECK(cfg.has_enabled && cfg.enabled);
	CHECK(jw_config_for_output("HDMI-1", &cfg));
	CHECK(cfg.has_enabled && !cfg.enabled);
	unlink(wpath);
	rmdir(wdir);
}

static void test_usable_area_change_relayouts(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1366, 768);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	CHECK(rect_eq(page->geometry, (struct jw_rect){0, 0, 1366, 768}));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1366, 738});
	CHECK(rect_eq(page->geometry, (struct jw_rect){0, 30, 1366, 738}));
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(term->geometry.width == 956);
	CHECK(term->geometry.height == 516);
	CHECK(term->geometry.x == 205);
	CHECK(term->geometry.y == 141);
}

static void test_floating_clamps_to_usable(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){950, 690, 300, 200}));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	CHECK(term->geometry.x == 700 && term->geometry.y == 500);
	/* Negative positions clamp to the usable origin. */
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){-50, -10, 300, 200}));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	CHECK(term->geometry.x == 0 && term->geometry.y == 30);
	/* A window larger than the usable area keeps its size at the origin. */
	CHECK(jw_wm_set_geometry(&wm, 2,
		(struct jw_rect){200, 100, 1200, 800}));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	CHECK(term->geometry.x == 0 && term->geometry.y == 30);
	CHECK(term->geometry.width == 1200 && term->geometry.height == 800);
	/* A shrinking usable area brings the window back inside. */
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){600, 350, 200, 150}));
	jw_wm_set_usable(&wm, (struct jw_rect){10, 40, 700, 400});
	CHECK(term->geometry.x == 510 && term->geometry.y == 290);
	/* A fullscreen window is not moved by the clamp. */
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){400, 300, 200, 150}));
	CHECK(jw_wm_toggle_fullscreen(&wm, 2));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	CHECK(rect_eq(term->geometry, (struct jw_rect){0, 30, 1000, 670}));
}

static void test_floating_resize_edges(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){100, 100, 300, 200}));
	uint32_t edges = 0;
	CHECK(jw_wm_resize_at(&wm, 500, 200, 6, &edges) == NULL);
	CHECK(edges == JW_EDGE_NONE);
	CHECK(jw_wm_resize_at(&wm, 102, 200, 6, &edges) == term);
	CHECK(edges == JW_EDGE_LEFT);
	CHECK(jw_wm_resize_at(&wm, 399, 200, 6, &edges) == term);
	CHECK(edges == JW_EDGE_RIGHT);
	CHECK(jw_wm_resize_at(&wm, 200, 101, 6, &edges) == term);
	CHECK(edges == JW_EDGE_TOP);
	CHECK(jw_wm_resize_at(&wm, 200, 299, 6, &edges) == term);
	CHECK(edges == JW_EDGE_BOTTOM);
	CHECK(jw_wm_resize_at(&wm, 101, 101, 6, &edges) == term);
	CHECK(edges == (JW_EDGE_LEFT | JW_EDGE_TOP));
	CHECK(jw_wm_resize_at(&wm, 399, 299, 6, &edges) == term);
	CHECK(edges == (JW_EDGE_RIGHT | JW_EDGE_BOTTOM));
	/* Just outside the edge still starts a resize. */
	CHECK(jw_wm_resize_at(&wm, 98, 200, 6, &edges) == term);
	CHECK(edges == JW_EDGE_LEFT);
	/* A tiny window picks the nearer edge when the zones overlap. */
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){100, 100, 8, 200}));
	CHECK(jw_wm_resize_at(&wm, 101, 200, 6, &edges) == term);
	CHECK(edges == JW_EDGE_LEFT);
	CHECK(jw_wm_resize_at(&wm, 107, 200, 6, &edges) == term);
	CHECK(edges == JW_EDGE_RIGHT);
	/* The non-floating page app and fullscreen windows are skipped. */
	CHECK(jw_wm_resize_at(&wm, 2, 40, 12, &edges) == NULL);
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){100, 100, 300, 200}));
	CHECK(jw_wm_toggle_fullscreen(&wm, 2));
	CHECK(jw_wm_resize_at(&wm, 102, 200, 6, &edges) == NULL);
	CHECK(!jw_wm_resize_at(NULL, 102, 200, 6, &edges));
	CHECK(jw_wm_set_geometry(&wm, 2, (struct jw_rect){100, 100, 300, 200}));
	CHECK(jw_wm_resize_at(&wm, 102, 200, 6, NULL) == term);
	(void)page;
}

static void test_floating_resize_occlusion(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	jw_window *low = jw_wm_add(&wm, 2, "foot", "Terminal");
	jw_window *high = jw_wm_add(&wm, 3, "kitty", "Kitty");
	jw_wm_set_mapped(&wm, 2, true);
	jw_wm_set_mapped(&wm, 3, true);
	jw_wm_set_geometry(&wm, 2, (struct jw_rect){100, 100, 300, 200});
	jw_wm_set_geometry(&wm, 3, (struct jw_rect){300, 150, 400, 300});
	/* The higher window is topmost over the covered point. */
	CHECK(jw_wm_at(&wm, 397, 250) == high);
	/* L's right edge (x ~400) is hidden under high's interior: the click
	 * belongs to high, so no lower-window resize may start there. */
	uint32_t edges = JW_EDGE_NONE;
	CHECK(jw_wm_resize_at(&wm, 397, 250, 6, &edges) == NULL);
	CHECK(edges == JW_EDGE_NONE);
	/* Where L's edge is not covered, it still grabs. */
	CHECK(jw_wm_resize_at(&wm, 397, 120, 6, &edges) == low);
	CHECK(edges == JW_EDGE_RIGHT);
	/* The just-outside margin grab works when no window covers it. */
	CHECK(jw_wm_resize_at(&wm, 403, 120, 6, &edges) == low);
	CHECK(edges == JW_EDGE_RIGHT);
	/* The top window's own visible edge grabs the top window. */
	CHECK(jw_wm_resize_at(&wm, 697, 250, 6, &edges) == high);
	CHECK(edges == JW_EDGE_RIGHT);
}

static void test_background_helpers(void) {
	uint8_t rgb[3];
	CHECK(jw_parse_colour("#2e3440", rgb));
	CHECK(rgb[0] == 0x2e && rgb[1] == 0x34 && rgb[2] == 0x40);
	CHECK(jw_parse_colour("ff0000", rgb));
	CHECK(rgb[0] == 255 && rgb[1] == 0 && rgb[2] == 0);
	CHECK(!jw_parse_colour("#12", rgb));
	CHECK(!jw_parse_colour("#gggggg", rgb));

	char path[] = "/tmp/jw-bg-test-XXXXXX";
	int fd = mkstemp(path);
	CHECK(fd >= 0);
	FILE *fh = fdopen(fd, "wb");
	CHECK(fh != NULL);
	if (fh != NULL) {
		const char *header = "P6\n# note\n2 2\n255\n";
		fwrite(header, 1, strlen(header), fh);
		fputc(255, fh); fputc(0, fh); fputc(0, fh);
		fputc(0, fh); fputc(255, fh); fputc(0, fh);
		fputc(0, fh); fputc(0, fh); fputc(255, fh);
		fputc(255, fh); fputc(255, fh); fputc(255, fh);
		fclose(fh);
	}
	int w = 0, h = 0;
	unsigned char *pixels = NULL;
	char err[128] = {0};
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 2 && pixels != NULL);
	if (pixels != NULL) {
		CHECK(pixels[0] == 0 && pixels[1] == 0 && pixels[2] == 255 && pixels[3] == 255);
		CHECK(pixels[4] == 0 && pixels[5] == 255 && pixels[6] == 0 && pixels[7] == 255);
		free(pixels);
	}
	unlink(path);
	w = 0; h = 0; pixels = NULL;
	CHECK(!jw_load_ppm("/tmp/jw-bg-missing.ppm", &w, &h, &pixels, err, sizeof(err)));
	CHECK(pixels == NULL);
}

static void test_page_window_registry_and_stack_rows(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 0, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 0, "foot", "Terminal");
	CHECK(page != NULL && term != NULL);

	jw_page_window row = {0};
	snprintf(row.id, sizeof(row.id), "window_a");
	snprintf(row.app_id, sizeof(row.app_id), "mail");
	snprintf(row.title, sizeof(row.title), "Inbox");
	row.geometry = (struct jw_rect){10, 40, 320, 240};
	row.stack = 0;
	row.visible = true;
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(jw_wm_page_count(&wm) == 1);
	jw_page_window *found = jw_wm_page_find(&wm, "window_a");
	CHECK(found != NULL);
	CHECK(found != NULL && strcmp(found->title, "Inbox") == 0);
	CHECK(found != NULL && found->desk == wm.active_desk);
	CHECK(rect_eq(found->geometry, row.geometry));

	/* replacing the same id updates the row in place */
	row.stack = 3;
	row.geometry = (struct jw_rect){20, 50, 400, 300};
	snprintf(row.title, sizeof(row.title), "Updated");
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(jw_wm_page_count(&wm) == 1);
	found = jw_wm_page_find(&wm, "window_a");
	CHECK(found != NULL && strcmp(found->title, "Updated") == 0);
	CHECK(rect_eq(found->geometry, row.geometry));

	jw_page_window second = {0};
	snprintf(second.id, sizeof(second.id), "window_b");
	snprintf(second.app_id, sizeof(second.app_id), "notes");
	snprintf(second.title, sizeof(second.title), "Notes");
	second.geometry = (struct jw_rect){30, 60, 200, 150};
	second.stack = 10;
	second.desk = 1;
	second.visible = true;
	CHECK(jw_wm_page_set(&wm, &second));
	CHECK(jw_wm_page_count(&wm) == 2);

	jw_stack_row rows[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t nrows = jw_wm_stack_rows(&wm, rows,
		sizeof(rows) / sizeof(rows[0]));
	CHECK(nrows == 4);
	CHECK(!rows[0].page && rows[0].window == page);
	CHECK(!rows[1].page && rows[1].window == term);
	CHECK(rows[2].page
		&& strcmp(rows[2].page_window->id, "window_a") == 0);
	CHECK(rows[3].page
		&& strcmp(rows[3].page_window->id, "window_b") == 0);
	CHECK(jw_wm_stack_rows(&wm, rows, 2) == 2);
	CHECK(jw_wm_stack_rows(NULL, rows, 4) == 0);
	CHECK(jw_wm_stack_rows(&wm, NULL, 4) == 0);

	jw_page_window bad = {0};
	CHECK(!jw_wm_page_set(&wm, &bad));
	CHECK(!jw_wm_page_set(&wm, NULL));
	CHECK(jw_wm_page_find(&wm, "missing") == NULL);
	CHECK(jw_wm_page_at(&wm, 1) != NULL);
	CHECK(jw_wm_page_at(&wm, 9) == NULL);

	CHECK(jw_wm_page_clear(&wm));
	CHECK(jw_wm_page_count(&wm) == 0);
	CHECK(jw_wm_stack_rows(&wm, rows,
		sizeof(rows) / sizeof(rows[0])) == 2);
}

static void test_page_surface_app_id(void) {
	char id[JW_PAGE_ID_MAX];
	CHECK(jw_page_surface_id("jawnos-window:window_10", id, sizeof(id)));
	CHECK(strcmp(id, "window_10") == 0);
	CHECK(!jw_page_surface_id("foot", id, sizeof(id)));
	CHECK(!jw_page_surface_id("jawnos-window:", id, sizeof(id)));
	CHECK(!jw_page_surface_id(NULL, id, sizeof(id)));
	CHECK(!jw_page_surface_id("jawnos-window:x", NULL, 8));
	memset(id, 'z', sizeof(id));
	CHECK(jw_page_surface_id("jawnos-window:abcd", id, 3));
	CHECK(strcmp(id, "ab") == 0);
}

static void test_page_surface_binding_and_focus(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	jw_page_window row = {0};
	snprintf(row.id, sizeof(row.id), "window_a");
	snprintf(row.app_id, sizeof(row.app_id), "mail");
	row.geometry = (struct jw_rect){10, 40, 320, 240};
	row.desk = 1;
	row.visible = true;
	row.stack = 4;
	CHECK(jw_wm_page_set(&wm, &row));
	jw_page_window *found = jw_wm_page_find(&wm, "window_a");
	CHECK(found != NULL && !found->surface && !found->focused);
	CHECK(jw_wm_page_is_visible(&wm, found));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", true));
	CHECK(found != NULL && found->surface);
	CHECK(!jw_wm_page_set_surface(&wm, "missing", true));
	/* Re-setting the row keeps the surface and focus flags. */
	row.stack = 6;
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(found != NULL && found->surface);
	/* Focusing a page window clears native focus, and vice versa. */
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_focused(&wm) == term);
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_focused(&wm) == NULL);
	CHECK(!jw_wm_page_focus(&wm, "missing"));
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(found != NULL && !found->focused);
	CHECK(jw_wm_page_focus(&wm, NULL));
	/* A desk change makes the row invisible and clears page focus. */
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	CHECK(jw_wm_switch_desk(&wm, 2));
	CHECK(!jw_wm_page_is_visible(&wm, found));
	CHECK(found != NULL && !found->focused);
	CHECK(jw_wm_switch_desk(&wm, 1));
	row.visible = false;
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(!jw_wm_page_is_visible(&wm, found));
	CHECK(!jw_wm_page_is_visible(&wm, NULL));
	CHECK(!jw_wm_page_focus(NULL, "window_a"));
	(void)page;
}

static void test_refocus_includes_bound_page_surfaces(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	jw_page_window row = {0};
	snprintf(row.id, sizeof(row.id), "window_a");
	snprintf(row.app_id, sizeof(row.app_id), "mail");
	row.geometry = (struct jw_rect){10, 40, 320, 240};
	row.desk = 1;
	row.visible = true;
	row.stack = 9;
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", true));
	jw_page_window *found = jw_wm_page_find(&wm, "window_a");

	/* Minimizing the focused native window hands focus to the higher bound
	 * page surface rather than the underlying native page window. */
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_set_minimized(&wm, 2, true));
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_focused(&wm) == NULL);
	CHECK(jw_wm_set_minimized(&wm, 2, false));
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(found != NULL && !found->focused);

	/* Closing the focused native window does the same. */
	CHECK(jw_wm_remove(&wm, 2));
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_focused(&wm) == NULL);

	/* A desk switch focuses the new desk's top bound page surface. */
	jw_page_window other = row;
	snprintf(other.id, sizeof(other.id), "window_b");
	other.desk = 2;
	other.stack = 12;
	CHECK(jw_wm_page_set(&wm, &other));
	CHECK(jw_wm_page_set_surface(&wm, "window_b", true));
	CHECK(jw_wm_switch_desk(&wm, 2));
	CHECK(jw_wm_page_find(&wm, "window_b")->focused);
	CHECK(found != NULL && !found->focused);

	/* An unbound page row never takes focus. */
	CHECK(jw_wm_page_set_surface(&wm, "window_b", false));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", false));
	CHECK(jw_wm_switch_desk(&wm, 1));
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(found != NULL && !found->focused);
	(void)term;
}

static void test_page_surface_focus_cycle(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));

	jw_page_window a = {0};
	snprintf(a.id, sizeof(a.id), "window_a");
	snprintf(a.app_id, sizeof(a.app_id), "mail");
	a.desk = 1;
	a.visible = true;
	a.stack = 5;
	CHECK(jw_wm_page_set(&wm, &a));
	jw_page_window b = a;
	snprintf(b.id, sizeof(b.id), "window_b");
	snprintf(b.app_id, sizeof(b.app_id), "notes");
	b.stack = 6;
	CHECK(jw_wm_page_set(&wm, &b));
	jw_page_window unbound = a;
	snprintf(unbound.id, sizeof(unbound.id), "window_unbound");
	unbound.stack = 7;
	CHECK(jw_wm_page_set(&wm, &unbound));
	jw_page_window hidden = a;
	snprintf(hidden.id, sizeof(hidden.id), "window_hidden");
	hidden.stack = 8;
	hidden.visible = false;
	CHECK(jw_wm_page_set(&wm, &hidden));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", true));
	CHECK(jw_wm_page_set_surface(&wm, "window_b", true));
	CHECK(jw_wm_page_set_surface(&wm, "window_hidden", true));

	/* The first cycle reaches the highest bound, visible page surface. */
	CHECK(jw_wm_cycle(&wm, 1));
	jw_page_window *found = jw_wm_page_find(&wm, "window_b");
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_focused(&wm) == NULL);

	/* Cycling wraps through native windows and page surfaces by stack. */
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(found != NULL && !found->focused);
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == term);
	CHECK(jw_wm_cycle(&wm, 1));
	jw_page_window *row_a = jw_wm_page_find(&wm, "window_a");
	CHECK(row_a != NULL && row_a->focused);
	CHECK(jw_wm_cycle(&wm, -1));
	CHECK(jw_wm_focused(&wm) == term);
	CHECK(row_a != NULL && !row_a->focused);

	/* An unbound or hidden page row is never a cycle target. */
	CHECK(jw_wm_page_focus(&wm, "window_b"));
	CHECK(jw_wm_cycle(&wm, 1));
	CHECK(jw_wm_focused(&wm) == page);
	CHECK(jw_wm_page_find(&wm, "window_unbound") != NULL
		&& !jw_wm_page_find(&wm, "window_unbound")->focused);
	CHECK(jw_wm_page_find(&wm, "window_hidden") != NULL
		&& !jw_wm_page_find(&wm, "window_hidden")->focused);
}

static size_t find_page_row(const jw_stack_row *rows, size_t count,
		const char *id) {
	for (size_t i = 0; i < count; i++) {
		if (rows[i].page && strcmp(rows[i].page_window->id, id) == 0) {
			return i;
		}
	}
	return count;
}

static void test_page_surface_title_and_occlusion(void) {
	char id[JW_PAGE_ID_MAX];
	CHECK(jw_page_surface_title_id("jawnos-window:window_10 Inbox",
		id, sizeof(id)));
	CHECK(strcmp(id, "window_10") == 0);
	CHECK(jw_page_surface_title_id("jawnos-window:window_10",
		id, sizeof(id)));
	CHECK(strcmp(id, "window_10") == 0);
	CHECK(!jw_page_surface_title_id("foot - jawnos", id, sizeof(id)));
	CHECK(!jw_page_surface_title_id("jawnos-window:", id, sizeof(id)));
	CHECK(!jw_page_surface_title_id(NULL, id, sizeof(id)));

	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 0, "jawnos", "JawnOS");
	jw_window *native = jw_wm_add(&wm, 0, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, page->id, true));
	CHECK(jw_wm_set_mapped(&wm, native->id, true));
	CHECK(jw_wm_set_geometry(&wm, native->id,
		(struct jw_rect){90, 90, 320, 220}));
	jw_page_window lower = {0};
	snprintf(lower.id, sizeof(lower.id), "window_lower");
	snprintf(lower.app_id, sizeof(lower.app_id), "mail");
	lower.geometry = (struct jw_rect){100, 100, 300, 200};
	lower.desk = 1;
	lower.stack = 5;
	lower.visible = true;
	CHECK(jw_wm_page_set(&wm, &lower));
	jw_page_window higher = {0};
	snprintf(higher.id, sizeof(higher.id), "window_higher");
	snprintf(higher.app_id, sizeof(higher.app_id), "notes");
	higher.geometry = (struct jw_rect){120, 120, 80, 80};
	higher.desk = 1;
	higher.stack = 6;
	higher.visible = true;
	CHECK(jw_wm_page_set(&wm, &higher));

	jw_stack_row rows[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t count = jw_wm_stack_rows(&wm, rows,
		 sizeof(rows) / sizeof(rows[0]));
	size_t li = find_page_row(rows, count, "window_lower");
	CHECK(li < count);
	/* A partial higher window does not occlude the lower row. */
	CHECK(!rows[li].occluded);
	/* A higher native window covering it whole does. */
	native->stack = 7;
	count = jw_wm_stack_rows(&wm, rows, sizeof(rows) / sizeof(rows[0]));
	li = find_page_row(rows, count, "window_lower");
	CHECK(li < count && rows[li].occluded);
	/* A minimized native window is not covering anything. */
	native->minimized = true;
	count = jw_wm_stack_rows(&wm, rows, sizeof(rows) / sizeof(rows[0]));
	li = find_page_row(rows, count, "window_lower");
	CHECK(li < count && !rows[li].occluded);
	/* A higher page row covering it whole also occludes it. */
	higher.geometry = (struct jw_rect){100, 100, 300, 200};
	CHECK(jw_wm_page_set(&wm, &higher));
	count = jw_wm_stack_rows(&wm, rows, sizeof(rows) / sizeof(rows[0]));
	li = find_page_row(rows, count, "window_lower");
	CHECK(li < count && rows[li].occluded);
	/* A hidden higher row occludes nothing. */
	higher.visible = false;
	CHECK(jw_wm_page_set(&wm, &higher));
	count = jw_wm_stack_rows(&wm, rows, sizeof(rows) / sizeof(rows[0]));
	li = find_page_row(rows, count, "window_lower");
	CHECK(li < count && !rows[li].occluded);
}

static void test_titlebar_helpers(void) {
	uint8_t bg[3], ink[3], line[3];
	CHECK(jw_titlebar_colour(true, bg, ink, line));
	CHECK(bg[0] == 0x3b && bg[1] == 0x7d && bg[2] == 0xdd);
	uint8_t fbg[3];
	CHECK(jw_titlebar_colour(false, fbg, ink, line));
	CHECK(fbg[0] != bg[0]);
	CHECK(jw_titlebar_glyph('A')[0] != 0);
	CHECK(jw_titlebar_glyph('\x01') == jw_titlebar_glyph('?'));
	CHECK(jw_titlebar_text_width("") == 0);
	CHECK(jw_titlebar_text_width("AB") == 11);
	char label[64];
	CHECK(jw_titlebar_label("mail", "Inbox", 200, false, label,
		sizeof(label)));
	CHECK(strcmp(label, "mail - Inbox") == 0);
	CHECK(jw_titlebar_label("mail", "MAIL", 200, false, label,
		sizeof(label)));
	CHECK(strcmp(label, "MAIL") == 0);
	CHECK(jw_titlebar_label("notes", "A very long window title here", 60,
		false, label, sizeof(label)));
	CHECK(strlen(label) < strlen("notes - A very long window title here"));
	char label_no_controls[64];
	CHECK(jw_titlebar_label("notes", "A very long window title here", 120,
		false, label, sizeof(label)));
	CHECK(jw_titlebar_label("notes", "A very long window title here", 120,
		true, label_no_controls, sizeof(label_no_controls)));
	CHECK(strlen(label_no_controls) < strlen(label));
	jw_titlebar_rect min_rect, close_rect;
	CHECK(jw_titlebar_button_rect(120, JW_TITLEBAR_BUTTON_MINIMIZE,
		&min_rect));
	CHECK(min_rect.x == 54 && min_rect.width == JW_TITLEBAR_BUTTON_W);
	CHECK(jw_titlebar_button_rect(120, JW_TITLEBAR_BUTTON_CLOSE,
		&close_rect));
	CHECK(close_rect.x == 98 && close_rect.width == JW_TITLEBAR_BUTTON_W);
	CHECK(!jw_titlebar_button_rect(40, JW_TITLEBAR_BUTTON_CLOSE,
		&close_rect));
	CHECK(jw_titlebar_button_at(120, 110, 10) == JW_TITLEBAR_BUTTON_CLOSE);
	CHECK(jw_titlebar_button_at(120, 60, 5) == JW_TITLEBAR_BUTTON_MINIMIZE);
	CHECK(jw_titlebar_button_at(120, 18, 10) == JW_TITLEBAR_BUTTON_NONE);
	CHECK(jw_titlebar_button_at(120, 110, 30) == JW_TITLEBAR_BUTTON_NONE);
	jw_titlebar_layout layout = jw_titlebar_geometry(400, 300, 2);
	CHECK(layout.bar_width == 400);
	CHECK(layout.bar_height == JW_TITLEBAR_HEIGHT);
	CHECK(layout.bar_y == -(JW_TITLEBAR_HEIGHT + 2));
	CHECK(layout.total_height == 300 + layout.content_offset_y);
	jw_titlebar_rect abs_rect;
	jw_titlebar_absolute(100, 120, 400, 300, 2, &abs_rect);
	CHECK(abs_rect.x == 100 && abs_rect.y == 96);
	CHECK(abs_rect.width == 400);
	unsigned char pixels[120 * 22 * 4];
	memset(pixels, 0, sizeof(pixels));
	CHECK(jw_titlebar_render(pixels, 120, 22, 120 * 4, "mail", "Inbox",
		true, false));
	int lit = 0;
	for (size_t i = 0; i < sizeof(pixels); i += 4) {
		if (pixels[i + 3] == 255) {
			lit++;
		}
	}
	CHECK(lit > 0);
	unsigned char controls_pixels[120 * 22 * 4];
	memset(controls_pixels, 0, sizeof(controls_pixels));
	CHECK(jw_titlebar_render(controls_pixels, 120, 22, 120 * 4, "mail",
		"Inbox", true, true));
	size_t close_center = (11 * 120 + 109) * 4;
	CHECK(memcmp(&pixels[close_center], &controls_pixels[close_center], 3)
		!= 0);
	CHECK(!jw_titlebar_render(NULL, 120, 22, 480, "mail", "Inbox", true,
		true));
	CHECK(!jw_titlebar_render(pixels, 0, 22, 480, "mail", "Inbox", true,
		true));
}

static void test_input_config_parse_and_match(void) {
	jw_input_config cfg;
	jw_input_config_init(&cfg);
	const char *text =
		"# input settings\n"
		"seat seat0 xcursor_theme breeze-cursors-snow 31\n"
		"input \"*\" {\n"
		"    tap disabled\n"
		"}\n"
		"input \"type:keyboard\" {\n"
		"    xkb_layout us\n"
		"    xkb_options ctrl:nocaps\n"
		"}\n"
		"input \"type:touchpad\" {\n"
		"    tap enabled\n"
		"    natural_scroll disabled\n"
		"    dwt disabled\n"
		"    click_method clickfinger\n"
		"    scroll_method two_finger\n"
		"}\n"
		"input \"type:pointer\" {\n"
		"    accel_profile flat\n"
		"    pointer_accel -0.25\n"
		"}\n"
		"input \"Some Mouse\" left_handed enabled\n";
	CHECK(jw_input_config_parse_text(&cfg, text) == 5);
	CHECK(cfg.count == 5);

	jw_input_rule kbd;
	jw_input_config_match(&cfg, "keyboard0", "keyboard", &kbd);
	CHECK(kbd.xkb_layout_set && strcmp(kbd.xkb_layout, "us") == 0);
	CHECK(kbd.xkb_options_set
		&& strcmp(kbd.xkb_options, "ctrl:nocaps") == 0);
	CHECK(kbd.tap_set && !kbd.tap);
	CHECK(!kbd.accel_profile_set);

	jw_input_rule pad;
	jw_input_config_match(&cfg, "touchpad0", "touchpad", &pad);
	CHECK(pad.tap_set && pad.tap);
	CHECK(pad.natural_scroll_set && !pad.natural_scroll);
	CHECK(pad.dwt_set && !pad.dwt);
	CHECK(pad.click_method_set
		&& pad.click_method == JW_CLICK_CLICKFINGER);
	CHECK(pad.scroll_method_set
		&& pad.scroll_method == JW_SCROLL_TWO_FINGER);
	/* type:pointer also selects touchpads, like Sway. */
	CHECK(pad.pointer_accel_set && pad.pointer_accel == -0.25);

	jw_input_rule ptr;
	jw_input_config_match(&cfg, "mouse0", "pointer", &ptr);
	CHECK(ptr.accel_profile_set && ptr.accel_profile == JW_ACCEL_FLAT);
	CHECK(ptr.pointer_accel_set && ptr.pointer_accel == -0.25);
	CHECK(ptr.tap_set && !ptr.tap);
	CHECK(!ptr.left_handed_set);

	jw_input_rule named;
	jw_input_config_match(&cfg, "Some Mouse", "pointer", &named);
	CHECK(named.left_handed_set && named.left_handed);
	CHECK(named.tap_set && !named.tap);
	CHECK(jw_input_selector_matches("type:pointer", "x", "pointer"));
	CHECK(jw_input_selector_matches("type:pointer", "x", "touchpad"));
	CHECK(!jw_input_selector_matches("type:touchpad", "x", "pointer"));

	jw_input_config bad;
	jw_input_config_init(&bad);
	CHECK(jw_input_config_parse_text(&bad,
		"input \"*\" click_method bogus\n"
		"input \"*\" scroll_method bogus\n") == 2);
	jw_input_rule empty;
	jw_input_config_match(&bad, "touchpad0", "touchpad", &empty);
	CHECK(!empty.click_method_set && !empty.scroll_method_set);
	jw_input_config good;
	jw_input_config_init(&good);
	CHECK(jw_input_config_parse_text(&good,
		"input \"*\" click_method button_areas\n"
		"input \"*\" scroll_method edge\n") == 2);
	jw_input_rule methods;
	jw_input_config_match(&good, "touchpad0", "touchpad", &methods);
	CHECK(methods.click_method_set
		&& methods.click_method == JW_CLICK_BUTTON_AREAS);
	CHECK(methods.scroll_method_set
		&& methods.scroll_method == JW_SCROLL_EDGE);

	char path[] = "/tmp/jw-input-cfg-XXXXXX";
	int fd = mkstemp(path);
	CHECK(fd >= 0);
	if (fd >= 0) {
		const char *body =
			"input \"type:pointer\" {\n accel_profile flat\n}\n";
		CHECK(write(fd, body, strlen(body)) == (ssize_t)strlen(body));
		close(fd);
		setenv("JAWNOS_SWAY_CONFIG", path, 1);
		jw_input_config loaded;
		CHECK(jw_input_config_load(&loaded));
		jw_input_rule loaded_rule;
		jw_input_config_match(&loaded, "mouse", "pointer", &loaded_rule);
		CHECK(loaded_rule.accel_profile_set
			&& loaded_rule.accel_profile == JW_ACCEL_FLAT);
		unsetenv("JAWNOS_SWAY_CONFIG");
		unlink(path);
	}
}

static void test_input_config_repeat_and_pointer_selector(void) {
	jw_input_config cfg;
	jw_input_config_init(&cfg);
	const char *text =
		"repeat_rate 40\n"
		"repeat_delay 450\n"
		"input \"type:pointer\" pointer_accel 0.1\n";
	CHECK(jw_input_config_parse_text(&cfg, text) == 1);
	CHECK(cfg.count == 1);
	CHECK(cfg.repeat_rate_set && cfg.repeat_rate == 40);
	CHECK(cfg.repeat_delay_set && cfg.repeat_delay == 450);
	jw_input_rule pad;
	jw_input_config_match(&cfg, "touchpad0", "touchpad", &pad);
	CHECK(pad.pointer_accel_set && pad.pointer_accel > 0.09
		&& pad.pointer_accel < 0.11);
	CHECK(jw_input_selector_matches("type:pointer", "x", "touchpad"));
	CHECK(jw_input_selector_matches("type:pointer", "x", "pointer"));
	CHECK(!jw_input_selector_matches("type:touchpad", "x", "pointer"));

	jw_input_config bad;
	jw_input_config_init(&bad);
	CHECK(jw_input_config_parse_text(&bad,
		"repeat_rate -1\n"
		"repeat_rate 5000\n"
		"repeat_delay fast\n") == 0);
	CHECK(!bad.repeat_rate_set && !bad.repeat_delay_set);
	jw_input_config zero;
	jw_input_config_init(&zero);
	CHECK(jw_input_config_parse_text(&zero,
		"repeat_rate 0\n"
		"repeat_delay 0\n") == 0);
	CHECK(zero.repeat_rate_set && zero.repeat_rate == 0);
	CHECK(zero.repeat_delay_set && zero.repeat_delay == 0);
}

static void test_input_config_pointer_extras(void) {
	jw_input_config cfg;
	jw_input_config_init(&cfg);
	const char *text =
		"input \"type:touchpad\" {\n"
		"    tap_button_map lmr\n"
		"    drag enabled\n"
		"    drag_lock disabled\n"
		"    scroll_button BTN_SIDE\n"
		"}\n"
		"input \"*\" scroll_button disabled\n"
		"input \"type:touchpad\" tap_button_map bogus\n"
		"input \"type:touchpad\" scroll_button BTN_NOPE\n";
	CHECK(jw_input_config_parse_text(&cfg, text) == 4);
	jw_input_rule pad;
	jw_input_config_match(&cfg, "touchpad0", "touchpad", &pad);
	CHECK(pad.tap_button_map_set && pad.tap_button_map == JW_TAP_MAP_LMR);
	CHECK(pad.drag_set && pad.drag);
	CHECK(pad.drag_lock_set && !pad.drag_lock);
	CHECK(pad.scroll_button_set && pad.scroll_button == 0);

	jw_input_config side;
	jw_input_config_init(&side);
	CHECK(jw_input_config_parse_text(&side,
		"input \"*\" tap_button_map lrm\n"
		"input \"*\" drag disabled\n"
		"input \"*\" drag_lock enabled\n"
		"input \"*\" scroll_button btn_middle\n") == 4);
	jw_input_rule mouse;
	jw_input_config_match(&side, "mouse0", "pointer", &mouse);
	CHECK(mouse.tap_button_map_set && mouse.tap_button_map == JW_TAP_MAP_LRM);
	CHECK(mouse.drag_set && !mouse.drag);
	CHECK(mouse.drag_lock_set && mouse.drag_lock);
	CHECK(mouse.scroll_button_set && mouse.scroll_button == 0x112);

	uint32_t code = 0;
	CHECK(jw_input_button_parse("BTN_LEFT", &code) && code == 0x110);
	CHECK(jw_input_button_parse("BTN_SIDE", &code) && code == 0x113);
	CHECK(jw_input_button_parse("274", &code) && code == 274);
	CHECK(jw_input_button_parse("disabled", &code) && code == 0);
	CHECK(jw_input_button_parse("none", &code) && code == 0);
	CHECK(!jw_input_button_parse("BTN_BOGUS", &code));
	CHECK(!jw_input_button_parse("", &code));
	CHECK(!jw_input_button_parse(NULL, &code));
}

static void test_page_action_queue(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_page_action out[4];
	CHECK(jw_wm_page_action_take(&wm, out, 4) == 0);
	CHECK(jw_wm_page_action_add(&wm, "window_a", "close"));
	CHECK(jw_wm_page_action_add(&wm, "window_b", "minimize"));
	CHECK(jw_wm_page_action_add(&wm, "window_c", "fullscreen"));
	CHECK(!jw_wm_page_action_add(&wm, "window_d", "explode"));
	CHECK(!jw_wm_page_action_add(&wm, "", "close"));
	CHECK(!jw_wm_page_action_add(&wm, NULL, "close"));
	CHECK(!jw_wm_page_action_add(&wm, "window_d", NULL));
	CHECK(jw_wm_page_action_take(&wm, out, 2) == 2);
	CHECK(strcmp(out[0].id, "window_a") == 0);
	CHECK(strcmp(out[0].action, "close") == 0);
	CHECK(strcmp(out[1].id, "window_b") == 0);
	CHECK(strcmp(out[1].action, "minimize") == 0);
	CHECK(jw_wm_page_action_take(&wm, out, 4) == 1);
	CHECK(strcmp(out[0].id, "window_c") == 0);
	CHECK(strcmp(out[0].action, "fullscreen") == 0);
	CHECK(jw_wm_page_action_take(&wm, out, 4) == 0);
	for (size_t i = 0; i < JW_MAX_PAGE_ACTIONS; i++) {
		CHECK(jw_wm_page_action_add(&wm, "window_full", "close"));
	}
	CHECK(!jw_wm_page_action_add(&wm, "window_over", "close"));
	CHECK(jw_wm_page_action_take(&wm, out, 1) == 1);
	CHECK(jw_wm_page_action_take(&wm, out, 0) == 0);
}

static void test_coordinator_bar_placement(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	CHECK(jw_is_coordinator_app(JW_COORDINATOR_APP));
	CHECK(!jw_is_coordinator_app("jawnos"));
	CHECK(!jw_is_coordinator_app("foot"));
	CHECK(!jw_is_coordinator_app(NULL));
	struct jw_rect want = {0, 30 + 670 - JW_COORDINATOR_BAR_HEIGHT,
		1000, JW_COORDINATOR_BAR_HEIGHT};
	CHECK(rect_eq(jw_wm_coordinator_bar_rect(
		(struct jw_rect){0, 30, 1000, 670}), want));
	CHECK(jw_wm_coordinator_bar_rect(
		(struct jw_rect){0, 0, 800, 10}).height == 10);

	jw_window *bar = jw_wm_add(&wm, 10, JW_COORDINATOR_APP,
		"JawnOS Coordinator");
	CHECK(bar != NULL);
	CHECK(!bar->floating);
	CHECK(rect_eq(bar->geometry, want));
	CHECK(!jw_wm_set_geometry(&wm, 10, (struct jw_rect){1, 2, 3, 4}));
	CHECK(!jw_wm_toggle_floating(&wm, 10));
	CHECK(!jw_wm_toggle_fullscreen(&wm, 10));
	CHECK(!jw_wm_set_minimized(&wm, 10, true));
	jw_window *order[JW_MAX_WINDOWS];
	CHECK(jw_wm_stack_order(&wm, order, JW_MAX_WINDOWS) == 0);

	jw_window *term = jw_wm_add(&wm, 11, "foot", "Terminal");
	CHECK(term != NULL);
	CHECK(jw_wm_set_mapped(&wm, 10, true));
	CHECK(jw_wm_set_mapped(&wm, 11, true));
	CHECK(jw_wm_stack_order(&wm, order, JW_MAX_WINDOWS) == 1
		&& order[0] == term);
	jw_stack_row rows[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t nrows = jw_wm_stack_rows(&wm, rows,
		sizeof(rows) / sizeof(rows[0]));
	CHECK(nrows == 2);
	CHECK(!rows[0].page && rows[0].window == term);
	CHECK(!rows[1].page && rows[1].window == bar);

	/* Even a window covering the strip loses the hit test to the bar. */
	CHECK(jw_wm_set_geometry(&wm, 11, (struct jw_rect){0, 30, 1000, 670}));
	CHECK(jw_wm_at(&wm, 500, want.y + want.height - 1) == bar);

	/* A late app_id update turns a floating window into the bar. */
	jw_window *late = jw_wm_add(&wm, 20, "", "");
	CHECK(late != NULL && late->floating);
	jw_wm_update(&wm, 20, JW_COORDINATOR_APP, "JawnOS Coordinator");
	late = jw_wm_find(&wm, 20);
	CHECK(late != NULL && !late->floating);
	CHECK(rect_eq(late->geometry, want));

	/* The bar follows the active desk on a desk switch. */
	CHECK(jw_wm_switch_desk(&wm, 2));
	CHECK(bar->desk == 2);
	CHECK(late->desk == 2);
}

static void test_page_focus_survives_clear_and_re_report(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	jw_page_window a = {0};
	snprintf(a.id, sizeof(a.id), "window_a");
	snprintf(a.app_id, sizeof(a.app_id), "mail");
	a.geometry = (struct jw_rect){10, 40, 320, 240};
	a.desk = 1;
	a.visible = true;
	a.stack = 5;
	CHECK(jw_wm_page_set(&wm, &a));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", true));
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	jw_page_window b = a;
	snprintf(b.id, sizeof(b.id), "window_b");
	snprintf(b.app_id, sizeof(b.app_id), "notes");
	b.stack = 3;
	CHECK(jw_wm_page_set(&wm, &b));

	/* The page reports every change as clear + rows; focus stays on a. */
	CHECK(jw_wm_page_clear(&wm));
	CHECK(jw_wm_page_set(&wm, &b));
	CHECK(jw_wm_page_set(&wm, &a));
	jw_page_window *found = jw_wm_page_find(&wm, "window_a");
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_focused(&wm) == NULL);

	/* Native focus replaces it and a later re-report keeps the native. */
	CHECK(jw_wm_focus(&wm, 2));
	CHECK(jw_wm_page_clear(&wm));
	CHECK(jw_wm_page_set(&wm, &a));
	CHECK(jw_wm_focused(&wm) == term);
	CHECK(jw_wm_page_find(&wm, "window_a") != NULL
		&& !jw_wm_page_find(&wm, "window_a")->focused);

	/* page-focus NULL clears the remembered id. */
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	CHECK(jw_wm_page_focus(&wm, NULL));
	CHECK(jw_wm_page_clear(&wm));
	CHECK(jw_wm_page_set(&wm, &a));
	CHECK(jw_wm_page_find(&wm, "window_a") != NULL
		&& !jw_wm_page_find(&wm, "window_a")->focused);
	(void)page;
}

static void test_page_focus_switches_to_the_row_desk(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	jw_window *page = jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *bar = jw_wm_add(&wm, 2, JW_COORDINATOR_APP, "Bar");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	jw_wm_set_usable(&wm, (struct jw_rect){0, 30, 1000, 670});
	jw_page_window row = {0};
	snprintf(row.id, sizeof(row.id), "window_far");
	snprintf(row.app_id, sizeof(row.app_id), "mail");
	row.geometry = (struct jw_rect){0, 30, 400, 300};
	row.desk = 2;
	row.visible = true;
	row.stack = 7;
	CHECK(jw_wm_page_set(&wm, &row));
	CHECK(jw_wm_page_set_surface(&wm, "window_far", true));
	CHECK(wm.active_desk == 1);
	CHECK(!jw_wm_page_is_visible(&wm, jw_wm_page_find(&wm, "window_far")));

	CHECK(jw_wm_page_focus(&wm, "window_far"));
	CHECK(wm.active_desk == 2);
	jw_page_window *found = jw_wm_page_find(&wm, "window_far");
	CHECK(found != NULL && found->focused);
	CHECK(jw_wm_page_is_visible(&wm, found));
	CHECK(page->desk == 2);
	CHECK(bar->desk == 2);
	CHECK(rect_eq(bar->geometry, jw_wm_coordinator_bar_rect(wm.usable)));
	(void)bar;
}

static void test_hidden_focused_page_row_refocuses(void) {
	jw_wm wm;
	jw_wm_init(&wm, 1000, 700);
	(void)jw_wm_add(&wm, 1, "jawnos", "JawnOS");
	jw_window *term = jw_wm_add(&wm, 2, "foot", "Terminal");
	CHECK(jw_wm_set_mapped(&wm, 1, true));
	CHECK(jw_wm_set_mapped(&wm, 2, true));
	jw_page_window a = {0};
	snprintf(a.id, sizeof(a.id), "window_a");
	snprintf(a.app_id, sizeof(a.app_id), "mail");
	a.desk = 1;
	a.visible = true;
	a.stack = 9;
	CHECK(jw_wm_page_set(&wm, &a));
	CHECK(jw_wm_page_set_surface(&wm, "window_a", true));
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	CHECK(jw_wm_page_find(&wm, "window_a")->focused);

	/* The page reports the focused window hidden: focus goes to the top
	 * visible row instead of staying on a hidden row. */
	a.visible = false;
	CHECK(jw_wm_page_set(&wm, &a));
	jw_page_window *found = jw_wm_page_find(&wm, "window_a");
	CHECK(found != NULL && !found->focused);
	CHECK(jw_wm_focused(&wm) == term);

	/* A focus that vanishes from the report is refocused when it settles. */
	a.visible = true;
	CHECK(jw_wm_page_set(&wm, &a));
	CHECK(jw_wm_page_focus(&wm, "window_a"));
	CHECK(jw_wm_page_clear(&wm));
	jw_wm_page_settle_focus(&wm);
	CHECK(jw_wm_focused(&wm) == term);
	CHECK(wm.focused_page_id[0] == '\0');
}

int main(void) {
	test_titlebar_helpers();
	test_input_config_parse_and_match();
	test_input_config_repeat_and_pointer_selector();
	test_input_config_pointer_extras();
	test_page_fills_usable_and_native_floats();
	test_app_id_update_makes_page();
	test_stack_focus_and_hit_test();
	test_close_refocuses_top();
	test_floating_and_fullscreen_restore();
	test_minimized_hides_and_restores_focus();
	test_desks_move_page_and_keep_native();
	test_output_mode_config();
	test_output_layout_config();
	test_usable_area_change_relayouts();
	test_floating_clamps_to_usable();
	test_floating_resize_edges();
	test_floating_resize_occlusion();
	test_background_helpers();
	test_page_window_registry_and_stack_rows();
	test_page_surface_app_id();
	test_page_surface_binding_and_focus();
	test_page_surface_focus_cycle();
	test_refocus_includes_bound_page_surfaces();
	test_page_surface_title_and_occlusion();
	test_page_action_queue();
	test_coordinator_bar_placement();
	test_page_focus_survives_clear_and_re_report();
	test_page_focus_switches_to_the_row_desk();
	test_hidden_focused_page_row_refocuses();
	if (failures > 0) {
		fprintf(stderr, "wm tests: %d failure(s)\n", failures);
		return 1;
	}
	printf("wm tests: ok\n");
	return 0;
}
