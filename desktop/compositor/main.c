/*
 * jawnos-compositor -- the JawnOS Wayland compositor.
 *
 * This first slice is the wlroots glue: one seat, one output, xdg-shell
 * toplevels, layer-shell surfaces (the session bar) and the scene graph.
 * Window policy lives in wm.c so it can be tested without a compositor; this
 * file translates between wlroots surfaces and that model.
 *
 * Headless smoke test (no DRM device needed):
 *   ./jawnos-compositor --headless 1280x720 --startup 'foot -T probe -e sleep 1'
 */
#define _POSIX_C_SOURCE 200809L

#include <assert.h>
#include <errno.h>
#include <getopt.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <drm_fourcc.h>
#include <linux/input-event-codes.h>

#include <wayland-server-core.h>
#include <wlr/backend.h>
#include <wlr/backend/headless.h>
#include <wlr/backend/libinput.h>
#include <wlr/backend/multi.h>
#include <wlr/render/allocator.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_ext_image_capture_source_v1.h>
#include <wlr/types/wlr_ext_image_copy_capture_v1.h>
#include <wlr/types/wlr_cursor.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/types/wlr_export_dmabuf_v1.h>
#include <wlr/types/wlr_idle_inhibit_v1.h>
#include <wlr/types/wlr_idle_notify_v1.h>
#include <wlr/types/wlr_input_device.h>
#include <wlr/types/wlr_keyboard.h>
#include <wlr/types/wlr_layer_shell_v1.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_output_layout.h>
#include <wlr/types/wlr_pointer.h>
#include <wlr/interfaces/wlr_buffer.h>
#include <wlr/types/wlr_scene.h>
#include <wlr/types/wlr_screencopy_v1.h>
#include <wlr/types/wlr_seat.h>
#include <wlr/types/wlr_session_lock_v1.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_tablet_pad.h>
#include <wlr/types/wlr_tablet_tool.h>
#include <wlr/types/wlr_tablet_v2.h>
#include <wlr/types/wlr_touch.h>
#include <wlr/types/wlr_xcursor_manager.h>
#include <wlr/types/wlr_xdg_decoration_v1.h>
#include <wlr/types/wlr_xdg_output_v1.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/xwayland/xwayland.h>
#include <wlr/util/box.h>
#include <wlr/util/log.h>
#include <xkbcommon/xkbcommon.h>

#include "wm.h"
#include "ipc.h"
#include "config.h"
#include "background.h"
#include "titlebar.h"
#include "input_config.h"

enum jw_cursor_mode {
	JW_CURSOR_PASSTHROUGH,
	JW_CURSOR_MOVE,
	JW_CURSOR_RESIZE,
};

static int JW_TITLEBAR_MARKER;

/* A compositor-owned raw ARGB8888 buffer used for title bars and closing
 * ghosts. The scene buffer holds a reference; the destroy hook frees pixels. */
struct jw_pixel_buffer {
	struct wlr_buffer base;
	unsigned char *pixels;
};

static void jw_pixel_buffer_destroy(struct wlr_buffer *buffer) {
	struct jw_pixel_buffer *pb = (struct jw_pixel_buffer *)buffer;
	free(pb->pixels);
	free(pb);
}

static bool jw_pixel_buffer_begin_data_ptr_access(struct wlr_buffer *buffer,
		uint32_t flags, void **data, uint32_t *format, size_t *stride) {
	if (!(flags & WLR_BUFFER_DATA_PTR_ACCESS_READ)) {
		return false;
	}
	struct jw_pixel_buffer *pb = (struct jw_pixel_buffer *)buffer;
	*data = pb->pixels;
	*format = DRM_FORMAT_ARGB8888;
	*stride = (size_t)buffer->width * 4;
	return true;
}

static void jw_pixel_buffer_end_data_ptr_access(struct wlr_buffer *buffer) {
	(void)buffer;
}

static const struct wlr_buffer_impl jw_pixel_buffer_impl = {
	.destroy = jw_pixel_buffer_destroy,
	.begin_data_ptr_access = jw_pixel_buffer_begin_data_ptr_access,
	.end_data_ptr_access = jw_pixel_buffer_end_data_ptr_access,
};

static struct wlr_scene_buffer *jw_scene_pixel_buffer_create(
		struct wlr_scene_tree *parent, unsigned char *pixels,
		int width, int height, bool titlebar_marker) {
	if (parent == NULL || pixels == NULL || width < 1 || height < 1) {
		free(pixels);
		return NULL;
	}
	struct jw_pixel_buffer *pb = calloc(1, sizeof(*pb));
	if (pb == NULL) {
		free(pixels);
		return NULL;
	}
	pb->pixels = pixels;
	wlr_buffer_init(&pb->base, &jw_pixel_buffer_impl, width, height);
	struct wlr_scene_buffer *sb = wlr_scene_buffer_create(parent,
		&pb->base);
	wlr_buffer_drop(&pb->base);
	if (sb != NULL && titlebar_marker) {
		sb->node.data = &JW_TITLEBAR_MARKER;
	}
	return sb;
}

struct jw_ghost {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_scene_buffer *buffer;
	int from_x, from_y;
	float from_opacity;
	int64_t start_ms;
	int ms;
};

struct jw_server;

struct jw_touch_device {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_input_device *device;
	struct wl_listener destroy;
};

struct jw_tablet {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_tablet *wlr_tablet;
	struct wlr_tablet_v2_tablet *v2;
	struct wl_listener destroy;
};

struct jw_tablet_tool {
	struct wl_list link;
	struct jw_server *server;
	struct jw_tablet *tablet;
	struct wlr_tablet_tool *wlr_tool;
	struct wlr_tablet_v2_tablet_tool *v2;
	double tilt_x, tilt_y;
	bool down;
	struct wl_listener destroy;
	struct wl_listener set_cursor;
};

struct jw_tablet_pad {
	struct wl_list link;
	struct jw_server *server;
	struct jw_tablet *tablet;
	struct wlr_tablet_pad *wlr_pad;
	struct wlr_tablet_v2_tablet_pad *v2;
	struct wlr_surface *current_surface;
	struct wl_listener destroy;
	struct wl_listener attach_tablet;
	struct wl_listener button;
	struct wl_listener ring;
	struct wl_listener strip;
	struct wl_listener surface_destroy;
};

struct jw_server {
	struct wl_display *wl_display;
	struct wlr_backend *backend;
	struct wlr_renderer *renderer;
	struct wlr_allocator *allocator;
	struct wlr_scene *scene;
	struct wlr_scene_output_layout *scene_layout;
	struct wlr_scene_tree *background_tree;
	struct wlr_scene_tree *windows_tree;
	struct wlr_scene_tree *chrome_tree;
	struct wlr_scene_tree *overlay_tree;
	struct wlr_scene_rect *background_rect;
	struct wlr_scene_buffer *background_image;
	int background_image_width;
	int background_image_height;
	uint8_t background_rgb[3];
	struct wlr_scene_rect *lock_blank;
	struct wlr_output_layout *output_layout;
	struct wl_list ghosts;

	struct wlr_xdg_shell *xdg_shell;
	struct wl_listener new_xdg_toplevel;
	struct wl_listener new_xdg_popup;
	struct wl_list toplevels;
	struct wlr_xdg_decoration_manager_v1 *xdg_decoration;
	struct wl_listener new_xdg_decoration;
	struct wlr_compositor *compositor;
	struct wlr_screencopy_manager_v1 *screencopy;
	struct wlr_ext_image_copy_capture_manager_v1 *image_copy_capture;
	struct wlr_ext_output_image_capture_source_manager_v1
		*image_capture_sources;
	struct wlr_xdg_output_manager_v1 *xdg_output;
	struct wlr_export_dmabuf_manager_v1 *export_dmabuf_mgr;
	struct wlr_xwayland *xwayland;
	struct wl_listener new_xwayland_surface;
	struct wl_listener xwayland_ready;

	struct wlr_layer_shell_v1 *layer_shell;
	struct wl_listener new_layer_surface;
	struct wl_list layers;

	struct wlr_session_lock_manager_v1 *session_lock_mgr;
	struct wl_listener new_session_lock;
	struct jw_session_lock *session_lock;
	bool locked;

	struct wlr_cursor *cursor;
	struct wlr_xcursor_manager *cursor_mgr;
	struct wl_listener cursor_motion;
	struct wl_listener cursor_motion_absolute;
	struct wl_listener cursor_button;
	struct wl_listener cursor_axis;
	struct wl_listener cursor_frame;
	struct wl_listener cursor_touch_down;
	struct wl_listener cursor_touch_up;
	struct wl_listener cursor_touch_motion;
	struct wl_listener cursor_touch_cancel;
	struct wl_listener cursor_touch_frame;
	struct wl_listener cursor_tablet_axis;
	struct wl_listener cursor_tablet_proximity;
	struct wl_listener cursor_tablet_tip;
	struct wl_listener cursor_tablet_button;

	struct wlr_seat *seat;
	struct wlr_idle_notifier_v1 *idle_notifier;
	struct wlr_idle_inhibit_manager_v1 *idle_inhibit;
	int idle_inhibitors;
	struct wl_listener new_idle_inhibitor;
	struct wl_listener new_input;
	struct wl_listener request_cursor;
	struct wl_listener pointer_focus_change;
	struct wl_listener request_set_selection;
	struct wl_list keyboards;
	struct wl_list touches;
	struct wlr_tablet_manager_v2 *tablet_v2;
	struct wl_list tablets;
	struct wl_list tablet_pads;
	struct wl_list tablet_tools;

	struct wl_list outputs;
	struct wl_listener new_output;

	jw_input_config input_config;

	enum jw_cursor_mode cursor_mode;
	struct jw_toplevel *grabbed_toplevel;
	bool touch_drag;
	int32_t touch_drag_id;
	bool tablet_pointer_down;
	double grab_x, grab_y;
	struct wlr_box grab_geobox;
	uint32_t resize_edges;

	jw_wm wm;
	struct jw_ipc *ipc;
	struct wl_event_source *anim_timer;
	bool animate;
	bool shutting_down;
	pid_t startup_pid;
	int headless_width;
	int headless_height;
};

struct jw_output {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_output *wlr_output;
	struct wlr_scene_output *scene_output;
	struct wlr_output_layout_output *layout_output;
	bool lock_frame_done;
	struct wl_listener frame;
	struct wl_listener request_state;
	struct wl_listener destroy;
};

struct jw_toplevel {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_xdg_toplevel *xdg_toplevel;
	struct wlr_scene_tree *scene_tree;
	struct wlr_scene_tree *frame_tree;
	struct wlr_scene_rect *frame_top;
	struct wlr_scene_rect *frame_left;
	struct wlr_scene_rect *frame_right;
	struct wlr_scene_rect *frame_bottom;
	struct wlr_scene_buffer *titlebar;
	int titlebar_width;
	bool titlebar_focused;
	bool titlebar_controls;
	int titlebar_border;
	char titlebar_app[JW_APP_MAX];
	char titlebar_title[JW_TITLE_MAX];
	int frame_width;
	int frame_height;
	bool animating;
	bool anim_open;
	bool has_disp;
	int64_t anim_start_ms;
	int anim_ms;
	int anim_from_x;
	int anim_from_y;
	int anim_to_x;
	int anim_to_y;
	int disp_x;
	int disp_y;
	uint32_t wm_id;
	bool is_page_surface;
	char page_id[JW_PAGE_ID_MAX];
	int last_width;
	int last_height;
	struct wl_listener map;
	struct wl_listener unmap;
	struct wl_listener commit;
	struct wl_listener destroy;
	struct wl_listener request_move;
	struct wl_listener request_resize;
	struct wl_listener request_maximize;
	struct wl_listener request_fullscreen;
	struct wl_listener set_title;
	struct wl_listener set_app_id;
	struct wlr_xwayland_surface *x11_surface;
	struct wlr_scene_surface *scene_surface;
	bool is_x11;
	bool x11_override;
	bool x11_minimized;
	bool x11_fullscreen;
	bool x11_map_listening;
	int x11_cfg_x, x11_cfg_y, x11_cfg_w, x11_cfg_h;
	struct wl_listener x11_associate;
	struct wl_listener x11_dissociate;
	struct wl_listener x11_destroy;
	struct wl_listener x11_request_configure;
	struct wl_listener x11_request_move;
	struct wl_listener x11_request_resize;
	struct wl_listener x11_request_minimize;
	struct wl_listener x11_request_maximize;
	struct wl_listener x11_request_fullscreen;
	struct wl_listener x11_request_activate;
	struct wl_listener x11_set_title;
	struct wl_listener x11_set_class;
	struct wl_listener x11_set_override_redirect;
	struct wl_listener x11_set_geometry;
};

struct jw_popup {
	struct wlr_xdg_popup *xdg_popup;
	struct wl_listener commit;
	struct wl_listener destroy;
};

struct jw_keyboard {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_keyboard *wlr_keyboard;
	struct wl_listener modifiers;
	struct wl_listener key;
	struct wl_listener destroy;
};

struct jw_layer {
	struct wl_list link;
	struct jw_server *server;
	struct wlr_layer_surface_v1 *layer_surface;
	struct wlr_scene_layer_surface_v1 *scene_layer;
	struct wl_listener commit;
	struct wl_listener map;
	struct wl_listener unmap;
	struct wl_listener destroy;
};

struct jw_session_lock;

struct jw_lock_surface {
	struct wl_list link;
	struct jw_session_lock *lock;
	struct wlr_session_lock_surface_v1 *surface;
	struct wlr_scene_tree *scene_tree;
	struct wl_listener map;
	struct wl_listener commit;
	struct wl_listener destroy;
};

struct jw_session_lock {
	struct jw_server *server;
	struct wlr_session_lock_v1 *lock;
	struct wl_list surfaces;
	struct wl_listener new_surface;
	struct wl_listener unlock;
	struct wl_listener destroy;
	bool unlocked;
	bool locked_sent;
	bool unlock_linked;
};

struct jw_idle_inhibitor {
	struct jw_server *server;
	struct wl_listener destroy;
};

static void arrange_layers(struct jw_server *server);
static void focus_focused_wm(struct jw_server *server);
static void reset_cursor_mode(struct jw_server *server);
static void refresh_frames(struct jw_server *server);
static void begin_interactive(struct jw_toplevel *toplevel,
	enum jw_cursor_mode mode, uint32_t edges);
static void tablet_pads_set_focus(struct jw_server *server,
	struct wlr_surface *surface);
static struct jw_toplevel *toplevel_at(struct jw_server *server,
	double lx, double ly, struct wlr_surface **surface,
	double *sx, double *sy);
static void server_new_tablet(struct jw_server *server,
	struct wlr_input_device *device);
static void server_new_tablet_pad(struct jw_server *server,
	struct wlr_input_device *device);

static int64_t jw_now_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static double jw_ease_out_cubic(double t) {
	if (t <= 0.0) {
		return 0.0;
	}
	if (t >= 1.0) {
		return 1.0;
	}
	double p = 1.0 - t;
	return 1.0 - p * p * p;
}

static void frame_set_colour(struct wlr_scene_rect *rect,
		const uint8_t rgb[3], float alpha) {
	if (rect == NULL) {
		return;
	}
	float colour[4] = {
		(rgb[0] / 255.0f) * alpha,
		(rgb[1] / 255.0f) * alpha,
		(rgb[2] / 255.0f) * alpha,
		alpha,
	};
	wlr_scene_rect_set_color(rect, colour);
}

static void titlebar_update(struct jw_toplevel *toplevel, int width,
		int height, bool focused, bool visible, const char *app,
		const char *title, bool controls) {
	(void)height;
	if (toplevel == NULL || toplevel->scene_tree == NULL) {
		return;
	}
	if (width < 1) {
		width = 1;
	}
	int border = focused ? 2 : 1;
	const char *app_s = app != NULL ? app : "";
	const char *title_s = title != NULL ? title : "";
	bool rebuild = toplevel->titlebar == NULL
		|| toplevel->titlebar_width != width
		|| toplevel->titlebar_focused != focused
		|| toplevel->titlebar_controls != controls
		|| toplevel->titlebar_border != border
		|| strcmp(toplevel->titlebar_app, app_s) != 0
		|| strcmp(toplevel->titlebar_title, title_s) != 0;
	if (rebuild) {
		int stride = width * 4;
		unsigned char *pixels = calloc((size_t)JW_TITLEBAR_HEIGHT,
			(size_t)stride);
		if (pixels != NULL && !jw_titlebar_render(pixels, width,
				JW_TITLEBAR_HEIGHT, stride, app_s, title_s,
				focused, controls)) {
			free(pixels);
			pixels = NULL;
		}
		struct wlr_scene_buffer *old = toplevel->titlebar;
		toplevel->titlebar = NULL;
		if (pixels != NULL) {
			toplevel->titlebar = jw_scene_pixel_buffer_create(
				toplevel->scene_tree, pixels, width,
				JW_TITLEBAR_HEIGHT, true);
		}
		if (old != NULL) {
			wlr_scene_node_destroy(&old->node);
		}
		toplevel->titlebar_width = width;
		toplevel->titlebar_focused = focused;
		toplevel->titlebar_controls = controls;
		toplevel->titlebar_border = border;
		snprintf(toplevel->titlebar_app,
			sizeof(toplevel->titlebar_app), "%s", app_s);
		snprintf(toplevel->titlebar_title,
			sizeof(toplevel->titlebar_title), "%s", title_s);
	}
	if (toplevel->titlebar != NULL) {
		wlr_scene_node_set_position(&toplevel->titlebar->node, 0,
			-(JW_TITLEBAR_HEIGHT + border));
		wlr_scene_node_set_enabled(&toplevel->titlebar->node, visible);
	}
}

static void frame_update(struct jw_toplevel *toplevel, int width, int height,
		bool focused, bool visible, const char *app, const char *title,
		bool controls) {
	if (toplevel == NULL || toplevel->frame_tree == NULL) {
		return;
	}
	if (width < 1) {
		width = 1;
	}
	if (height < 1) {
		height = 1;
	}
	int border = focused ? 2 : 1;
	wlr_scene_rect_set_size(toplevel->frame_top, width + 2 * border,
		border);
	wlr_scene_node_set_position(&toplevel->frame_top->node, -border,
		-border);
	wlr_scene_rect_set_size(toplevel->frame_bottom, width + 2 * border,
		border);
	wlr_scene_node_set_position(&toplevel->frame_bottom->node, -border,
		height);
	wlr_scene_rect_set_size(toplevel->frame_left, border, height);
	wlr_scene_node_set_position(&toplevel->frame_left->node, -border, 0);
	wlr_scene_rect_set_size(toplevel->frame_right, border, height);
	wlr_scene_node_set_position(&toplevel->frame_right->node, width, 0);
	uint8_t accent[3], line[3];
	jw_parse_colour("#3b7ddd", accent);
	jw_parse_colour("#3a3f47", line);
	const uint8_t *rgb = focused ? accent : line;
	float alpha = focused ? 1.0f : 0.75f;
	frame_set_colour(toplevel->frame_top, rgb, alpha);
	frame_set_colour(toplevel->frame_bottom, rgb, alpha);
	frame_set_colour(toplevel->frame_left, rgb, alpha);
	frame_set_colour(toplevel->frame_right, rgb, alpha);
	toplevel->frame_width = width;
	toplevel->frame_height = height;
	wlr_scene_node_set_enabled(&toplevel->frame_tree->node, visible);
	titlebar_update(toplevel, width, height, focused, visible, app, title,
		controls);
}

static void frame_create(struct jw_toplevel *toplevel) {
	struct wlr_scene_tree *tree = toplevel->scene_tree;
	if (tree == NULL) {
		return;
	}
	toplevel->frame_tree = wlr_scene_tree_create(tree);
	if (toplevel->frame_tree == NULL) {
		return;
	}
	float black[4] = {0.0f, 0.0f, 0.0f, 1.0f};
	toplevel->frame_top = wlr_scene_rect_create(toplevel->frame_tree,
		1, 1, black);
	toplevel->frame_bottom = wlr_scene_rect_create(toplevel->frame_tree,
		1, 1, black);
	toplevel->frame_left = wlr_scene_rect_create(toplevel->frame_tree,
		1, 1, black);
	toplevel->frame_right = wlr_scene_rect_create(toplevel->frame_tree,
		1, 1, black);
	wlr_scene_node_set_enabled(&toplevel->frame_tree->node, false);
}

static void refresh_frames(struct jw_server *server) {
	struct jw_toplevel *toplevel;
	wl_list_for_each(toplevel, &server->toplevels, link) {
		if (toplevel->is_page_surface) {
			jw_page_window *row = jw_wm_page_find(&server->wm,
				toplevel->page_id);
			if (row == NULL || toplevel->frame_tree == NULL) {
				if (toplevel->frame_tree != NULL) {
					wlr_scene_node_set_enabled(
						&toplevel->frame_tree->node, false);
				}
				if (toplevel->titlebar != NULL) {
					wlr_scene_node_set_enabled(
						&toplevel->titlebar->node, false);
				}
				continue;
			}
			bool visible = jw_wm_page_is_visible(&server->wm, row)
				&& !server->locked;
			frame_update(toplevel, row->geometry.width,
				row->geometry.height, row->focused, visible,
				row->app_id, row->title[0] != '\0'
					? row->title : row->app_id, true);
			continue;
		}
		jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
		if (win == NULL) {
			if (toplevel->frame_tree != NULL) {
				wlr_scene_node_set_enabled(
					&toplevel->frame_tree->node, false);
			}
			if (toplevel->titlebar != NULL) {
				wlr_scene_node_set_enabled(
					&toplevel->titlebar->node, false);
			}
			continue;
		}
		if (jw_is_coordinator_app(win->app_id)) {
			if (toplevel->frame_tree != NULL) {
				wlr_scene_node_set_enabled(
					&toplevel->frame_tree->node, false);
			}
			if (toplevel->titlebar != NULL) {
				wlr_scene_node_set_enabled(
					&toplevel->titlebar->node, false);
			}
			continue;
		}
		bool visible = win->mapped && !win->minimized
			&& win->desk == server->wm.active_desk && !win->fullscreen;
		frame_update(toplevel, win->geometry.width,
			win->geometry.height, win->focused, visible,
			win->app_id, win->title[0] != '\0'
				? win->title : win->app_id, true);
	}
}

static int anim_tick(void *data) {
	struct jw_server *server = data;
	int64_t now = jw_now_ms();
	bool any = false;
	struct jw_ghost *ghost, *gtmp;
	wl_list_for_each_safe(ghost, gtmp, &server->ghosts, link) {
		int64_t elapsed = now - ghost->start_ms;
		double p = ghost->ms > 0
			? (double)elapsed / (double)ghost->ms : 1.0;
		if (p < 0.0) {
			p = 0.0;
		}
		if (p >= 1.0) {
			wlr_scene_node_destroy(&ghost->buffer->node);
			wl_list_remove(&ghost->link);
			free(ghost);
			continue;
		}
		double eased = jw_ease_out_cubic(p);
		wlr_scene_buffer_set_opacity(ghost->buffer,
			(float)(ghost->from_opacity * (1.0 - eased)));
		wlr_scene_node_set_position(&ghost->buffer->node,
			ghost->from_x,
			ghost->from_y - (int)lround(eased * 12.0));
		any = true;
	}
	struct jw_toplevel *toplevel;
	wl_list_for_each(toplevel, &server->toplevels, link) {
		if (!toplevel->animating) {
			continue;
		}
		if (toplevel->scene_tree == NULL) {
			toplevel->animating = false;
			toplevel->anim_open = false;
			continue;
		}
		int64_t elapsed = now - toplevel->anim_start_ms;
		double p = toplevel->anim_ms > 0
			? (double)elapsed / (double)toplevel->anim_ms : 1.0;
		double eased = jw_ease_out_cubic(p);
		int x = (int)lround(toplevel->anim_from_x
			+ (toplevel->anim_to_x - toplevel->anim_from_x) * eased);
		int y = (int)lround(toplevel->anim_from_y
			+ (toplevel->anim_to_y - toplevel->anim_from_y) * eased);
		if (p >= 1.0) {
			x = toplevel->anim_to_x;
			y = toplevel->anim_to_y;
			toplevel->animating = false;
			toplevel->anim_open = false;
		}
		wlr_scene_node_set_position(&toplevel->scene_tree->node, x, y);
		toplevel->disp_x = x;
		toplevel->disp_y = y;
		toplevel->has_disp = true;
		if (toplevel->animating) {
			any = true;
		}
	}
	if (any && server->anim_timer != NULL) {
		wl_event_source_timer_update(server->anim_timer, 16);
	}
	return 0;
}

static void start_move_anim(struct jw_toplevel *toplevel,
		int from_x, int from_y, int to_x, int to_y, int ms,
		bool opening) {
	struct jw_server *server = toplevel->server;
	if (toplevel->scene_tree == NULL) {
		toplevel->animating = false;
		toplevel->anim_open = false;
		return;
	}
	if (!server->animate) {
		toplevel->animating = false;
		toplevel->anim_open = false;
		wlr_scene_node_set_position(&toplevel->scene_tree->node,
			to_x, to_y);
		toplevel->disp_x = to_x;
		toplevel->disp_y = to_y;
		toplevel->has_disp = true;
		return;
	}
	toplevel->animating = true;
	toplevel->anim_open = opening;
	toplevel->anim_start_ms = jw_now_ms();
	toplevel->anim_ms = ms < 1 ? 1 : ms;
	toplevel->anim_from_x = from_x;
	toplevel->anim_from_y = from_y;
	toplevel->anim_to_x = to_x;
	toplevel->anim_to_y = to_y;
	wlr_scene_node_set_position(&toplevel->scene_tree->node,
		from_x, from_y);
	toplevel->disp_x = from_x;
	toplevel->disp_y = from_y;
	toplevel->has_disp = true;
	if (server->anim_timer != NULL) {
		wl_event_source_timer_update(server->anim_timer, 16);
	}
}

static void start_open_anim(struct jw_toplevel *toplevel, jw_window *win) {
	if (win == NULL || jw_is_page_app(win->app_id)
			|| jw_is_coordinator_app(win->app_id)
			|| !toplevel->server->animate) {
		return;
	}
	int tx = win->geometry.x;
	int ty = win->geometry.y;
	start_move_anim(toplevel, tx, ty + 24, tx, ty, 200, true);
}

static struct wlr_surface *toplevel_surface(
		const struct jw_toplevel *toplevel) {
	if (toplevel == NULL) {
		return NULL;
	}
	if (toplevel->xdg_toplevel != NULL) {
		return toplevel->xdg_toplevel->base->surface;
	}
	if (toplevel->x11_surface != NULL) {
		return toplevel->x11_surface->surface;
	}
	return NULL;
}

static struct jw_toplevel *toplevel_by_wm(struct jw_server *server,
		uint32_t wm_id) {
	struct jw_toplevel *toplevel;
	wl_list_for_each(toplevel, &server->toplevels, link) {
		if (toplevel->wm_id == wm_id) {
			return toplevel;
		}
	}
	return NULL;
}

static struct jw_toplevel *toplevel_by_page(struct jw_server *server,
		const char *page_id) {
	if (page_id == NULL || *page_id == '\0') {
		return NULL;
	}
	struct jw_toplevel *toplevel;
	wl_list_for_each(toplevel, &server->toplevels, link) {
		if (toplevel->is_page_surface
				&& strcmp(toplevel->page_id, page_id) == 0) {
			return toplevel;
		}
	}
	return NULL;
}

/* Adopt the page-surface role from the xdg app_id: jawnos-window:<id>. */
static void toplevel_sync_role(struct jw_toplevel *toplevel) {
	struct jw_server *server = toplevel->server;
	bool mapped = toplevel->xdg_toplevel->base->surface->mapped;
	char page_id[JW_PAGE_ID_MAX];
	bool page = jw_page_surface_id(toplevel->xdg_toplevel->app_id,
		page_id, sizeof(page_id))
		|| jw_page_surface_title_id(toplevel->xdg_toplevel->title,
			page_id, sizeof(page_id));
	if (page) {
		if (!toplevel->is_page_surface) {
			if (toplevel->wm_id != 0) {
				jw_wm_remove(&server->wm, toplevel->wm_id);
				toplevel->wm_id = 0;
			}
			toplevel->is_page_surface = true;
			snprintf(toplevel->page_id, sizeof(toplevel->page_id),
				"%s", page_id);
		} else if (strcmp(toplevel->page_id, page_id) != 0) {
			if (mapped) {
				jw_wm_page_set_surface(&server->wm,
					toplevel->page_id, false);
			}
			snprintf(toplevel->page_id, sizeof(toplevel->page_id),
				"%s", page_id);
		}
		if (mapped) {
			jw_wm_page_set_surface(&server->wm, toplevel->page_id,
				true);
		}
		return;
	}
	if (!toplevel->is_page_surface) {
		return;
	}
	if (mapped) {
		jw_wm_page_set_surface(&server->wm, toplevel->page_id, false);
	}
	toplevel->is_page_surface = false;
	toplevel->page_id[0] = '\0';
	jw_window *win = jw_wm_add(&server->wm, 0,
		toplevel->xdg_toplevel->app_id, toplevel->xdg_toplevel->title);
	if (win != NULL) {
		toplevel->wm_id = win->id;
		if (mapped) {
			jw_wm_set_mapped(&server->wm, win->id, true);
		}
	}
}

/* Order every window scene node by the merged native/page stack rows. */
static void restack_windows(struct jw_server *server) {
	jw_stack_row rows[JW_MAX_WINDOWS + JW_MAX_PAGE_WINDOWS];
	size_t count = jw_wm_stack_rows(&server->wm, rows,
		 sizeof(rows) / sizeof(rows[0]));
	for (size_t i = 0; i < count; i++) {
		struct jw_toplevel *toplevel = NULL;
		if (rows[i].page) {
			toplevel = toplevel_by_page(server,
				rows[i].page_window->id);
		} else {
			toplevel = toplevel_by_wm(server, rows[i].window->id);
		}
		if (toplevel != NULL && toplevel->scene_tree != NULL) {
			wlr_scene_node_raise_to_top(&toplevel->scene_tree->node);
			if (toplevel->is_x11 && toplevel->x11_surface != NULL) {
				wlr_xwayland_surface_restack(toplevel->x11_surface,
					NULL, XCB_STACK_MODE_ABOVE);
			}
		}
	}
}

static void apply_wm(struct jw_server *server) {
	struct jw_toplevel *toplevel;
	wl_list_for_each(toplevel, &server->toplevels, link) {
		jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
		if (win == NULL || toplevel->scene_tree == NULL) {
			continue;
		}
		bool visible = win->mapped && !win->minimized
			&& win->desk == server->wm.active_desk;
		int target_x = win->geometry.x;
		int target_y = win->geometry.y;
		wlr_scene_node_set_enabled(&toplevel->scene_tree->node, visible);
		if (!visible) {
			toplevel->animating = false;
			toplevel->anim_open = false;
			toplevel->disp_x = target_x;
			toplevel->disp_y = target_y;
			toplevel->has_disp = true;
			wlr_scene_node_set_position(&toplevel->scene_tree->node,
				target_x, target_y);
		} else if (!toplevel->has_disp) {
			wlr_scene_node_set_position(&toplevel->scene_tree->node,
				target_x, target_y);
			toplevel->disp_x = target_x;
			toplevel->disp_y = target_y;
			toplevel->has_disp = true;
			toplevel->animating = false;
			toplevel->anim_open = false;
		} else if (toplevel->animating
				&& toplevel->anim_to_x == target_x
				&& toplevel->anim_to_y == target_y) {
			/* The timer owns the displayed position until it lands. */
		} else if (server->animate
				&& server->grabbed_toplevel != toplevel) {
			int cx = toplevel->disp_x;
			int cy = toplevel->disp_y;
			if (toplevel->animating) {
				cx = toplevel->scene_tree->node.x;
				cy = toplevel->scene_tree->node.y;
			}
			if (cx != target_x || cy != target_y) {
				start_move_anim(toplevel, cx, cy,
					target_x, target_y, 160, false);
			} else {
				wlr_scene_node_set_position(&toplevel->scene_tree->node,
					target_x, target_y);
				toplevel->disp_x = target_x;
				toplevel->disp_y = target_y;
			}
		} else {
			toplevel->animating = false;
			toplevel->anim_open = false;
			wlr_scene_node_set_position(&toplevel->scene_tree->node,
				target_x, target_y);
			toplevel->disp_x = target_x;
			toplevel->disp_y = target_y;
		}
		if (win->geometry.width != toplevel->last_width
				|| win->geometry.height != toplevel->last_height) {
			toplevel->last_width = win->geometry.width;
			toplevel->last_height = win->geometry.height;
			if (toplevel->xdg_toplevel != NULL) {
				wlr_xdg_toplevel_set_size(toplevel->xdg_toplevel,
					win->geometry.width, win->geometry.height);
			}
		}
		if (toplevel->is_x11 && toplevel->x11_surface != NULL
				&& (toplevel->x11_cfg_x != target_x
					|| toplevel->x11_cfg_y != target_y
					|| toplevel->x11_cfg_w != win->geometry.width
					|| toplevel->x11_cfg_h != win->geometry.height)) {
			toplevel->x11_cfg_x = target_x;
			toplevel->x11_cfg_y = target_y;
			toplevel->x11_cfg_w = win->geometry.width;
			toplevel->x11_cfg_h = win->geometry.height;
			wlr_xwayland_surface_configure(toplevel->x11_surface,
				(int16_t)target_x, (int16_t)target_y,
				(uint16_t)win->geometry.width,
				(uint16_t)win->geometry.height);
		}
		if (toplevel->is_x11 && toplevel->x11_surface != NULL) {
			if (toplevel->x11_minimized != win->minimized) {
				toplevel->x11_minimized = win->minimized;
				wlr_xwayland_surface_set_minimized(
					toplevel->x11_surface, win->minimized);
			}
			if (toplevel->x11_fullscreen != win->fullscreen) {
				toplevel->x11_fullscreen = win->fullscreen;
				wlr_xwayland_surface_set_fullscreen(
					toplevel->x11_surface, win->fullscreen);
			}
		}
	}
	struct jw_toplevel *page;
	wl_list_for_each(page, &server->toplevels, link) {
		if (!page->is_page_surface) {
			continue;
		}
		jw_page_window *row = jw_wm_page_find(&server->wm,
			page->page_id);
		bool mapped = page->xdg_toplevel->base->surface->mapped;
		bool visible = jw_wm_page_is_visible(&server->wm, row)
			&& mapped;
		wlr_scene_node_set_enabled(&page->scene_tree->node, visible);
		if (row == NULL) {
			continue;
		}
		row->surface = mapped;
		int tx = row->geometry.x;
		int ty = row->geometry.y;
		if (!visible) {
			page->animating = false;
			page->anim_open = false;
			page->disp_x = tx;
			page->disp_y = ty;
			page->has_disp = true;
			wlr_scene_node_set_position(&page->scene_tree->node, tx, ty);
		} else if (!page->has_disp) {
			start_move_anim(page, tx, ty + 24, tx, ty, 200, true);
		} else if (page->animating && page->anim_to_x == tx
				&& page->anim_to_y == ty) {
			/* The timer owns the displayed position until it lands. */
		} else if (server->animate
				&& server->grabbed_toplevel != page) {
			int cx = page->animating
				? page->scene_tree->node.x : page->disp_x;
			int cy = page->animating
				? page->scene_tree->node.y : page->disp_y;
			if (cx != tx || cy != ty) {
				start_move_anim(page, cx, cy, tx, ty, 160, false);
			} else {
				wlr_scene_node_set_position(
					&page->scene_tree->node, tx, ty);
				page->disp_x = tx;
				page->disp_y = ty;
			}
		} else {
			page->animating = false;
			page->anim_open = false;
			wlr_scene_node_set_position(&page->scene_tree->node, tx, ty);
			page->disp_x = tx;
			page->disp_y = ty;
		}
		if (row->geometry.width > 0 && row->geometry.height > 0
				&& (row->geometry.width != page->last_width
				|| row->geometry.height != page->last_height)) {
			page->last_width = row->geometry.width;
			page->last_height = row->geometry.height;
			wlr_xdg_toplevel_set_size(page->xdg_toplevel,
				row->geometry.width, row->geometry.height);
		}
	}
	restack_windows(server);
	struct jw_toplevel *x11;
	wl_list_for_each(x11, &server->toplevels, link) {
		if (!x11->is_x11 || !x11->x11_override
				|| x11->x11_surface == NULL || x11->scene_tree == NULL
				|| x11->x11_surface->surface == NULL) {
			continue;
		}
		bool mapped = x11->x11_surface->surface->mapped;
		wlr_scene_node_set_enabled(&x11->scene_tree->node, mapped);
		wlr_scene_node_set_position(&x11->scene_tree->node,
			x11->x11_surface->x, x11->x11_surface->y);
		if (mapped) {
			wlr_scene_node_raise_to_top(&x11->scene_tree->node);
		}
	}
	refresh_frames(server);
}

static void arrange_layers(struct jw_server *server) {
	struct wlr_box primary = {0};
	bool have_primary = false;
	bool primary_contains_origin = false;
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (!output->wlr_output->enabled) {
			continue;
		}
		struct wlr_box full;
		wlr_output_layout_get_box(server->output_layout,
			output->wlr_output, &full);
		struct wlr_box usable = full;
		const int order[] = {
			ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND,
			ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
			ZWLR_LAYER_SHELL_V1_LAYER_TOP,
			ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
		};
		for (size_t i = 0; i < sizeof(order) / sizeof(order[0]); i++) {
			struct jw_layer *layer;
			wl_list_for_each(layer, &server->layers, link) {
				if (layer->layer_surface->output != output->wlr_output) {
					continue;
				}
				if (!layer->layer_surface->initialized) {
					continue;
				}
				if ((int)layer->layer_surface->current.layer != order[i]) {
					continue;
				}
				wlr_scene_layer_surface_v1_configure(
					layer->scene_layer, &full, &usable);
			}
		}
		bool contains = full.x <= 0 && full.y <= 0
			&& full.x + full.width > 0 && full.y + full.height > 0;
		if (!have_primary
				|| (contains && !primary_contains_origin)) {
			primary = usable;
			have_primary = true;
			primary_contains_origin = contains;
		}
	}
	if (have_primary) {
		jw_wm_set_usable(&server->wm, (struct jw_rect){
			primary.x, primary.y, primary.width, primary.height,
		});
	}
	apply_wm(server);
}

static void focus_toplevel(struct jw_server *server,
		struct jw_toplevel *toplevel) {
	if (toplevel == NULL || server->locked) {
		return;
	}
	if (toplevel->is_x11 && toplevel->x11_override) {
		return;
	}
	struct wlr_seat *seat = server->seat;
	struct wlr_surface *surface = toplevel_surface(toplevel);
	if (surface == NULL) {
		return;
	}
	tablet_pads_set_focus(server, surface);
	struct wlr_surface *prev_surface = seat->keyboard_state.focused_surface;
	if (prev_surface == surface) {
		if (toplevel->is_page_surface) {
			jw_wm_page_focus(&server->wm, toplevel->page_id);
		} else {
			jw_wm_focus(&server->wm, toplevel->wm_id);
		}
		refresh_frames(server);
		return;
	}
	if (prev_surface != NULL) {
		struct wlr_xdg_toplevel *prev_toplevel =
			wlr_xdg_toplevel_try_from_wlr_surface(prev_surface);
		if (prev_toplevel != NULL) {
			wlr_xdg_toplevel_set_activated(prev_toplevel, false);
		}
		struct wlr_xwayland_surface *prev_x11 =
			wlr_xwayland_surface_try_from_wlr_surface(prev_surface);
		if (prev_x11 != NULL) {
			wlr_xwayland_surface_activate(prev_x11, false);
		}
	}
	if (toplevel->is_page_surface) {
		jw_wm_page_focus(&server->wm, toplevel->page_id);
	} else {
		jw_wm_focus(&server->wm, toplevel->wm_id);
	}
	restack_windows(server);
	if (toplevel->xdg_toplevel != NULL) {
		wlr_xdg_toplevel_set_activated(toplevel->xdg_toplevel, true);
	} else if (toplevel->is_x11 && toplevel->x11_surface != NULL) {
		wlr_xwayland_surface_activate(toplevel->x11_surface, true);
		wlr_xwayland_surface_restack(toplevel->x11_surface, NULL,
			XCB_STACK_MODE_ABOVE);
	}
	struct wlr_keyboard *keyboard = wlr_seat_get_keyboard(seat);
	if (keyboard != NULL) {
		wlr_seat_keyboard_notify_enter(seat, surface,
			keyboard->keycodes, keyboard->num_keycodes,
			&keyboard->modifiers);
	}
	refresh_frames(server);
}

static void focus_focused_wm(struct jw_server *server) {
	if (server->locked) {
		return;
	}
	jw_window *win = jw_wm_focused(&server->wm);
	struct jw_toplevel *toplevel = win != NULL
		? toplevel_by_wm(server, win->id) : NULL;
	if (toplevel != NULL && toplevel_surface(toplevel) != NULL) {
		focus_toplevel(server, toplevel);
		return;
	}
	const jw_page_window *page = NULL;
	for (size_t i = 0; i < jw_wm_page_count(&server->wm); i++) {
		const jw_page_window *row = jw_wm_page_at(&server->wm, i);
		if (row != NULL && row->focused) {
			page = row;
			break;
		}
	}
	struct jw_toplevel *page_toplevel = page != NULL
		? toplevel_by_page(server, page->id) : NULL;
	if (page_toplevel != NULL) {
		focus_toplevel(server, page_toplevel);
		return;
	}
	jw_wm_page_focus(&server->wm, NULL);
	wlr_seat_keyboard_clear_focus(server->seat);
	refresh_frames(server);
}

static void focus_layer(struct jw_server *server, struct jw_layer *layer) {
	if (server->locked || layer == NULL || layer->layer_surface == NULL
			|| layer->layer_surface->surface == NULL) {
		return;
	}
	struct wlr_surface *surface = layer->layer_surface->surface;
	tablet_pads_set_focus(server, surface);
	struct wlr_surface *prev = server->seat->keyboard_state.focused_surface;
	if (prev == surface) {
		return;
	}
	if (prev != NULL) {
		struct wlr_xdg_toplevel *prev_toplevel =
			wlr_xdg_toplevel_try_from_wlr_surface(prev);
		if (prev_toplevel != NULL) {
			wlr_xdg_toplevel_set_activated(prev_toplevel, false);
		}
	}
	struct wlr_keyboard *keyboard = wlr_seat_get_keyboard(server->seat);
	if (keyboard != NULL) {
		wlr_seat_keyboard_notify_enter(server->seat, surface,
			keyboard->keycodes, keyboard->num_keycodes,
			&keyboard->modifiers);
	} else {
		wlr_seat_keyboard_notify_enter(server->seat, surface,
			NULL, 0, NULL);
	}
}

static void notify_activity(struct jw_server *server) {
	if (server->idle_notifier != NULL && server->seat != NULL) {
		wlr_idle_notifier_v1_notify_activity(server->idle_notifier,
			server->seat);
	}
}

static void schedule_frames(struct jw_server *server) {
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (output->wlr_output->enabled) {
			wlr_output_schedule_frame(output->wlr_output);
		}
	}
}

static bool server_layout_box(struct jw_server *server, struct wlr_box *out) {
	bool any = false;
	int min_x = 0, min_y = 0, max_x = 0, max_y = 0;
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (!output->wlr_output->enabled) {
			continue;
		}
		struct wlr_box box;
		wlr_output_layout_get_box(server->output_layout,
			output->wlr_output, &box);
		if (box.width <= 0 || box.height <= 0) {
			continue;
		}
		if (!any) {
			min_x = box.x;
			min_y = box.y;
			max_x = box.x + box.width;
			max_y = box.y + box.height;
			any = true;
			continue;
		}
		if (box.x < min_x) min_x = box.x;
		if (box.y < min_y) min_y = box.y;
		if (box.x + box.width > max_x) max_x = box.x + box.width;
		if (box.y + box.height > max_y) max_y = box.y + box.height;
	}
	if (!any) {
		min_x = 0;
		min_y = 0;
		max_x = 1024;
		max_y = 768;
	}
	out->x = min_x;
	out->y = min_y;
	out->width = max_x - min_x;
	out->height = max_y - min_y;
	return any;
}

static void background_update_layout(struct jw_server *server) {
	struct wlr_box box;
	server_layout_box(server, &box);
	if (server->background_rect != NULL) {
		wlr_scene_rect_set_size(server->background_rect,
			box.width, box.height);
		wlr_scene_node_set_position(&server->background_rect->node,
			box.x, box.y);
	}
	if (server->background_image != NULL
			&& server->background_image_width > 0
			&& server->background_image_height > 0) {
		int iw = server->background_image_width;
		int ih = server->background_image_height;
		struct wlr_fbox src = {0, 0, iw, ih};
		double cover[4] = {0, 0, iw, ih};
		if (jw_cover_source(iw, ih, box.width, box.height, cover)) {
			src.x = cover[0];
			src.y = cover[1];
			src.width = cover[2];
			src.height = cover[3];
		}
		wlr_scene_buffer_set_source_box(server->background_image, &src);
		wlr_scene_buffer_set_dest_size(server->background_image,
			box.width, box.height);
		wlr_scene_node_set_position(&server->background_image->node,
			box.x, box.y);
	}
}

static void lock_update_backdrop(struct jw_server *server) {
	if (server->lock_blank == NULL) {
		return;
	}
	struct wlr_box box;
	server_layout_box(server, &box);
	wlr_scene_rect_set_size(server->lock_blank, box.width, box.height);
	wlr_scene_node_set_position(&server->lock_blank->node, box.x, box.y);
}

static void set_content_visible(struct jw_server *server, bool visible) {
	if (server->windows_tree != NULL) {
		wlr_scene_node_set_enabled(&server->windows_tree->node, visible);
	}
	if (server->chrome_tree != NULL) {
		wlr_scene_node_set_enabled(&server->chrome_tree->node, visible);
	}
	if (!visible) {
		struct jw_toplevel *toplevel;
		wl_list_for_each(toplevel, &server->toplevels, link) {
			toplevel->animating = false;
			toplevel->anim_open = false;
			jw_window *win = jw_wm_find(&server->wm,
				toplevel->wm_id);
			if (win != NULL) {
				toplevel->disp_x = win->geometry.x;
				toplevel->disp_y = win->geometry.y;
				toplevel->has_disp = true;
				wlr_scene_node_set_position(
					&toplevel->scene_tree->node,
					win->geometry.x, win->geometry.y);
			}
		}
	}
}

static void focus_lock_surface(struct jw_server *server,
		struct wlr_surface *surface) {
	if (surface == NULL || server->seat == NULL) {
		return;
	}
	if (server->seat->keyboard_state.focused_surface == surface) {
		return;
	}
	struct wlr_keyboard *keyboard = wlr_seat_get_keyboard(server->seat);
	if (keyboard != NULL) {
		wlr_seat_keyboard_notify_enter(server->seat, surface,
			keyboard->keycodes, keyboard->num_keycodes,
			&keyboard->modifiers);
	} else {
		wlr_seat_keyboard_notify_enter(server->seat, surface,
			NULL, 0, NULL);
	}
}

static bool lock_surfaces_ready(struct jw_server *server) {
	if (server->session_lock == NULL) {
		return false;
	}
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (!output->wlr_output->enabled) {
			continue;
		}
		bool found = false;
		struct jw_lock_surface *ls;
		wl_list_for_each(ls, &server->session_lock->surfaces, link) {
			if (ls->surface != NULL
					&& ls->surface->output == output->wlr_output
					&& ls->surface->surface != NULL
					&& ls->surface->surface->mapped) {
				found = true;
				break;
			}
		}
		if (!found) {
			return false;
		}
	}
	return true;
}

static bool lock_frames_done(struct jw_server *server) {
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (output->wlr_output->enabled && !output->lock_frame_done) {
			return false;
		}
	}
	return true;
}

static void maybe_send_locked(struct jw_server *server) {
	if (server->session_lock == NULL
			|| server->session_lock->locked_sent) {
		return;
	}
	if (!server->locked || !lock_surfaces_ready(server)
			|| !lock_frames_done(server)) {
		return;
	}
	server->session_lock->locked_sent = true;
	wlr_session_lock_v1_send_locked(server->session_lock->lock);
	wlr_log(WLR_INFO, "session locked");
}

static struct wlr_surface *lock_surface_at(struct jw_server *server,
		double lx, double ly, double *sx, double *sy) {
	if (server->overlay_tree == NULL) {
		return NULL;
	}
	struct wlr_scene_node *node = wlr_scene_node_at(
		&server->overlay_tree->node, lx, ly, sx, sy);
	if (node == NULL || node->type != WLR_SCENE_NODE_BUFFER) {
		return NULL;
	}
	struct wlr_scene_buffer *buffer = wlr_scene_buffer_from_node(node);
	struct wlr_scene_surface *scene_surface =
		wlr_scene_surface_try_from_buffer(buffer);
	return scene_surface != NULL ? scene_surface->surface : NULL;
}

static void lock_surface_map(struct wl_listener *listener, void *data) {
	struct jw_lock_surface *ls =
		wl_container_of(listener, ls, map);
	struct jw_server *server = ls->lock->server;
	focus_lock_surface(server, ls->surface->surface);
	schedule_frames(server);
	maybe_send_locked(server);
}

static void lock_surface_commit(struct wl_listener *listener, void *data) {
	struct jw_lock_surface *ls =
		wl_container_of(listener, ls, commit);
	schedule_frames(ls->lock->server);
}

static void lock_surface_destroy(struct wl_listener *listener, void *data) {
	struct jw_lock_surface *ls =
		wl_container_of(listener, ls, destroy);
	wl_list_remove(&ls->map.link);
	wl_list_remove(&ls->commit.link);
	wl_list_remove(&ls->destroy.link);
	if (ls->scene_tree != NULL) {
		wlr_scene_node_destroy(&ls->scene_tree->node);
	}
	wl_list_remove(&ls->link);
	free(ls);
}

static void session_lock_new_surface(struct wl_listener *listener,
		void *data) {
	struct jw_session_lock *sl =
		wl_container_of(listener, sl, new_surface);
	struct jw_server *server = sl->server;
	struct wlr_session_lock_surface_v1 *lock_surface = data;
	struct jw_lock_surface *ls = calloc(1, sizeof(*ls));
	if (ls == NULL) {
		return;
	}
	ls->lock = sl;
	ls->surface = lock_surface;
	lock_surface->data = ls;
	if (server->overlay_tree != NULL) {
		ls->scene_tree = wlr_scene_tree_create(server->overlay_tree);
		if (ls->scene_tree != NULL) {
			wlr_scene_surface_create(ls->scene_tree,
				lock_surface->surface);
			if (lock_surface->output != NULL) {
				struct wlr_box box;
				wlr_output_layout_get_box(server->output_layout,
					lock_surface->output, &box);
				wlr_scene_node_set_position(
					&ls->scene_tree->node, box.x, box.y);
			}
		}
	}
	int width = 0, height = 0;
	if (lock_surface->output != NULL) {
		wlr_output_effective_resolution(lock_surface->output,
			&width, &height);
	}
	if (width <= 0 || height <= 0) {
		width = 1024;
		height = 768;
	}
	wlr_session_lock_surface_v1_configure(lock_surface,
		(uint32_t)width, (uint32_t)height);
	ls->map.notify = lock_surface_map;
	wl_signal_add(&lock_surface->surface->events.map, &ls->map);
	ls->commit.notify = lock_surface_commit;
	wl_signal_add(&lock_surface->surface->events.commit, &ls->commit);
	ls->destroy.notify = lock_surface_destroy;
	wl_signal_add(&lock_surface->events.destroy, &ls->destroy);
	wl_list_insert(&sl->surfaces, &ls->link);
	if (lock_surface->surface != NULL
			&& lock_surface->surface->mapped) {
		focus_lock_surface(server, lock_surface->surface);
	}
	schedule_frames(server);
	maybe_send_locked(server);
}

static void session_lock_unlock(struct wl_listener *listener, void *data) {
	struct jw_session_lock *sl =
		wl_container_of(listener, sl, unlock);
	struct jw_server *server = sl->server;
	sl->unlocked = true;
	server->locked = false;
	server->session_lock = NULL;
	if (server->overlay_tree != NULL) {
		wlr_scene_node_set_enabled(&server->overlay_tree->node, false);
	}
	set_content_visible(server, true);
	focus_focused_wm(server);
	schedule_frames(server);
	if (sl->unlock_linked) {
		wl_list_remove(&sl->unlock.link);
		sl->unlock_linked = false;
	}
}

static void session_lock_destroy(struct wl_listener *listener, void *data) {
	struct jw_session_lock *sl =
		wl_container_of(listener, sl, destroy);
	struct jw_server *server = sl->server;
	wl_list_remove(&sl->new_surface.link);
	if (sl->unlock_linked) {
		wl_list_remove(&sl->unlock.link);
		sl->unlock_linked = false;
	}
	wl_list_remove(&sl->destroy.link);
	struct jw_lock_surface *ls, *tmp;
	wl_list_for_each_safe(ls, tmp, &sl->surfaces, link) {
		wl_list_remove(&ls->map.link);
		wl_list_remove(&ls->commit.link);
		wl_list_remove(&ls->destroy.link);
		if (ls->scene_tree != NULL) {
			wlr_scene_node_destroy(&ls->scene_tree->node);
		}
		wl_list_remove(&ls->link);
		free(ls);
	}
	if (server->session_lock == sl) {
		server->session_lock = NULL;
	}
	/* A client dying while locked leaves the session black and locked; a new
	 * lock client may take responsibility for unlocking it. A lock destroyed
	 * before the locked event was sent never took effect, so release it. */
	if (!sl->unlocked && server->locked) {
		if (sl->locked_sent) {
			set_content_visible(server, false);
			if (server->overlay_tree != NULL) {
				wlr_scene_node_set_enabled(&server->overlay_tree->node, true);
				wlr_scene_node_raise_to_top(&server->overlay_tree->node);
			}
			lock_update_backdrop(server);
			schedule_frames(server);
		} else {
			server->locked = false;
			if (server->overlay_tree != NULL) {
				wlr_scene_node_set_enabled(&server->overlay_tree->node, false);
			}
			set_content_visible(server, true);
			focus_focused_wm(server);
			schedule_frames(server);
		}
	}
	free(sl);
}

static void server_new_session_lock(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_session_lock);
	struct wlr_session_lock_v1 *lock = data;
	if (server->session_lock != NULL) {
		wlr_session_lock_v1_destroy(lock);
		return;
	}
	struct jw_session_lock *sl = calloc(1, sizeof(*sl));
	if (sl == NULL) {
		wlr_session_lock_v1_destroy(lock);
		return;
	}
	sl->server = server;
	sl->lock = lock;
	wl_list_init(&sl->surfaces);
	lock->data = sl;
	server->session_lock = sl;
	server->locked = true;
	sl->new_surface.notify = session_lock_new_surface;
	wl_signal_add(&lock->events.new_surface, &sl->new_surface);
	sl->unlock.notify = session_lock_unlock;
	wl_signal_add(&lock->events.unlock, &sl->unlock);
	sl->unlock_linked = true;
	sl->destroy.notify = session_lock_destroy;
	wl_signal_add(&lock->events.destroy, &sl->destroy);
	set_content_visible(server, false);
	lock_update_backdrop(server);
	if (server->overlay_tree != NULL) {
		wlr_scene_node_set_enabled(&server->overlay_tree->node, true);
		wlr_scene_node_raise_to_top(&server->overlay_tree->node);
	}
	reset_cursor_mode(server);
	if (server->seat != NULL) {
		wlr_seat_pointer_clear_focus(server->seat);
		wlr_seat_keyboard_clear_focus(server->seat);
	}
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		output->lock_frame_done = false;
	}
	schedule_frames(server);
	wlr_log(WLR_INFO, "session lock requested");
}

static bool ipc_focus_cb(void *data, uint32_t id) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	struct jw_toplevel *toplevel = toplevel_by_wm(server, id);
	if (toplevel == NULL) {
		return false;
	}
	focus_toplevel(server, toplevel);
	return true;
}

static bool ipc_page_focus_cb(void *data, const char *id) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	struct jw_toplevel *toplevel = toplevel_by_page(server, id);
	if (toplevel == NULL) {
		return false;
	}
	focus_toplevel(server, toplevel);
	return true;
}

static bool ipc_close_cb(void *data, uint32_t id) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	struct jw_toplevel *toplevel = toplevel_by_wm(server, id);
	if (toplevel == NULL) {
		return false;
	}
	if (toplevel->xdg_toplevel != NULL) {
		wlr_xdg_toplevel_send_close(toplevel->xdg_toplevel);
		return true;
	}
	if (toplevel->x11_surface != NULL) {
		wlr_xwayland_surface_close(toplevel->x11_surface);
		return true;
	}
	return false;
}

static bool ipc_fullscreen_cb(void *data, uint32_t id) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	jw_window *win = jw_wm_find(&server->wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)) {
		return false;
	}
	if (!jw_wm_toggle_fullscreen(&server->wm, id)) {
		return false;
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	return true;
}

static bool ipc_floating_cb(void *data, uint32_t id) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	jw_window *win = jw_wm_find(&server->wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)) {
		return false;
	}
	if (!jw_wm_toggle_floating(&server->wm, id)) {
		return false;
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	return true;
}

static bool ipc_minimize_cb(void *data, uint32_t id, bool minimized) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	if (!jw_wm_set_minimized(&server->wm, id, minimized)) {
		return false;
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
	return true;
}

static bool ipc_move_cb(void *data, uint32_t id, int x, int y, int w, int h) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	jw_window *win = jw_wm_find(&server->wm, id);
	if (win == NULL || jw_is_page_app(win->app_id)) {
		return false;
	}
	if (!jw_wm_set_geometry(&server->wm, id,
			(struct jw_rect){x, y, w, h})) {
		return false;
	}
	apply_wm(server);
	return true;
}

static bool ipc_desk_cb(void *data, uint32_t desk) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	if (!jw_wm_switch_desk(&server->wm, desk)) {
		return false;
	}
	focus_focused_wm(server);
	apply_wm(server);
	return true;
}

static bool ipc_cycle_cb(void *data, int direction) {
	struct jw_server *server = data;
	if (server->locked) {
		return false;
	}
	if (!jw_wm_cycle(&server->wm, direction)) {
		return false;
	}
	focus_focused_wm(server);
	return true;
}

static bool transform_is_rotated(enum wl_output_transform transform) {
	return transform == WL_OUTPUT_TRANSFORM_90
		|| transform == WL_OUTPUT_TRANSFORM_270
		|| transform == WL_OUTPUT_TRANSFORM_FLIPPED_90
		|| transform == WL_OUTPUT_TRANSFORM_FLIPPED_270;
}

static bool scene_buffer_dims(struct wlr_scene_buffer *sb, int *out_w,
		int *out_h) {
	if (sb->buffer == NULL) {
		return false;
	}
	double src_w = sb->buffer->width;
	double src_h = sb->buffer->height;
	if (sb->src_box.width > 0 && sb->src_box.height > 0) {
		src_w = sb->src_box.width;
		src_h = sb->src_box.height;
	}
	bool rotated = transform_is_rotated(sb->transform);
	int def_w = (int)(rotated ? src_h : src_w);
	int def_h = (int)(rotated ? src_w : src_h);
	int w = sb->dst_width > 0 ? sb->dst_width : def_w;
	int h = sb->dst_height > 0 ? sb->dst_height : def_h;
	if (w <= 0 || h <= 0) {
		return false;
	}
	*out_w = w;
	*out_h = h;
	return true;
}

static bool capture_format_offsets(uint32_t format, int *ro, int *go,
		int *bo, int *ao, bool *has_alpha) {
	switch (format) {
	case DRM_FORMAT_ARGB8888:
	case DRM_FORMAT_XRGB8888:
		*ro = 2; *go = 1; *bo = 0; *ao = 3;
		*has_alpha = format == DRM_FORMAT_ARGB8888;
		return true;
	case DRM_FORMAT_ABGR8888:
	case DRM_FORMAT_XBGR8888:
		*ro = 0; *go = 1; *bo = 2; *ao = 3;
		*has_alpha = format == DRM_FORMAT_ABGR8888;
		return true;
	case DRM_FORMAT_RGBA8888:
	case DRM_FORMAT_RGBX8888:
		*ro = 3; *go = 2; *bo = 1; *ao = 0;
		*has_alpha = format == DRM_FORMAT_RGBA8888;
		return true;
	case DRM_FORMAT_BGRA8888:
	case DRM_FORMAT_BGRX8888:
		*ro = 1; *go = 2; *bo = 3; *ao = 0;
		*has_alpha = format == DRM_FORMAT_BGRA8888;
		return true;
	default:
		return false;
	}
}

struct jw_capture {
	struct jw_server *server;
	int origin_x, origin_y;
	int width, height;
	int scale;
	unsigned char *pixels;
};

struct jw_capture_bounds {
	int min_x, min_y, max_x, max_y;
	bool any;
};

static void capture_bounds_iter(struct wlr_scene_buffer *sb, int sx, int sy,
		void *data) {
	if (sb->node.data == &JW_TITLEBAR_MARKER) {
		return;
	}
	struct jw_capture_bounds *bounds = data;
	(void)sx;
	(void)sy;
	int lx = 0, ly = 0;
	if (!wlr_scene_node_coords(&sb->node, &lx, &ly)) {
		return;
	}
	int w = 0, h = 0;
	if (!scene_buffer_dims(sb, &w, &h)) {
		return;
	}
	if (!bounds->any) {
		bounds->min_x = lx;
		bounds->min_y = ly;
		bounds->max_x = lx + w;
		bounds->max_y = ly + h;
		bounds->any = true;
		return;
	}
	if (lx < bounds->min_x) bounds->min_x = lx;
	if (ly < bounds->min_y) bounds->min_y = ly;
	if (lx + w > bounds->max_x) bounds->max_x = lx + w;
	if (ly + h > bounds->max_y) bounds->max_y = ly + h;
}

static void capture_draw_iter(struct wlr_scene_buffer *sb, int sx, int sy,
		void *data) {
	if (sb->node.data == &JW_TITLEBAR_MARKER) {
		return;
	}
	struct jw_capture *capture = data;
	(void)sx;
	(void)sy;
	int lx = 0, ly = 0;
	if (!wlr_scene_node_coords(&sb->node, &lx, &ly)) {
		return;
	}
	int dst_w = 0, dst_h = 0;
	if (!scene_buffer_dims(sb, &dst_w, &dst_h) || sb->buffer == NULL) {
		return;
	}
	float opacity = sb->opacity;
	if (opacity <= 0.0f) {
		return;
	}
	if (opacity > 1.0f) {
		opacity = 1.0f;
	}
	int out_x = (lx - capture->origin_x) * capture->scale;
	int out_y = (ly - capture->origin_y) * capture->scale;
	int out_w = dst_w * capture->scale;
	int out_h = dst_h * capture->scale;
	if (out_w <= 0 || out_h <= 0) {
		return;
	}
	int x0 = out_x < 0 ? 0 : out_x;
	int y0 = out_y < 0 ? 0 : out_y;
	int x1 = out_x + out_w;
	int y1 = out_y + out_h;
	if (x1 > capture->width) x1 = capture->width;
	if (y1 > capture->height) y1 = capture->height;
	if (x0 >= x1 || y0 >= y1) {
		return;
	}
	struct wlr_texture *texture = wlr_texture_from_buffer(
		capture->server->renderer, sb->buffer);
	if (texture == NULL) {
		return;
	}
	int tex_w = (int)texture->width;
	int tex_h = (int)texture->height;
	if (tex_w <= 0 || tex_h <= 0 || tex_w > 16384 || tex_h > 16384) {
		wlr_texture_destroy(texture);
		return;
	}
	uint32_t format = wlr_texture_preferred_read_format(texture);
	int ro = 0, go = 0, bo = 0, ao = 0;
	bool has_alpha = false;
	if (format == DRM_FORMAT_INVALID
			|| !capture_format_offsets(format, &ro, &go, &bo, &ao,
				&has_alpha)) {
		wlr_texture_destroy(texture);
		return;
	}
	size_t stride = (size_t)tex_w * 4;
	unsigned char *src = calloc((size_t)tex_h, stride);
	if (src == NULL) {
		wlr_texture_destroy(texture);
		return;
	}
	struct wlr_texture_read_pixels_options options = {
		.data = src,
		.format = format,
		.stride = (uint32_t)stride,
		.dst_x = 0,
		.dst_y = 0,
	};
	bool read_ok = wlr_texture_read_pixels(texture, &options);
	wlr_texture_destroy(texture);
	if (!read_ok) {
		free(src);
		return;
	}
	struct wlr_fbox src_box = sb->src_box;
	if (src_box.width <= 0 || src_box.height <= 0) {
		src_box.x = 0;
		src_box.y = 0;
		src_box.width = tex_w;
		src_box.height = tex_h;
	}
	enum wl_output_transform transform = sb->transform;
	for (int dy = y0; dy < y1; dy++) {
		double v = ((double)(dy - out_y) + 0.5) / (double)out_h;
		if (v < 0.0) v = 0.0;
		if (v > 1.0) v = 1.0;
		for (int dx = x0; dx < x1; dx++) {
			double u = ((double)(dx - out_x) + 0.5) / (double)out_w;
			if (u < 0.0) u = 0.0;
			if (u > 1.0) u = 1.0;
			double su = u, sv = v;
			switch (transform) {
			case WL_OUTPUT_TRANSFORM_90:
				su = v; sv = 1.0 - u;
				break;
			case WL_OUTPUT_TRANSFORM_180:
				su = 1.0 - u; sv = 1.0 - v;
				break;
			case WL_OUTPUT_TRANSFORM_270:
				su = 1.0 - v; sv = u;
				break;
			case WL_OUTPUT_TRANSFORM_FLIPPED:
				su = 1.0 - u; sv = v;
				break;
			case WL_OUTPUT_TRANSFORM_FLIPPED_90:
				su = 1.0 - v; sv = 1.0 - u;
				break;
			case WL_OUTPUT_TRANSFORM_FLIPPED_180:
				su = u; sv = 1.0 - v;
				break;
			case WL_OUTPUT_TRANSFORM_FLIPPED_270:
				su = v; sv = u;
				break;
			default:
				break;
			}
			int tx = (int)(src_box.x + su * src_box.width);
			int ty = (int)(src_box.y + sv * src_box.height);
			if (tx < 0) tx = 0;
			if (ty < 0) ty = 0;
			if (tx >= tex_w) tx = tex_w - 1;
			if (ty >= tex_h) ty = tex_h - 1;
			const unsigned char *p = src + (size_t)ty * stride
				+ (size_t)tx * 4;
			double alpha = (has_alpha ? (double)p[ao] / 255.0 : 1.0)
				* (double)opacity;
			if (alpha <= 0.0) {
				continue;
			}
			unsigned char *d = capture->pixels
				+ ((size_t)dy * (size_t)capture->width + (size_t)dx) * 4;
			if (alpha >= 0.999) {
				d[0] = p[ro];
				d[1] = p[go];
				d[2] = p[bo];
			} else {
				d[0] = (unsigned char)(p[ro] * alpha
					+ d[0] * (1.0 - alpha) + 0.5);
				d[1] = (unsigned char)(p[go] * alpha
					+ d[1] * (1.0 - alpha) + 0.5);
				d[2] = (unsigned char)(p[bo] * alpha
					+ d[2] * (1.0 - alpha) + 0.5);
			}
		}
	}
	free(src);
}

static bool write_ppm(const char *path, const unsigned char *pixels,
		int width, int height, uint32_t format, char *err, size_t errlen);

static void capture_draw_rect(struct wlr_scene_rect *rect,
		struct jw_capture *capture) {
	int lx = 0, ly = 0;
	if (!wlr_scene_node_coords(&rect->node, &lx, &ly)) {
		return;
	}
	int out_x = (lx - capture->origin_x) * capture->scale;
	int out_y = (ly - capture->origin_y) * capture->scale;
	int out_w = rect->width * capture->scale;
	int out_h = rect->height * capture->scale;
	if (out_w <= 0 || out_h <= 0) {
		return;
	}
	int x0 = out_x < 0 ? 0 : out_x;
	int y0 = out_y < 0 ? 0 : out_y;
	int x1 = out_x + out_w;
	int y1 = out_y + out_h;
	if (x1 > capture->width) x1 = capture->width;
	if (y1 > capture->height) y1 = capture->height;
	if (x0 >= x1 || y0 >= y1) {
		return;
	}
	double r = rect->color[0] * 255.0;
	double g = rect->color[1] * 255.0;
	double b = rect->color[2] * 255.0;
	double a = rect->color[3];
	for (int y = y0; y < y1; y++) {
		for (int x = x0; x < x1; x++) {
			unsigned char *d = capture->pixels
				+ ((size_t)y * (size_t)capture->width + (size_t)x) * 4;
			if (a >= 0.999) {
				d[0] = (unsigned char)(r + 0.5);
				d[1] = (unsigned char)(g + 0.5);
				d[2] = (unsigned char)(b + 0.5);
			} else {
				d[0] = (unsigned char)(r * a + d[0] * (1.0 - a) + 0.5);
				d[1] = (unsigned char)(g * a + d[1] * (1.0 - a) + 0.5);
				d[2] = (unsigned char)(b * a + d[2] * (1.0 - a) + 0.5);
			}
		}
	}
}

static bool capture_region_ppm(struct jw_server *server,
		struct wlr_scene_node *node, int origin_x, int origin_y,
		int width, int height, int scale, const char *path,
		bool include_background, char *err, size_t errlen) {
	if (width <= 0 || height <= 0 || scale < 1 || scale > 4) {
		snprintf(err, errlen, "capture region has an unsupported size");
		return false;
	}
	long long out_w = (long long)width * scale;
	long long out_h = (long long)height * scale;
	if (out_w > 16384 || out_h > 16384
			|| out_w * out_h > 64LL * 1024 * 1024) {
		snprintf(err, errlen, "capture region is too large");
		return false;
	}
	unsigned char *pixels = calloc((size_t)out_h, (size_t)out_w * 4);
	if (pixels == NULL) {
		snprintf(err, errlen, "out of memory for capture");
		return false;
	}
	struct jw_capture capture = {
		.server = server,
		.origin_x = origin_x,
		.origin_y = origin_y,
		.width = (int)out_w,
		.height = (int)out_h,
		.scale = scale,
		.pixels = pixels,
	};
	if (include_background && server->background_rect != NULL) {
		capture_draw_rect(server->background_rect, &capture);
	}
	wlr_scene_node_for_each_buffer(node, capture_draw_iter, &capture);
	/* capture_draw_iter stores pixels in R,G,B,A byte order; ABGR8888 reads
	 * bytes 0,1,2 as R,G,B in write_ppm(). */
	bool ok = write_ppm(path, pixels, (int)out_w, (int)out_h,
		DRM_FORMAT_ABGR8888, err, errlen);
	free(pixels);
	return ok;
}

static unsigned char *ghost_placeholder_pixels(int width, int height) {
	if (width < 1 || height < 1) {
		return NULL;
	}
	unsigned char *pixels = calloc((size_t)width * (size_t)height, 4);
	if (pixels == NULL) {
		return NULL;
	}
	for (size_t i = 0; i < (size_t)width * (size_t)height; i++) {
		pixels[i * 4 + 0] = 0x35;
		pixels[i * 4 + 1] = 0x2e;
		pixels[i * 4 + 2] = 0x2a;
		pixels[i * 4 + 3] = 255;
	}
	return pixels;
}

static unsigned char *ghost_capture_pixels(struct jw_server *server,
		struct wlr_scene_node *node, int x, int y, int width, int height) {
	if (node == NULL || width < 1 || height < 1) {
		return NULL;
	}
	if ((long long)width * height > 4096LL * 4096LL) {
		return NULL;
	}
	struct jw_capture_bounds bounds = {0};
	wlr_scene_node_for_each_buffer(node, capture_bounds_iter, &bounds);
	if (!bounds.any) {
		return NULL;
	}
	unsigned char *pixels = calloc((size_t)width * (size_t)height, 4);
	if (pixels == NULL) {
		return NULL;
	}
	struct jw_capture capture = {
		.server = server,
		.origin_x = x,
		.origin_y = y,
		.width = width,
		.height = height,
		.scale = 1,
		.pixels = pixels,
	};
	wlr_scene_node_for_each_buffer(node, capture_draw_iter, &capture);
	for (size_t i = 0; i < (size_t)width * (size_t)height; i++) {
		unsigned char r = pixels[i * 4 + 0];
		unsigned char g = pixels[i * 4 + 1];
		unsigned char b = pixels[i * 4 + 2];
		pixels[i * 4 + 0] = b;
		pixels[i * 4 + 1] = g;
		pixels[i * 4 + 2] = r;
		pixels[i * 4 + 3] = 255;
	}
	return pixels;
}

static void ghost_add(struct jw_server *server,
		struct wlr_scene_node *node, int x, int y, int width, int height) {
	if (server == NULL || !server->animate || server->locked
			|| server->chrome_tree == NULL) {
		return;
	}
	if (width < 1 || height < 1) {
		return;
	}
	unsigned char *pixels = ghost_capture_pixels(server, node, x, y,
		width, height);
	if (pixels == NULL) {
		pixels = ghost_placeholder_pixels(width, height);
	}
	if (pixels == NULL) {
		return;
	}
	struct wlr_scene_buffer *sb = jw_scene_pixel_buffer_create(
		server->chrome_tree, pixels, width, height, false);
	if (sb == NULL) {
		return;
	}
	struct jw_ghost *ghost = calloc(1, sizeof(*ghost));
	if (ghost == NULL) {
		wlr_scene_node_destroy(&sb->node);
		return;
	}
	ghost->server = server;
	ghost->buffer = sb;
	ghost->from_x = x;
	ghost->from_y = y;
	ghost->from_opacity = 0.85f;
	ghost->start_ms = jw_now_ms();
	ghost->ms = 160;
	wlr_scene_node_set_position(&sb->node, x, y);
	wlr_scene_buffer_set_opacity(sb, ghost->from_opacity);
	wl_list_insert(&server->ghosts, &ghost->link);
	if (server->anim_timer != NULL) {
		wl_event_source_timer_update(server->anim_timer, 16);
	}
}

static void ghosts_clear(struct jw_server *server) {
	struct jw_ghost *ghost, *tmp;
	wl_list_for_each_safe(ghost, tmp, &server->ghosts, link) {
		if (ghost->buffer != NULL) {
			wlr_scene_node_destroy(&ghost->buffer->node);
		}
		wl_list_remove(&ghost->link);
		free(ghost);
	}
}

static bool ipc_snapshot_cb(void *data, uint32_t id, const char *path,
		int scale, int *width, int *height, int *origin_x, int *origin_y,
		char *err, size_t errlen) {
	struct jw_server *server = data;
	if (server->locked) {
		snprintf(err, errlen, "session is locked");
		return false;
	}
	struct jw_toplevel *toplevel = toplevel_by_wm(server, id);
	if (toplevel == NULL || toplevel->xdg_toplevel == NULL) {
		snprintf(err, errlen, "no such window");
		return false;
	}
	struct jw_capture_bounds bounds = {0};
	wlr_scene_node_for_each_buffer(&toplevel->scene_tree->node,
		capture_bounds_iter, &bounds);
	if (!bounds.any) {
		snprintf(err, errlen, "window has no buffer");
		return false;
	}
	jw_window *win = jw_wm_find(&server->wm, id);
	if (win != NULL && win->mapped) {
		if (win->geometry.x < bounds.min_x) bounds.min_x = win->geometry.x;
		if (win->geometry.y < bounds.min_y) bounds.min_y = win->geometry.y;
		if (win->geometry.x + win->geometry.width > bounds.max_x) {
			bounds.max_x = win->geometry.x + win->geometry.width;
		}
		if (win->geometry.y + win->geometry.height > bounds.max_y) {
			bounds.max_y = win->geometry.y + win->geometry.height;
		}
	}
	int w = bounds.max_x - bounds.min_x;
	int h = bounds.max_y - bounds.min_y;
	if (!capture_region_ppm(server, &toplevel->scene_tree->node,
			bounds.min_x, bounds.min_y, w, h, scale, path, false,
			err, errlen)) {
		return false;
	}
	*width = w * scale;
	*height = h * scale;
	*origin_x = bounds.min_x;
	*origin_y = bounds.min_y;
	return true;
}

static bool ipc_page_snapshot_cb(void *data, const char *id,
		const char *path, int scale, int *width, int *height,
		int *origin_x, int *origin_y, char *err, size_t errlen) {
	struct jw_server *server = data;
	if (server->locked) {
		snprintf(err, errlen, "session is locked");
		return false;
	}
	struct jw_toplevel *toplevel = toplevel_by_page(server, id);
	if (toplevel == NULL || toplevel->xdg_toplevel == NULL) {
		snprintf(err, errlen, "no such page window");
		return false;
	}
	struct jw_capture_bounds bounds = {0};
	wlr_scene_node_for_each_buffer(&toplevel->scene_tree->node,
		capture_bounds_iter, &bounds);
	if (!bounds.any) {
		snprintf(err, errlen, "window has no buffer");
		return false;
	}
	jw_page_window *row = jw_wm_page_find(&server->wm, id);
	if (row != NULL) {
		if (row->geometry.x < bounds.min_x) bounds.min_x = row->geometry.x;
		if (row->geometry.y < bounds.min_y) bounds.min_y = row->geometry.y;
		if (row->geometry.x + row->geometry.width > bounds.max_x) {
			bounds.max_x = row->geometry.x + row->geometry.width;
		}
		if (row->geometry.y + row->geometry.height > bounds.max_y) {
			bounds.max_y = row->geometry.y + row->geometry.height;
		}
	}
	int w = bounds.max_x - bounds.min_x;
	int h = bounds.max_y - bounds.min_y;
	if (!capture_region_ppm(server, &toplevel->scene_tree->node,
			bounds.min_x, bounds.min_y, w, h, scale, path, false,
			err, errlen)) {
		return false;
	}
	*width = w * scale;
	*height = h * scale;
	*origin_x = bounds.min_x;
	*origin_y = bounds.min_y;
	return true;
}

static bool ipc_screenshot_cb(void *data, const char *path,
		const char *output_name, int *width, int *height,
		int *origin_x, int *origin_y, char *err, size_t errlen) {
	struct jw_server *server = data;
	if (server->locked) {
		snprintf(err, errlen, "session is locked");
		return false;
	}
	struct jw_output *chosen = NULL;
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (output_name == NULL || *output_name == '\0'
				|| strcmp(output->wlr_output->name, output_name) == 0) {
			chosen = output;
			break;
		}
	}
	if (chosen == NULL) {
		snprintf(err, errlen, output_name != NULL && *output_name != '\0'
			? "no such output" : "no output is available");
		return false;
	}
	struct wlr_box box;
	wlr_output_layout_get_box(server->output_layout, chosen->wlr_output,
		&box);
	if (box.width <= 0 || box.height <= 0) {
		snprintf(err, errlen, "output has no usable geometry");
		return false;
	}
	if (!capture_region_ppm(server, &server->scene->tree.node,
			box.x, box.y, box.width, box.height, 1, path, true,
			err, errlen)) {
		return false;
	}
	*width = box.width;
	*height = box.height;
	*origin_x = box.x;
	*origin_y = box.y;
	return true;
}

static bool output_mode_list_has(const char *list, const char *item) {
	size_t len = strlen(item);
	const char *p = list;
	while (*p != '\0') {
		const char *end = strchr(p, ',');
		size_t part = end != NULL ? (size_t)(end - p) : strlen(p);
		if (part == len && strncmp(p, item, len) == 0) {
			return true;
		}
		if (end == NULL) {
			break;
		}
		p = end + 1;
	}
	return false;
}

static enum wl_output_transform output_transform_from_config(
		jw_output_transform transform) {
	switch (transform) {
	case JW_TRANSFORM_90:
		return WL_OUTPUT_TRANSFORM_90;
	case JW_TRANSFORM_180:
		return WL_OUTPUT_TRANSFORM_180;
	case JW_TRANSFORM_270:
		return WL_OUTPUT_TRANSFORM_270;
	case JW_TRANSFORM_FLIPPED:
		return WL_OUTPUT_TRANSFORM_FLIPPED;
	case JW_TRANSFORM_FLIPPED_90:
		return WL_OUTPUT_TRANSFORM_FLIPPED_90;
	case JW_TRANSFORM_FLIPPED_180:
		return WL_OUTPUT_TRANSFORM_FLIPPED_180;
	case JW_TRANSFORM_FLIPPED_270:
		return WL_OUTPUT_TRANSFORM_FLIPPED_270;
	case JW_TRANSFORM_NORMAL:
	default:
		return WL_OUTPUT_TRANSFORM_NORMAL;
	}
}

static jw_output_transform output_transform_from_wl(
		enum wl_output_transform transform) {
	switch (transform) {
	case WL_OUTPUT_TRANSFORM_90:
		return JW_TRANSFORM_90;
	case WL_OUTPUT_TRANSFORM_180:
		return JW_TRANSFORM_180;
	case WL_OUTPUT_TRANSFORM_270:
		return JW_TRANSFORM_270;
	case WL_OUTPUT_TRANSFORM_FLIPPED:
		return JW_TRANSFORM_FLIPPED;
	case WL_OUTPUT_TRANSFORM_FLIPPED_90:
		return JW_TRANSFORM_FLIPPED_90;
	case WL_OUTPUT_TRANSFORM_FLIPPED_180:
		return JW_TRANSFORM_FLIPPED_180;
	case WL_OUTPUT_TRANSFORM_FLIPPED_270:
		return JW_TRANSFORM_FLIPPED_270;
	case WL_OUTPUT_TRANSFORM_NORMAL:
	default:
		return JW_TRANSFORM_NORMAL;
	}
}

static bool ipc_outputs_cb(void *data, struct jw_output_row *rows, size_t max,
		size_t *count) {
	struct jw_server *server = data;
	if (rows == NULL || count == NULL || server == NULL) {
		return false;
	}
	size_t n = 0;
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (n >= max) {
			break;
		}
		struct wlr_output *wlr_output = output->wlr_output;
		struct jw_output_row *row = &rows[n];
		memset(row, 0, sizeof(*row));
		snprintf(row->name, sizeof(row->name), "%s",
			wlr_output->name);
		row->enabled = wlr_output->enabled;
		if (output->layout_output != NULL && row->enabled) {
			struct wlr_box box;
			wlr_output_layout_get_box(server->output_layout, wlr_output,
				&box);
			row->x = box.x;
			row->y = box.y;
			row->width = box.width;
			row->height = box.height;
		}
		row->scale = wlr_output->scale;
		snprintf(row->transform, sizeof(row->transform), "%s",
			jw_output_transform_name(output_transform_from_wl(
				wlr_output->transform)));
		if (wlr_output->current_mode != NULL) {
			row->mode_width = wlr_output->current_mode->width;
			row->mode_height = wlr_output->current_mode->height;
		} else {
			row->mode_width = wlr_output->width;
			row->mode_height = wlr_output->height;
		}
		size_t used = 0;
		struct wlr_output_mode *mode;
		wl_list_for_each(mode, &wlr_output->modes, link) {
			char item[48];
			snprintf(item, sizeof(item), "%dx%d", mode->width,
				mode->height);
			if (output_mode_list_has(row->modes, item)) {
				continue;
			}
			size_t len = strlen(item);
			size_t need = len + (used > 0 ? 1 : 0);
			if (used + need + 1 > sizeof(row->modes)) {
				break;
			}
			if (used > 0) {
				row->modes[used++] = ',';
			}
			memcpy(row->modes + used, item, len);
			used += len;
			row->modes[used] = '\0';
		}
		n++;
	}
	*count = n;
	return true;
}

static struct jw_output *output_by_name(struct jw_server *server,
		const char *name) {
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		if (strcmp(output->wlr_output->name, name) == 0) {
			return output;
		}
	}
	return NULL;
}

static void output_detach_layout_scene(struct jw_server *server,
		struct jw_output *output) {
	if (output->scene_output != NULL) {
		wlr_scene_output_destroy(output->scene_output);
		output->scene_output = NULL;
	}
	if (output->layout_output != NULL) {
		wlr_output_layout_remove(server->output_layout,
			output->wlr_output);
		output->layout_output = NULL;
	}
}

static bool output_attach_layout_scene(struct jw_server *server,
		struct jw_output *output, const struct jw_output_config *cfg,
		bool have_cfg) {
	if (output->layout_output != NULL && output->scene_output != NULL) {
		return true;
	}
	if (have_cfg && cfg != NULL && cfg->has_position) {
		output->layout_output = wlr_output_layout_add(
			server->output_layout, output->wlr_output, cfg->x, cfg->y);
		if (output->layout_output != NULL) {
			wlr_log(WLR_INFO, "output %s placed at %d,%d",
				output->wlr_output->name, cfg->x, cfg->y);
		}
	} else {
		output->layout_output = wlr_output_layout_add_auto(
			server->output_layout, output->wlr_output);
	}
	if (output->layout_output == NULL) {
		return false;
	}
	output->scene_output = wlr_scene_output_create(server->scene,
		output->wlr_output);
	if (output->scene_output == NULL) {
		wlr_output_layout_remove(server->output_layout,
			output->wlr_output);
		output->layout_output = NULL;
		return false;
	}
	wlr_scene_output_layout_add_output(server->scene_layout,
		output->layout_output, output->scene_output);
	return true;
}

static void output_relayout(struct jw_server *server) {
	arrange_layers(server);
	lock_update_backdrop(server);
	background_update_layout(server);
	schedule_frames(server);
}

static bool ipc_output_mode_cb(void *data, const char *name, int width,
		int height, int *applied_width, int *applied_height, char *err,
		size_t errlen) {
	struct jw_server *server = data;
	struct jw_output *output = name != NULL
		? output_by_name(server, name) : NULL;
	if (output == NULL) {
		snprintf(err, errlen, "no such output");
		return false;
	}
	struct wlr_output *wlr_output = output->wlr_output;
	struct wlr_output_state state;
	wlr_output_state_init(&state);
	wlr_output_state_set_enabled(&state, true);
	struct wlr_output_mode *chosen = NULL;
	struct wlr_output_mode *candidate;
	wl_list_for_each(candidate, &wlr_output->modes, link) {
		if (candidate->width == width && candidate->height == height) {
			chosen = candidate;
			break;
		}
	}
	if (chosen != NULL) {
		wlr_output_state_set_mode(&state, chosen);
	} else {
		wlr_output_state_set_custom_mode(&state, width, height, 0);
	}
	if (!wlr_output_commit_state(wlr_output, &state)) {
		wlr_output_state_finish(&state);
		snprintf(err, errlen, "could not set mode %dx%d", width,
			height);
		return false;
	}
	wlr_output_state_finish(&state);
	if (output->layout_output == NULL) {
		struct jw_output_config cfg;
		bool have_cfg = jw_config_for_output(wlr_output->name, &cfg);
		if (!output_attach_layout_scene(server, output, &cfg,
				have_cfg)) {
			snprintf(err, errlen, "could not attach output %s",
				name);
			return false;
		}
	}
	struct wlr_box box;
	wlr_output_layout_get_box(server->output_layout, wlr_output, &box);
	wlr_log(WLR_INFO, "output %s mode %dx%d (%d,%d %dx%d)",
		wlr_output->name, width, height, box.x, box.y, box.width,
		box.height);
	if (applied_width != NULL) {
		*applied_width = wlr_output->current_mode != NULL
			? wlr_output->current_mode->width : wlr_output->width;
	}
	if (applied_height != NULL) {
		*applied_height = wlr_output->current_mode != NULL
			? wlr_output->current_mode->height
			: wlr_output->height;
	}
	output_relayout(server);
	return true;
}

static bool ipc_output_scale_cb(void *data, const char *name, double scale,
		double *applied_scale, char *err, size_t errlen) {
	struct jw_server *server = data;
	struct jw_output *output = name != NULL
		? output_by_name(server, name) : NULL;
	if (output == NULL) {
		snprintf(err, errlen, "no such output");
		return false;
	}
	if (!(scale >= 0.5 && scale <= 4.0)) {
		snprintf(err, errlen, "bad scale (want 0.5..4)");
		return false;
	}
	struct wlr_output *wlr_output = output->wlr_output;
	struct wlr_output_state state;
	wlr_output_state_init(&state);
	wlr_output_state_set_scale(&state, scale);
	if (!wlr_output_commit_state(wlr_output, &state)) {
		wlr_output_state_finish(&state);
		snprintf(err, errlen, "could not set scale %.2f", scale);
		return false;
	}
	wlr_output_state_finish(&state);
	wlr_log(WLR_INFO, "output %s scale %.2f", wlr_output->name,
		wlr_output->scale);
	if (applied_scale != NULL) {
		*applied_scale = wlr_output->scale;
	}
	output_relayout(server);
	return true;
}

static bool ipc_output_transform_cb(void *data, const char *name,
		jw_output_transform transform, jw_output_transform *applied,
		char *err, size_t errlen) {
	struct jw_server *server = data;
	struct jw_output *output = name != NULL
		? output_by_name(server, name) : NULL;
	if (output == NULL) {
		snprintf(err, errlen, "no such output");
		return false;
	}
	if (transform == JW_TRANSFORM_UNSET) {
		snprintf(err, errlen, "bad transform");
		return false;
	}
	struct wlr_output *wlr_output = output->wlr_output;
	struct wlr_output_state state;
	wlr_output_state_init(&state);
	wlr_output_state_set_transform(&state,
		output_transform_from_config(transform));
	if (!wlr_output_commit_state(wlr_output, &state)) {
		wlr_output_state_finish(&state);
		snprintf(err, errlen, "could not set transform %s",
			jw_output_transform_name(transform));
		return false;
	}
	wlr_output_state_finish(&state);
	wlr_log(WLR_INFO, "output %s transform %s", wlr_output->name,
		jw_output_transform_name(output_transform_from_wl(
			wlr_output->transform)));
	if (applied != NULL) {
		*applied = output_transform_from_wl(wlr_output->transform);
	}
	output_relayout(server);
	return true;
}

static bool ipc_output_enable_cb(void *data, const char *name,
		bool enabled, char *err, size_t errlen) {
	struct jw_server *server = data;
	struct jw_output *output = name != NULL
		? output_by_name(server, name) : NULL;
	if (output == NULL) {
		snprintf(err, errlen, "no such output");
		return false;
	}
	struct wlr_output *wlr_output = output->wlr_output;
	if (wlr_output->enabled == enabled
			&& ((enabled && output->layout_output != NULL)
				|| (!enabled && output->layout_output == NULL))) {
		return true;
	}
	struct wlr_output_state state;
	wlr_output_state_init(&state);
	wlr_output_state_set_enabled(&state, enabled);
	if (!wlr_output_commit_state(wlr_output, &state)) {
		wlr_output_state_finish(&state);
		snprintf(err, errlen, "could not %s output %s",
			enabled ? "enable" : "disable", name);
		return false;
	}
	wlr_output_state_finish(&state);
	if (enabled) {
		struct jw_output_config cfg;
		bool have_cfg = jw_config_for_output(wlr_output->name, &cfg);
		if (!output_attach_layout_scene(server, output, &cfg,
				have_cfg)) {
			snprintf(err, errlen, "could not attach output %s",
				name);
			return false;
		}
	} else {
		output_detach_layout_scene(server, output);
	}
	wlr_log(WLR_INFO, "output %s %s", name,
		enabled ? "enabled" : "disabled");
	output_relayout(server);
	return true;
}

struct jw_bg_buffer {
	struct wlr_buffer base;
	unsigned char *pixels;
};

static void jw_bg_buffer_destroy(struct wlr_buffer *buffer) {
	struct jw_bg_buffer *bg = (struct jw_bg_buffer *)buffer;
	free(bg->pixels);
	free(bg);
}

static bool jw_bg_buffer_begin_data_ptr_access(struct wlr_buffer *buffer,
		uint32_t flags, void **data, uint32_t *format, size_t *stride) {
	if (!(flags & WLR_BUFFER_DATA_PTR_ACCESS_READ)) {
		return false;
	}
	struct jw_bg_buffer *bg = (struct jw_bg_buffer *)buffer;
	*data = bg->pixels;
	*format = DRM_FORMAT_ARGB8888;
	*stride = (size_t)buffer->width * 4;
	return true;
}

static void jw_bg_buffer_end_data_ptr_access(struct wlr_buffer *buffer) {
	(void)buffer;
}

static const struct wlr_buffer_impl jw_bg_buffer_impl = {
	.destroy = jw_bg_buffer_destroy,
	.begin_data_ptr_access = jw_bg_buffer_begin_data_ptr_access,
	.end_data_ptr_access = jw_bg_buffer_end_data_ptr_access,
};

static void background_clear_image(struct jw_server *server) {
	if (server->background_image != NULL) {
		wlr_scene_node_destroy(&server->background_image->node);
		server->background_image = NULL;
	}
	server->background_image_width = 0;
	server->background_image_height = 0;
}

static void background_set_colour(struct jw_server *server,
		const uint8_t rgb[3]) {
	memcpy(server->background_rgb, rgb, 3);
	if (server->background_rect != NULL) {
		float colour[4] = {
			rgb[0] / 255.0f,
			rgb[1] / 255.0f,
			rgb[2] / 255.0f,
			1.0f,
		};
		wlr_scene_rect_set_color(server->background_rect, colour);
	}
}

static bool ipc_background_colour_cb(void *data, const char *colour,
		char *err, size_t errlen) {
	struct jw_server *server = data;
	uint8_t rgb[3];
	if (!jw_parse_colour(colour, rgb)) {
		snprintf(err, errlen, "invalid colour (expected #RRGGBB)");
		return false;
	}
	background_clear_image(server);
	background_set_colour(server, rgb);
	background_update_layout(server);
	schedule_frames(server);
	wlr_log(WLR_INFO, "background colour #%02x%02x%02x",
		rgb[0], rgb[1], rgb[2]);
	return true;
}

static bool ipc_background_image_cb(void *data, const char *path,
		const char *colour, int *width, int *height,
		char *err, size_t errlen) {
	struct jw_server *server = data;
	uint8_t rgb[3];
	if (colour != NULL && *colour != '\0') {
		if (!jw_parse_colour(colour, rgb)) {
			snprintf(err, errlen, "invalid colour (expected #RRGGBB)");
			return false;
		}
	} else {
		memcpy(rgb, server->background_rgb, 3);
	}
	int w = 0, h = 0;
	unsigned char *pixels = NULL;
	char load_err[256] = {0};
	if (!jw_load_ppm(path, &w, &h, &pixels, load_err,
			sizeof(load_err))) {
		snprintf(err, errlen, "%s", load_err);
		return false;
	}
	struct jw_bg_buffer *bg = calloc(1, sizeof(*bg));
	if (bg == NULL) {
		free(pixels);
		snprintf(err, errlen, "out of memory for the background image");
		return false;
	}
	bg->pixels = pixels;
	wlr_buffer_init(&bg->base, &jw_bg_buffer_impl, w, h);
	struct wlr_scene_buffer *image = wlr_scene_buffer_create(
		server->background_tree, &bg->base);
	wlr_buffer_drop(&bg->base);
	if (image == NULL) {
		snprintf(err, errlen, "could not add the background image to the scene");
		return false;
	}
	struct wlr_scene_buffer *old = server->background_image;
	server->background_image = image;
	server->background_image_width = w;
	server->background_image_height = h;
	if (old != NULL) {
		wlr_scene_node_destroy(&old->node);
	}
	if (colour != NULL && *colour != '\0') {
		background_set_colour(server, rgb);
	}
	background_update_layout(server);
	schedule_frames(server);
	wlr_log(WLR_INFO, "background image %s (%dx%d)", path, w, h);
	*width = w;
	*height = h;
	return true;
}

static bool ipc_dpms_cb(void *data, bool on) {
	struct jw_server *server = data;
	struct jw_output *output;
	wl_list_for_each(output, &server->outputs, link) {
		struct wlr_output *wlr_output = output->wlr_output;
		if (wlr_output->enabled == on) {
			continue;
		}
		struct wlr_output_state state;
		wlr_output_state_init(&state);
		wlr_output_state_set_enabled(&state, on);
		if (on) {
			if (wlr_output->current_mode != NULL) {
				wlr_output_state_set_mode(&state,
					wlr_output->current_mode);
			} else if (wlr_output->width > 0 && wlr_output->height > 0) {
				wlr_output_state_set_custom_mode(&state,
					wlr_output->width, wlr_output->height,
					wlr_output->refresh);
			}
		}
		if (!wlr_output_commit_state(wlr_output, &state)) {
			wlr_log(WLR_ERROR, "could not %s output %s",
				on ? "enable" : "disable", wlr_output->name);
		} else if (on) {
			wlr_output_schedule_frame(wlr_output);
		}
		wlr_output_state_finish(&state);
	}
	return true;
}

static bool write_ppm(const char *path, const unsigned char *pixels,
		int width, int height, uint32_t format, char *err, size_t errlen) {
	int ro = 0, go = 1, bo = 2;
	switch (format) {
	case DRM_FORMAT_ARGB8888:
	case DRM_FORMAT_XRGB8888:
		/* [31:0] A/X:R:G:B little-endian -> B,G,R,A in memory */
		ro = 2; go = 1; bo = 0;
		break;
	case DRM_FORMAT_ABGR8888:
	case DRM_FORMAT_XBGR8888:
		/* [31:0] A/X:B:G:R little-endian -> R,G,B,A in memory */
		ro = 0; go = 1; bo = 2;
		break;
	case DRM_FORMAT_RGBA8888:
		/* [31:0] R:G:B:A little-endian -> A,B,G,R in memory */
		ro = 3; go = 2; bo = 1;
		break;
	case DRM_FORMAT_BGRA8888:
		/* [31:0] B:G:R:A little-endian -> A,R,G,B in memory */
		ro = 1; go = 2; bo = 3;
		break;
	default:
		snprintf(err, errlen, "unsupported window pixel format 0x%x",
			format);
		return false;
	}
	FILE *fh = fopen(path, "wb");
	if (fh == NULL) {
		snprintf(err, errlen, "cannot write %s: %s", path, strerror(errno));
		return false;
	}
	bool ok = fprintf(fh, "P6\n%d %d\n255\n", width, height) > 0;
	unsigned char *row = malloc((size_t)width * 3);
	if (row == NULL) {
		ok = false;
	} else {
		for (int y = 0; ok && y < height; y++) {
			const unsigned char *src = pixels
				+ (size_t)y * (size_t)width * 4;
			for (int x = 0; x < width; x++) {
				row[x * 3 + 0] = src[x * 4 + ro];
				row[x * 3 + 1] = src[x * 4 + go];
				row[x * 3 + 2] = src[x * 4 + bo];
			}
			if (fwrite(row, 1, (size_t)width * 3, fh)
					!= (size_t)width * 3) {
				ok = false;
			}
		}
		free(row);
	}
	if (fclose(fh) != 0) {
		ok = false;
	}
	if (!ok) {
		snprintf(err, errlen, "cannot write %s: %s", path, strerror(errno));
	}
	return ok;
}

static bool ipc_page_clear_cb(void *data) {
	struct jw_server *server = data;
	if (!jw_wm_page_clear(&server->wm)) {
		return false;
	}
	apply_wm(server);
	return true;
}

static bool ipc_page_set_cb(void *data, const char *id, const char *app,
		uint32_t desk, int x, int y, int w, int h, uint64_t stack,
		bool visible, const char *title) {
	struct jw_server *server = data;
	if (id == NULL || id[0] == '\0' || app == NULL || app[0] == '\0') {
		return false;
	}
	int origin_x = 0, origin_y = 0;
	for (size_t i = 0; i < server->wm.count; i++) {
		jw_window *win = &server->wm.windows[i];
		if (jw_is_page_app(win->app_id) && win->mapped) {
			origin_x = win->geometry.x;
			origin_y = win->geometry.y;
			break;
		}
	}
	jw_page_window row = {0};
	snprintf(row.id, sizeof(row.id), "%s", id);
	snprintf(row.app_id, sizeof(row.app_id), "%s", app);
	snprintf(row.title, sizeof(row.title), "%s",
		title != NULL ? title : "");
	row.geometry = (struct jw_rect){x + origin_x, y + origin_y, w, h};
	row.desk = desk;
	row.stack = stack;
	row.visible = visible;
	if (!jw_wm_page_set(&server->wm, &row)) {
		return false;
	}
	apply_wm(server);
	wlr_log(WLR_DEBUG, "page window %s app=%s desk=%u %d,%d %dx%d visible=%d",
		row.id, row.app_id, (unsigned int)row.desk,
		row.geometry.x, row.geometry.y,
		row.geometry.width, row.geometry.height,
		row.visible ? 1 : 0);
	return true;
}

static void ipc_start(struct jw_server *server) {
	struct jw_ipc_ops ops = {
		.data = server,
		.focus = ipc_focus_cb,
		.close = ipc_close_cb,
		.fullscreen = ipc_fullscreen_cb,
		.floating = ipc_floating_cb,
		.minimize = ipc_minimize_cb,
		.move = ipc_move_cb,
		.desk = ipc_desk_cb,
		.cycle = ipc_cycle_cb,
		.snapshot = ipc_snapshot_cb,
		.screenshot = ipc_screenshot_cb,
		.dpms = ipc_dpms_cb,
		.background_colour = ipc_background_colour_cb,
		.background_image = ipc_background_image_cb,
		.page_clear = ipc_page_clear_cb,
		.page_set = ipc_page_set_cb,
		.page_focus = ipc_page_focus_cb,
		.page_snapshot = ipc_page_snapshot_cb,
		.outputs = ipc_outputs_cb,
		.output_mode = ipc_output_mode_cb,
		.output_scale = ipc_output_scale_cb,
		.output_transform = ipc_output_transform_cb,
		.output_enable = ipc_output_enable_cb,
	};
	server->ipc = jw_ipc_create(server->wl_display, &server->wm, &ops,
		NULL);
}

static bool handle_keybinding(struct jw_server *server,
		xkb_keysym_t sym, uint32_t modifiers) {
	switch (sym) {
	case XKB_KEY_q: {
		jw_window *win = jw_wm_focused(&server->wm);
		if (win != NULL && !jw_is_page_app(win->app_id)) {
			struct jw_toplevel *t = toplevel_by_wm(server, win->id);
			if (t != NULL) {
				if (t->xdg_toplevel != NULL) {
					wlr_xdg_toplevel_send_close(t->xdg_toplevel);
				} else if (t->x11_surface != NULL) {
					wlr_xwayland_surface_close(t->x11_surface);
				}
			}
		}
		break;
	}
	case XKB_KEY_Tab: {
		int direction = (modifiers & WLR_MODIFIER_SHIFT) ? -1 : 1;
		jw_wm_cycle(&server->wm, direction);
		focus_focused_wm(server);
		break;
	}
	case XKB_KEY_f: {
		jw_window *win = jw_wm_focused(&server->wm);
		if (win != NULL) {
			jw_wm_toggle_fullscreen(&server->wm, win->id);
			jw_wm_layout(&server->wm);
			apply_wm(server);
		}
		break;
	}
	case XKB_KEY_space: {
		jw_window *win = jw_wm_focused(&server->wm);
		if (win != NULL) {
			jw_wm_toggle_floating(&server->wm, win->id);
			jw_wm_layout(&server->wm);
			apply_wm(server);
		}
		break;
	}
	case XKB_KEY_e:
		if (modifiers & WLR_MODIFIER_SHIFT) {
			wl_display_terminate(server->wl_display);
		}
		break;
	default:
		if (sym >= XKB_KEY_1 && sym <= XKB_KEY_9) {
			uint32_t desk = (uint32_t)(sym - XKB_KEY_1 + 1);
			jw_wm_switch_desk(&server->wm, desk);
			focus_focused_wm(server);
			apply_wm(server);
			break;
		}
		return false;
	}
	return true;
}

static void keyboard_handle_modifiers(struct wl_listener *listener,
		void *data) {
	struct jw_keyboard *keyboard =
		wl_container_of(listener, keyboard, modifiers);
	notify_activity(keyboard->server);
	wlr_seat_set_keyboard(keyboard->server->seat, keyboard->wlr_keyboard);
	wlr_seat_keyboard_notify_modifiers(keyboard->server->seat,
		&keyboard->wlr_keyboard->modifiers);
}

static void keyboard_handle_key(struct wl_listener *listener, void *data) {
	struct jw_keyboard *keyboard =
		wl_container_of(listener, keyboard, key);
	struct jw_server *server = keyboard->server;
	struct wlr_keyboard_key_event *event = data;
	struct wlr_seat *seat = server->seat;
	notify_activity(server);
	if (server->locked) {
		wlr_seat_set_keyboard(seat, keyboard->wlr_keyboard);
		wlr_seat_keyboard_notify_key(seat, event->time_msec,
			event->keycode, event->state);
		return;
	}

	uint32_t keycode = event->keycode + 8;
	const xkb_keysym_t *syms;
	int nsyms = xkb_state_key_get_syms(
		keyboard->wlr_keyboard->xkb_state, keycode, &syms);

	bool handled = false;
	uint32_t modifiers = wlr_keyboard_get_modifiers(keyboard->wlr_keyboard);
	if ((modifiers & WLR_MODIFIER_LOGO)
			&& event->state == WL_KEYBOARD_KEY_STATE_PRESSED) {
		for (int i = 0; i < nsyms; i++) {
			handled = handle_keybinding(server, syms[i], modifiers)
				|| handled;
		}
	}
	if (!handled) {
		wlr_seat_set_keyboard(seat, keyboard->wlr_keyboard);
		wlr_seat_keyboard_notify_key(seat, event->time_msec,
			event->keycode, event->state);
	}
}

static void keyboard_handle_destroy(struct wl_listener *listener,
		void *data) {
	struct jw_keyboard *keyboard =
		wl_container_of(listener, keyboard, destroy);
	wl_list_remove(&keyboard->modifiers.link);
	wl_list_remove(&keyboard->key.link);
	wl_list_remove(&keyboard->destroy.link);
	wl_list_remove(&keyboard->link);
	free(keyboard);
}

static void server_new_keyboard(struct jw_server *server,
		struct wlr_input_device *device) {
	struct wlr_keyboard *wlr_keyboard =
		wlr_keyboard_from_input_device(device);
	struct jw_keyboard *keyboard = calloc(1, sizeof(*keyboard));
	keyboard->server = server;
	keyboard->wlr_keyboard = wlr_keyboard;

	jw_input_rule rule;
	jw_input_config_match(&server->input_config, device->name,
		"keyboard", &rule);
	struct xkb_rule_names names = {
		.layout = rule.xkb_layout_set ? rule.xkb_layout : NULL,
		.variant = rule.xkb_variant_set ? rule.xkb_variant : NULL,
		.options = rule.xkb_options_set ? rule.xkb_options : NULL,
	};
	struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
	struct xkb_keymap *keymap = xkb_keymap_new_from_names(context,
		&names, XKB_KEYMAP_COMPILE_NO_FLAGS);
	wlr_keyboard_set_keymap(wlr_keyboard, keymap);
	xkb_keymap_unref(keymap);
	xkb_context_unref(context);
	int repeat_rate = server->input_config.repeat_rate_set
		? server->input_config.repeat_rate : 25;
	int repeat_delay = server->input_config.repeat_delay_set
		? server->input_config.repeat_delay : 600;
	wlr_keyboard_set_repeat_info(wlr_keyboard, repeat_rate, repeat_delay);

	keyboard->modifiers.notify = keyboard_handle_modifiers;
	wl_signal_add(&wlr_keyboard->events.modifiers, &keyboard->modifiers);
	keyboard->key.notify = keyboard_handle_key;
	wl_signal_add(&wlr_keyboard->events.key, &keyboard->key);
	keyboard->destroy.notify = keyboard_handle_destroy;
	wl_signal_add(&device->events.destroy, &keyboard->destroy);

	wlr_seat_set_keyboard(server->seat, keyboard->wlr_keyboard);
	wl_list_insert(&server->keyboards, &keyboard->link);
}

static void server_configure_pointer(struct jw_server *server,
		struct wlr_input_device *device) {
	if (!wlr_input_device_is_libinput(device)) {
		return;
	}
	struct libinput_device *li = wlr_libinput_get_device_handle(device);
	if (li == NULL) {
		return;
	}
	bool touchpad = libinput_device_config_tap_get_finger_count(li) > 0;
	jw_input_rule rule;
	jw_input_config_match(&server->input_config, device->name,
		touchpad ? "touchpad" : "pointer", &rule);
	if (rule.tap_set && touchpad) {
		libinput_device_config_tap_set_enabled(li, rule.tap
			? LIBINPUT_CONFIG_TAP_ENABLED
			: LIBINPUT_CONFIG_TAP_DISABLED);
	}
	if (rule.tap_button_map_set && touchpad) {
		libinput_device_config_tap_set_button_map(li,
			rule.tap_button_map == JW_TAP_MAP_LMR
				? LIBINPUT_CONFIG_TAP_MAP_LMR
				: LIBINPUT_CONFIG_TAP_MAP_LRM);
	}
	if (rule.drag_set && touchpad) {
		libinput_device_config_tap_set_drag_enabled(li, rule.drag
			? LIBINPUT_CONFIG_DRAG_ENABLED
			: LIBINPUT_CONFIG_DRAG_DISABLED);
	}
	if (rule.drag_lock_set && touchpad) {
		libinput_device_config_tap_set_drag_lock_enabled(li,
			rule.drag_lock
				? LIBINPUT_CONFIG_DRAG_LOCK_ENABLED
				: LIBINPUT_CONFIG_DRAG_LOCK_DISABLED);
	}
	if (rule.click_method_set && touchpad) {
		enum libinput_config_click_method method =
			LIBINPUT_CONFIG_CLICK_METHOD_BUTTON_AREAS;
		if (rule.click_method == JW_CLICK_NONE) {
			method = LIBINPUT_CONFIG_CLICK_METHOD_NONE;
		} else if (rule.click_method == JW_CLICK_CLICKFINGER) {
			method = LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER;
		}
		libinput_device_config_click_set_method(li, method);
	}
	if (rule.scroll_method_set && touchpad) {
		enum libinput_config_scroll_method method =
			LIBINPUT_CONFIG_SCROLL_NO_SCROLL;
		if (rule.scroll_method == JW_SCROLL_TWO_FINGER) {
			method = LIBINPUT_CONFIG_SCROLL_2FG;
		} else if (rule.scroll_method == JW_SCROLL_EDGE) {
			method = LIBINPUT_CONFIG_SCROLL_EDGE;
		} else if (rule.scroll_method == JW_SCROLL_ON_BUTTON_DOWN) {
			method = LIBINPUT_CONFIG_SCROLL_ON_BUTTON_DOWN;
		}
		libinput_device_config_scroll_set_method(li, method);
	}
	if (rule.scroll_button_set
			&& (libinput_device_config_scroll_get_methods(li)
				& LIBINPUT_CONFIG_SCROLL_ON_BUTTON_DOWN)) {
		libinput_device_config_scroll_set_button(li,
			rule.scroll_button);
	}
	if (rule.natural_scroll_set
			&& libinput_device_config_scroll_has_natural_scroll(li)) {
		libinput_device_config_scroll_set_natural_scroll_enabled(li,
			rule.natural_scroll);
	}
	if (rule.left_handed_set) {
		libinput_device_config_left_handed_set(li, rule.left_handed);
	}
	if (rule.dwt_set && touchpad) {
		libinput_device_config_dwt_set_enabled(li, rule.dwt
			? LIBINPUT_CONFIG_DWT_ENABLED
			: LIBINPUT_CONFIG_DWT_DISABLED);
	}
	if (rule.middle_emulation_set && touchpad) {
		libinput_device_config_middle_emulation_set_enabled(li,
			rule.middle_emulation
			? LIBINPUT_CONFIG_MIDDLE_EMULATION_ENABLED
			: LIBINPUT_CONFIG_MIDDLE_EMULATION_DISABLED);
	}
	if (rule.accel_profile_set
			&& libinput_device_config_accel_is_available(li)) {
		libinput_device_config_accel_set_profile(li,
			rule.accel_profile == JW_ACCEL_FLAT
				? LIBINPUT_CONFIG_ACCEL_PROFILE_FLAT
				: LIBINPUT_CONFIG_ACCEL_PROFILE_ADAPTIVE);
	}
	if (rule.pointer_accel_set
			&& libinput_device_config_accel_is_available(li)) {
		libinput_device_config_accel_set_speed(li, rule.pointer_accel);
	}
}

static void update_seat_capabilities(struct jw_server *server) {
	if (server == NULL || server->seat == NULL) {
		return;
	}
	uint32_t caps = WL_SEAT_CAPABILITY_POINTER;
	if (!wl_list_empty(&server->keyboards)) {
		caps |= WL_SEAT_CAPABILITY_KEYBOARD;
	}
	if (!wl_list_empty(&server->touches)) {
		caps |= WL_SEAT_CAPABILITY_TOUCH;
	}
	wlr_seat_set_capabilities(server->seat, caps);
}

static void server_touch_destroy(struct wl_listener *listener, void *data) {
	struct jw_touch_device *td =
		wl_container_of(listener, td, destroy);
	struct jw_server *server = td->server;
	wl_list_remove(&td->destroy.link);
	wl_list_remove(&td->link);
	free(td);
	update_seat_capabilities(server);
}

static void server_new_touch(struct jw_server *server,
		struct wlr_input_device *device) {
	struct jw_touch_device *td = calloc(1, sizeof(*td));
	if (td == NULL) {
		return;
	}
	td->server = server;
	td->device = device;
	td->destroy.notify = server_touch_destroy;
	wl_signal_add(&device->events.destroy, &td->destroy);
	wl_list_insert(&server->touches, &td->link);
}

static void server_new_input(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_input);
	struct wlr_input_device *device = data;
	switch (device->type) {
	case WLR_INPUT_DEVICE_KEYBOARD:
		server_new_keyboard(server, device);
		break;
	case WLR_INPUT_DEVICE_POINTER:
		wlr_cursor_attach_input_device(server->cursor, device);
		server_configure_pointer(server, device);
		break;
	case WLR_INPUT_DEVICE_TOUCH:
		wlr_cursor_attach_input_device(server->cursor, device);
		server_new_touch(server, device);
		break;
	case WLR_INPUT_DEVICE_TABLET:
		wlr_cursor_attach_input_device(server->cursor, device);
		server_new_tablet(server, device);
		break;
	case WLR_INPUT_DEVICE_TABLET_PAD:
		server_new_tablet_pad(server, device);
		break;
	default:
		break;
	}
	update_seat_capabilities(server);
}

static void seat_request_cursor(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, request_cursor);
	struct wlr_seat_pointer_request_set_cursor_event *event = data;
	struct wlr_seat_client *focused_client =
		server->seat->pointer_state.focused_client;
	if (focused_client == event->seat_client) {
		wlr_cursor_set_surface(server->cursor, event->surface,
			event->hotspot_x, event->hotspot_y);
	}
}

static void seat_pointer_focus_change(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, pointer_focus_change);
	struct wlr_seat_pointer_focus_change_event *event = data;
	tablet_pads_set_focus(server, event->new_surface);
	if (event->new_surface == NULL) {
		wlr_cursor_set_xcursor(server->cursor, server->cursor_mgr,
			"default");
	}
}

static void seat_request_set_selection(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, request_set_selection);
	struct wlr_seat_request_set_selection_event *event = data;
	wlr_seat_set_selection(server->seat, event->source, event->serial);
}

static struct jw_toplevel *toplevel_at(struct jw_server *server,
		double lx, double ly, struct wlr_surface **surface,
		double *sx, double *sy) {
	struct wlr_scene_node *node = wlr_scene_node_at(
		&server->scene->tree.node, lx, ly, sx, sy);
	*surface = NULL;
	if (node == NULL || node->type != WLR_SCENE_NODE_BUFFER) {
		return NULL;
	}
	struct wlr_scene_buffer *scene_buffer =
		wlr_scene_buffer_from_node(node);
	struct wlr_scene_surface *scene_surface =
		wlr_scene_surface_try_from_buffer(scene_buffer);
	if (scene_surface == NULL) {
		return NULL;
	}
	*surface = scene_surface->surface;
	struct wlr_surface *root =
		wlr_surface_get_root_surface(scene_surface->surface);
	if (root == NULL) {
		return NULL;
	}
	struct wlr_xdg_toplevel *xdg_toplevel =
		wlr_xdg_toplevel_try_from_wlr_surface(root);
	struct wlr_xwayland_surface *x11 =
		wlr_xwayland_surface_try_from_wlr_surface(root);
	if (xdg_toplevel == NULL && x11 == NULL) {
		return NULL;
	}
	struct wlr_scene_tree *tree = node->parent;
	while (tree != NULL && tree->node.data == NULL) {
		tree = tree->node.parent;
	}
	if (tree == NULL || tree->node.data == NULL) {
		return NULL;
	}
	struct jw_toplevel *toplevel = tree->node.data;
	if (toplevel->is_x11 && toplevel->x11_override) {
		return NULL;
	}
	return toplevel;
}

/* The toplevel whose compositor-drawn title bar is under (lx, ly), with the
 * bar-local coordinates; NULL when the pointer is not on a title bar. */
static struct jw_toplevel *titlebar_toplevel_at(struct jw_server *server,
		double lx, double ly, int *bar_x, int *bar_y) {
	double sx = 0.0, sy = 0.0;
	struct wlr_scene_node *node = wlr_scene_node_at(
		&server->scene->tree.node, lx, ly, &sx, &sy);
	if (node == NULL || node->type != WLR_SCENE_NODE_BUFFER) {
		return NULL;
	}
	struct wlr_scene_buffer *sb = wlr_scene_buffer_from_node(node);
	if (sb->node.data != &JW_TITLEBAR_MARKER) {
		return NULL;
	}
	struct wlr_scene_node *parent = sb->node.parent != NULL
		? &sb->node.parent->node : NULL;
	while (parent != NULL && (parent->data == NULL
			|| parent->data == &JW_TITLEBAR_MARKER)) {
		parent = parent->parent != NULL
			? &parent->parent->node : NULL;
	}
	if (parent == NULL || parent->data == NULL) {
		return NULL;
	}
	int nx = 0, ny = 0;
	if (!wlr_scene_node_coords(node, &nx, &ny)) {
		return NULL;
	}
	if (bar_x != NULL) {
		*bar_x = (int)lx - nx;
	}
	if (bar_y != NULL) {
		*bar_y = (int)ly - ny;
	}
	return parent->data;
}

static void titlebar_click(struct jw_server *server,
		struct jw_toplevel *toplevel, int bx, int by) {
	if (toplevel == NULL) {
		return;
	}
	jw_titlebar_button button = jw_titlebar_button_at(
		toplevel->titlebar_width, bx, by);
	if (toplevel->is_page_surface) {
		const char *action = NULL;
		switch (button) {
		case JW_TITLEBAR_BUTTON_CLOSE:
			action = "close";
			break;
		case JW_TITLEBAR_BUTTON_MINIMIZE:
			action = "minimize";
			break;
		case JW_TITLEBAR_BUTTON_FULLSCREEN:
			action = "fullscreen";
			break;
		default:
			break;
		}
		if (action != NULL) {
			jw_wm_page_action_add(&server->wm,
				toplevel->page_id, action);
		}
		return;
	}
	if (toplevel->xdg_toplevel == NULL && toplevel->x11_surface == NULL) {
		return;
	}
	switch (button) {
	case JW_TITLEBAR_BUTTON_CLOSE:
		if (toplevel->xdg_toplevel != NULL) {
			wlr_xdg_toplevel_send_close(toplevel->xdg_toplevel);
		} else if (toplevel->x11_surface != NULL) {
			wlr_xwayland_surface_close(toplevel->x11_surface);
		}
		return;
	case JW_TITLEBAR_BUTTON_MINIMIZE:
		if (jw_wm_set_minimized(&server->wm, toplevel->wm_id, true)) {
			jw_wm_layout(&server->wm);
			apply_wm(server);
			focus_focused_wm(server);
		}
		return;
	case JW_TITLEBAR_BUTTON_FULLSCREEN:
		if (jw_wm_toggle_fullscreen(&server->wm, toplevel->wm_id)) {
			jw_wm_layout(&server->wm);
			apply_wm(server);
		}
		return;
	default:
		break;
	}
	begin_interactive(toplevel, JW_CURSOR_MOVE, 0);
}

/* A press on a compositor title bar: focus its window and hit a control
 * button, or start a drag when allow_drag is set. */
static bool titlebar_press(struct jw_server *server, uint32_t button,
		bool allow_drag) {
	if (button != BTN_LEFT) {
		return false;
	}
	int bx = 0, by = 0;
	struct jw_toplevel *bar = titlebar_toplevel_at(server,
		server->cursor->x, server->cursor->y, &bx, &by);
	if (bar == NULL) {
		return false;
	}
	focus_toplevel(server, bar);
	bool on_button = jw_titlebar_button_at(bar->titlebar_width, bx, by)
			!= JW_TITLEBAR_BUTTON_NONE;
	if (on_button || (allow_drag && !bar->is_page_surface)) {
		titlebar_click(server, bar, bx, by);
	}
	return true;
}

/* Touch presses on a title bar focus its window, tap a control button, or
 * drag the window with the tracked touch id. */
static bool titlebar_touch_press(struct jw_server *server, double lx,
		double ly, int32_t touch_id) {
	if (server->touch_drag) {
		return false;
	}
	int bx = 0, by = 0;
	struct jw_toplevel *bar = titlebar_toplevel_at(server, lx, ly,
		&bx, &by);
	if (bar == NULL) {
		return false;
	}
	focus_toplevel(server, bar);
	if (jw_titlebar_button_at(bar->titlebar_width, bx, by)
			!= JW_TITLEBAR_BUTTON_NONE) {
		titlebar_click(server, bar, bx, by);
		return true;
	}
	if (bar->is_page_surface) {
		return true;
	}
	if ((bar->xdg_toplevel != NULL || bar->x11_surface != NULL)
			&& bar->scene_tree != NULL) {
		server->grabbed_toplevel = bar;
		server->cursor_mode = JW_CURSOR_MOVE;
		server->grab_x = lx - bar->scene_tree->node.x;
		server->grab_y = ly - bar->scene_tree->node.y;
		server->touch_drag = true;
		server->touch_drag_id = touch_id;
	}
	return true;
}

static void reset_cursor_mode(struct jw_server *server) {
	server->cursor_mode = JW_CURSOR_PASSTHROUGH;
	server->grabbed_toplevel = NULL;
	server->touch_drag = false;
	server->touch_drag_id = -1;
}

static void process_cursor_move_at(struct jw_server *server, double cx,
		double cy) {
	struct jw_toplevel *toplevel = server->grabbed_toplevel;
	if (toplevel == NULL) {
		return;
	}
	int x = (int)(cx - server->grab_x);
	int y = (int)(cy - server->grab_y);
	toplevel->animating = false;
	toplevel->anim_open = false;
	toplevel->disp_x = x;
	toplevel->disp_y = y;
	toplevel->has_disp = true;
	wlr_scene_node_set_position(&toplevel->scene_tree->node, x, y);
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win != NULL) {
		struct jw_rect rect = win->geometry;
		rect.x = x;
		rect.y = y;
		jw_wm_set_geometry(&server->wm, toplevel->wm_id, rect);
	}
}

static void process_cursor_move(struct jw_server *server) {
	process_cursor_move_at(server, server->cursor->x, server->cursor->y);
}

static void process_cursor_resize(struct jw_server *server) {
	struct jw_toplevel *toplevel = server->grabbed_toplevel;
	if (toplevel == NULL) {
		return;
	}
	double border_x = server->cursor->x - server->grab_x;
	double border_y = server->cursor->y - server->grab_y;
	int new_left = server->grab_geobox.x;
	int new_right = server->grab_geobox.x + server->grab_geobox.width;
	int new_top = server->grab_geobox.y;
	int new_bottom = server->grab_geobox.y + server->grab_geobox.height;

	if (server->resize_edges & WLR_EDGE_TOP) {
		new_top = (int)border_y;
		if (new_top >= new_bottom) {
			new_top = new_bottom - 1;
		}
	} else if (server->resize_edges & WLR_EDGE_BOTTOM) {
		new_bottom = (int)border_y;
		if (new_bottom <= new_top) {
			new_bottom = new_top + 1;
		}
	}
	if (server->resize_edges & WLR_EDGE_LEFT) {
		new_left = (int)border_x;
		if (new_left >= new_right) {
			new_left = new_right - 1;
		}
	} else if (server->resize_edges & WLR_EDGE_RIGHT) {
		new_right = (int)border_x;
		if (new_right <= new_left) {
			new_right = new_left + 1;
		}
	}

	struct wlr_box geo_box_storage = {0};
	struct wlr_box *geo_box = NULL;
	if (toplevel->xdg_toplevel != NULL) {
		geo_box = &toplevel->xdg_toplevel->base->geometry;
	} else {
		geo_box_storage = (struct wlr_box){0, 0,
			toplevel->last_width, toplevel->last_height};
		geo_box = &geo_box_storage;
	}
	int scene_x = new_left - geo_box->x;
	int scene_y = new_top - geo_box->y;
	toplevel->animating = false;
	toplevel->anim_open = false;
	toplevel->disp_x = scene_x;
	toplevel->disp_y = scene_y;
	toplevel->has_disp = true;
	wlr_scene_node_set_position(&toplevel->scene_tree->node,
		scene_x, scene_y);
	int new_width = new_right - new_left;
	int new_height = new_bottom - new_top;
	toplevel->last_width = new_width;
	toplevel->last_height = new_height;
	wlr_xdg_toplevel_set_size(toplevel->xdg_toplevel,
		new_width, new_height);
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win != NULL) {
		jw_wm_set_geometry(&server->wm, toplevel->wm_id,
			(struct jw_rect){new_left, new_top, new_width, new_height});
	}
	refresh_frames(server);
}

#define JW_RESIZE_BORDER 6

static uint32_t wlr_resize_edges(uint32_t edges) {
	uint32_t out = 0;
	if (edges & JW_EDGE_TOP) {
		out |= WLR_EDGE_TOP;
	}
	if (edges & JW_EDGE_BOTTOM) {
		out |= WLR_EDGE_BOTTOM;
	}
	if (edges & JW_EDGE_LEFT) {
		out |= WLR_EDGE_LEFT;
	}
	if (edges & JW_EDGE_RIGHT) {
		out |= WLR_EDGE_RIGHT;
	}
	return out;
}

static const char *resize_cursor_name(uint32_t edges) {
	switch (edges) {
	case JW_EDGE_TOP:
		return "n-resize";
	case JW_EDGE_BOTTOM:
		return "s-resize";
	case JW_EDGE_LEFT:
		return "w-resize";
	case JW_EDGE_RIGHT:
		return "e-resize";
	case JW_EDGE_TOP | JW_EDGE_LEFT:
		return "nw-resize";
	case JW_EDGE_TOP | JW_EDGE_RIGHT:
		return "ne-resize";
	case JW_EDGE_BOTTOM | JW_EDGE_LEFT:
		return "sw-resize";
	case JW_EDGE_BOTTOM | JW_EDGE_RIGHT:
		return "se-resize";
	default:
		return "default";
	}
}

static void process_cursor_motion(struct jw_server *server, uint32_t time) {
	if (server->locked) {
		double sx, sy;
		struct wlr_surface *surface = lock_surface_at(server,
			server->cursor->x, server->cursor->y, &sx, &sy);
		if (surface == NULL) {
			wlr_cursor_set_xcursor(server->cursor,
				server->cursor_mgr, "default");
			wlr_seat_pointer_clear_focus(server->seat);
			return;
		}
		wlr_seat_pointer_notify_enter(server->seat, surface, sx, sy);
		wlr_seat_pointer_notify_motion(server->seat, time, sx, sy);
		return;
	}
	if (server->cursor_mode == JW_CURSOR_MOVE) {
		process_cursor_move(server);
		return;
	}
	if (server->cursor_mode == JW_CURSOR_RESIZE) {
		process_cursor_resize(server);
		return;
	}
	double sx, sy;
	struct wlr_seat *seat = server->seat;
	struct wlr_surface *surface = NULL;
	struct jw_toplevel *toplevel = toplevel_at(server,
		server->cursor->x, server->cursor->y, &surface, &sx, &sy);
	(void)toplevel;
	if (surface == NULL) {
		const char *cursor_name = "default";
		uint32_t edge_flags = JW_EDGE_NONE;
		if (jw_wm_resize_at(&server->wm, (int)server->cursor->x,
				(int)server->cursor->y, JW_RESIZE_BORDER,
				&edge_flags) != NULL) {
			cursor_name = resize_cursor_name(edge_flags);
		} else {
			int bx = 0, by = 0;
			struct jw_toplevel *bar = titlebar_toplevel_at(server,
				server->cursor->x, server->cursor->y, &bx, &by);
			if (bar != NULL && jw_titlebar_button_at(bar->titlebar_width,
					bx, by) != JW_TITLEBAR_BUTTON_NONE) {
				cursor_name = "pointer";
			}
		}
		wlr_cursor_set_xcursor(server->cursor, server->cursor_mgr,
			cursor_name);
		wlr_seat_pointer_clear_focus(seat);
		return;
	}
	wlr_seat_pointer_notify_enter(seat, surface, sx, sy);
	wlr_seat_pointer_notify_motion(seat, time, sx, sy);
}

static void server_cursor_motion(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_motion);
	struct wlr_pointer_motion_event *event = data;
	notify_activity(server);
	wlr_cursor_move(server->cursor, &event->pointer->base,
		event->delta_x, event->delta_y);
	process_cursor_motion(server, event->time_msec);
}

static void server_cursor_motion_absolute(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_motion_absolute);
	struct wlr_pointer_motion_absolute_event *event = data;
	notify_activity(server);
	wlr_cursor_warp_absolute(server->cursor, &event->pointer->base,
		event->x, event->y);
	process_cursor_motion(server, event->time_msec);
}

static void server_cursor_button(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_button);
	struct wlr_pointer_button_event *event = data;
	notify_activity(server);
	wlr_seat_pointer_notify_button(server->seat, event->time_msec,
		event->button, event->state);
	if (server->locked) {
		if (event->state == WL_POINTER_BUTTON_STATE_PRESSED) {
			double sx, sy;
			struct wlr_surface *surface = lock_surface_at(server,
				server->cursor->x, server->cursor->y, &sx, &sy);
			if (surface != NULL) {
				focus_lock_surface(server, surface);
			}
		}
		return;
	}
	if (event->state == WL_POINTER_BUTTON_STATE_RELEASED) {
		reset_cursor_mode(server);
		return;
	}
	if (titlebar_press(server, event->button, true)) {
		return;
	}
	uint32_t edge_flags = JW_EDGE_NONE;
	jw_window *edge_win = jw_wm_resize_at(&server->wm,
		(int)server->cursor->x, (int)server->cursor->y,
		JW_RESIZE_BORDER, &edge_flags);
	if (edge_win != NULL) {
		struct jw_toplevel *edge_toplevel = toplevel_by_wm(server,
			edge_win->id);
		if (edge_toplevel != NULL && edge_toplevel->scene_tree != NULL) {
			focus_toplevel(server, edge_toplevel);
			begin_interactive(edge_toplevel, JW_CURSOR_RESIZE,
				wlr_resize_edges(edge_flags));
			return;
		}
	}
	double sx, sy;
	struct wlr_surface *surface = NULL;
	struct jw_toplevel *toplevel = toplevel_at(server,
		server->cursor->x, server->cursor->y, &surface, &sx, &sy);
	if (toplevel != NULL) {
		focus_toplevel(server, toplevel);
	} else if (surface != NULL) {
		struct wlr_surface *root = wlr_surface_get_root_surface(surface);
		struct wlr_layer_surface_v1 *layer = root != NULL
			? wlr_layer_surface_v1_try_from_wlr_surface(root) : NULL;
		if (layer != NULL && layer->data != NULL
				&& layer->current.keyboard_interactive
					!= ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) {
			focus_layer(server, layer->data);
		}
	}
}

static void server_cursor_touch_down(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_touch_down);
	struct wlr_touch_down_event *event = data;
	notify_activity(server);
	double lx = 0.0, ly = 0.0;
	wlr_cursor_absolute_to_layout_coords(server->cursor,
		&event->touch->base, event->x, event->y, &lx, &ly);
	if (server->locked) {
		double sx = 0.0, sy = 0.0;
		struct wlr_surface *surface = lock_surface_at(server, lx, ly,
			&sx, &sy);
		if (surface != NULL) {
			focus_lock_surface(server, surface);
			wlr_seat_touch_notify_down(server->seat, surface,
				event->time_msec, event->touch_id, sx, sy);
		}
		return;
	}
	if (titlebar_touch_press(server, lx, ly, event->touch_id)) {
		return;
	}
	double sx = 0.0, sy = 0.0;
	struct wlr_surface *surface = NULL;
	struct jw_toplevel *toplevel = toplevel_at(server, lx, ly, &surface,
		&sx, &sy);
	if (toplevel == NULL || surface == NULL) {
		return;
	}
	focus_toplevel(server, toplevel);
	wlr_seat_touch_notify_down(server->seat, surface, event->time_msec,
		event->touch_id, sx, sy);
}

static void server_cursor_touch_motion(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_touch_motion);
	struct wlr_touch_motion_event *event = data;
	notify_activity(server);
	double lx = 0.0, ly = 0.0;
	wlr_cursor_absolute_to_layout_coords(server->cursor,
		&event->touch->base, event->x, event->y, &lx, &ly);
	if (!server->locked && server->touch_drag
			&& event->touch_id == server->touch_drag_id) {
		process_cursor_move_at(server, lx, ly);
		return;
	}
	struct wlr_seat *seat = server->seat;
	struct wlr_touch_point *point = wlr_seat_touch_get_point(seat,
		event->touch_id);
	if (point == NULL) {
		return;
	}
	double sx = 0.0, sy = 0.0;
	struct wlr_surface *surface = NULL;
	if (server->locked) {
		surface = lock_surface_at(server, lx, ly, &sx, &sy);
	} else {
		toplevel_at(server, lx, ly, &surface, &sx, &sy);
	}
	if (surface != NULL && surface == point->surface) {
		wlr_seat_touch_notify_motion(seat, event->time_msec,
			event->touch_id, sx, sy);
	}
}

static void server_cursor_touch_up(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_touch_up);
	struct wlr_touch_up_event *event = data;
	notify_activity(server);
	if (server->touch_drag && event->touch_id == server->touch_drag_id) {
		reset_cursor_mode(server);
	}
	wlr_seat_touch_notify_up(server->seat, event->time_msec,
		event->touch_id);
}

static void server_cursor_touch_cancel(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_touch_cancel);
	struct wlr_touch_cancel_event *event = data;
	notify_activity(server);
	if (server->touch_drag && event->touch_id == server->touch_drag_id) {
		reset_cursor_mode(server);
	}
	wlr_seat_touch_notify_up(server->seat, event->time_msec,
		event->touch_id);
}

static void server_cursor_touch_frame(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_touch_frame);
	(void)data;
	wlr_seat_touch_notify_frame(server->seat);
}

static void tablet_pad_surface_destroy(struct wl_listener *listener,
		void *data);

static void tablet_pad_set_focus(struct jw_tablet_pad *pad,
		struct wlr_surface *surface) {
	if (pad == NULL || surface == pad->current_surface) {
		return;
	}
	if (pad->current_surface != NULL) {
		if (pad->v2 != NULL) {
			wlr_tablet_v2_tablet_pad_notify_leave(pad->v2,
				pad->current_surface);
		}
		wl_list_remove(&pad->surface_destroy.link);
		wl_list_init(&pad->surface_destroy.link);
		pad->current_surface = NULL;
	}
	if (surface == NULL || pad->tablet == NULL
			|| pad->tablet->v2 == NULL) {
		return;
	}
	if (!wlr_surface_accepts_tablet_v2(surface, pad->tablet->v2)) {
		return;
	}
	if (pad->v2 != NULL) {
		wlr_tablet_v2_tablet_pad_notify_enter(pad->v2,
			pad->tablet->v2, surface);
	}
	pad->current_surface = surface;
	pad->surface_destroy.notify = tablet_pad_surface_destroy;
	wl_signal_add(&surface->events.destroy, &pad->surface_destroy);
}

static void tablet_pad_surface_destroy(struct wl_listener *listener,
		void *data) {
	struct jw_tablet_pad *pad =
		wl_container_of(listener, pad, surface_destroy);
	(void)data;
	wl_list_remove(&pad->surface_destroy.link);
	wl_list_init(&pad->surface_destroy.link);
	pad->current_surface = NULL;
}

static void tablet_pads_set_focus(struct jw_server *server,
		struct wlr_surface *surface) {
	struct jw_tablet_pad *pad;
	wl_list_for_each(pad, &server->tablet_pads, link) {
		tablet_pad_set_focus(pad, surface);
	}
}

static void tablet_pad_set_tablet(struct jw_tablet_pad *pad,
		struct jw_tablet *tablet) {
	if (pad == NULL || pad->tablet == tablet) {
		return;
	}
	tablet_pad_set_focus(pad, NULL);
	pad->tablet = tablet;
	if (tablet != NULL && pad->wlr_pad != NULL
			&& tablet->wlr_tablet != NULL) {
		wlr_log(WLR_DEBUG, "tablet pad %s attached to %s",
			pad->wlr_pad->base.name != NULL
				? pad->wlr_pad->base.name : "?",
			tablet->wlr_tablet->base.name != NULL
				? tablet->wlr_tablet->base.name : "?");
	}
}

static void tablet_pad_button(struct wl_listener *listener, void *data) {
	struct jw_tablet_pad *pad =
		wl_container_of(listener, pad, button);
	struct wlr_tablet_pad_button_event *event = data;
	notify_activity(pad->server);
	if (pad->v2 == NULL || pad->current_surface == NULL) {
		return;
	}
	wlr_tablet_v2_tablet_pad_notify_mode(pad->v2, event->group,
		event->mode, event->time_msec);
	wlr_tablet_v2_tablet_pad_notify_button(pad->v2, event->button,
		event->time_msec,
		(enum zwp_tablet_pad_v2_button_state)event->state);
}

static void tablet_pad_ring(struct wl_listener *listener, void *data) {
	struct jw_tablet_pad *pad = wl_container_of(listener, pad, ring);
	struct wlr_tablet_pad_ring_event *event = data;
	notify_activity(pad->server);
	if (pad->v2 == NULL || pad->current_surface == NULL) {
		return;
	}
	wlr_tablet_v2_tablet_pad_notify_ring(pad->v2, event->ring,
		event->position,
		event->source == WLR_TABLET_PAD_RING_SOURCE_FINGER,
		event->time_msec);
}

static void tablet_pad_strip(struct wl_listener *listener, void *data) {
	struct jw_tablet_pad *pad = wl_container_of(listener, pad, strip);
	struct wlr_tablet_pad_strip_event *event = data;
	notify_activity(pad->server);
	if (pad->v2 == NULL || pad->current_surface == NULL) {
		return;
	}
	wlr_tablet_v2_tablet_pad_notify_strip(pad->v2, event->strip,
		event->position,
		event->source == WLR_TABLET_PAD_STRIP_SOURCE_FINGER,
		event->time_msec);
}

static void tablet_pad_attach_tablet(struct wl_listener *listener,
		void *data) {
	struct jw_tablet_pad *pad =
		wl_container_of(listener, pad, attach_tablet);
	struct wlr_tablet_tool *wlr_tool = data;
	struct jw_tablet_tool *tool = wlr_tool != NULL
		? wlr_tool->data : NULL;
	if (tool != NULL && tool->tablet != NULL) {
		tablet_pad_set_tablet(pad, tool->tablet);
	}
}

static void server_tablet_pad_destroy(struct wl_listener *listener,
		void *data) {
	struct jw_tablet_pad *pad =
		wl_container_of(listener, pad, destroy);
	(void)data;
	tablet_pad_set_focus(pad, NULL);
	wl_list_remove(&pad->destroy.link);
	wl_list_remove(&pad->attach_tablet.link);
	wl_list_remove(&pad->button.link);
	wl_list_remove(&pad->ring.link);
	wl_list_remove(&pad->strip.link);
	wl_list_remove(&pad->link);
	if (pad->wlr_pad != NULL) {
		pad->wlr_pad->data = NULL;
	}
	free(pad);
}

static struct libinput_device_group *input_device_group(
		struct wlr_input_device *device) {
	if (device == NULL || !wlr_input_device_is_libinput(device)) {
		return NULL;
	}
	struct libinput_device *handle = wlr_libinput_get_device_handle(device);
	return handle != NULL ? libinput_device_get_device_group(handle) : NULL;
}

static void tablet_pair_devices(struct jw_server *server) {
	struct jw_tablet *tablet;
	wl_list_for_each(tablet, &server->tablets, link) {
		if (tablet->wlr_tablet == NULL) {
			continue;
		}
		struct libinput_device_group *group =
			input_device_group(&tablet->wlr_tablet->base);
		if (group == NULL) {
			continue;
		}
		struct jw_tablet_pad *pad;
		wl_list_for_each(pad, &server->tablet_pads, link) {
			if (pad->tablet != NULL || pad->wlr_pad == NULL) {
				continue;
			}
			struct libinput_device_group *pad_group =
				input_device_group(&pad->wlr_pad->base);
			if (pad_group != NULL && pad_group == group) {
				tablet_pad_set_tablet(pad, tablet);
			}
		}
	}
}

static void server_new_tablet_pad(struct jw_server *server,
		struct wlr_input_device *device) {
	if (server->tablet_v2 == NULL) {
		return;
	}
	struct wlr_tablet_pad *wlr_pad =
		wlr_tablet_pad_from_input_device(device);
	if (wlr_pad == NULL) {
		return;
	}
	struct jw_tablet_pad *pad = calloc(1, sizeof(*pad));
	if (pad == NULL) {
		return;
	}
	pad->server = server;
	pad->wlr_pad = wlr_pad;
	wl_list_init(&pad->surface_destroy.link);
	/* Add our destroy listener before the v2 pad so it runs first. */
	pad->destroy.notify = server_tablet_pad_destroy;
	wl_signal_add(&device->events.destroy, &pad->destroy);
	pad->attach_tablet.notify = tablet_pad_attach_tablet;
	wl_signal_add(&wlr_pad->events.attach_tablet, &pad->attach_tablet);
	pad->button.notify = tablet_pad_button;
	wl_signal_add(&wlr_pad->events.button, &pad->button);
	pad->ring.notify = tablet_pad_ring;
	wl_signal_add(&wlr_pad->events.ring, &pad->ring);
	pad->strip.notify = tablet_pad_strip;
	wl_signal_add(&wlr_pad->events.strip, &pad->strip);
	pad->v2 = wlr_tablet_pad_create(server->tablet_v2, server->seat,
		device);
	wl_list_insert(&server->tablet_pads, &pad->link);
	wlr_pad->data = pad;
	tablet_pair_devices(server);
	wlr_log(WLR_INFO, "tablet pad %s ready",
		device->name != NULL ? device->name : "?");
}

static void server_tablet_destroy(struct wl_listener *listener,
		void *data) {
	struct jw_tablet *tablet =
		wl_container_of(listener, tablet, destroy);
	(void)data;
	struct jw_tablet_pad *pad;
	wl_list_for_each(pad, &tablet->server->tablet_pads, link) {
		if (pad->tablet == tablet) {
			tablet_pad_set_tablet(pad, NULL);
		}
	}
	struct jw_tablet_tool *tool;
	wl_list_for_each(tool, &tablet->server->tablet_tools, link) {
		if (tool->tablet == tablet) {
			tool->tablet = NULL;
		}
	}
	wl_list_remove(&tablet->destroy.link);
	wl_list_remove(&tablet->link);
	if (tablet->wlr_tablet != NULL) {
		tablet->wlr_tablet->data = NULL;
	}
	free(tablet);
}

static void server_new_tablet(struct jw_server *server,
		struct wlr_input_device *device) {
	if (server->tablet_v2 == NULL) {
		return;
	}
	struct wlr_tablet *wlr_tablet = wlr_tablet_from_input_device(device);
	if (wlr_tablet == NULL) {
		return;
	}
	struct jw_tablet *tablet = calloc(1, sizeof(*tablet));
	if (tablet == NULL) {
		return;
	}
	tablet->server = server;
	tablet->wlr_tablet = wlr_tablet;
	/* Add our destroy listener before the v2 tablet so it runs first. */
	tablet->destroy.notify = server_tablet_destroy;
	wl_signal_add(&device->events.destroy, &tablet->destroy);
	tablet->v2 = wlr_tablet_create(server->tablet_v2, server->seat,
		device);
	wl_list_insert(&server->tablets, &tablet->link);
	wlr_tablet->data = tablet;
	tablet_pair_devices(server);
	wlr_log(WLR_INFO, "tablet %s ready",
		device->name != NULL ? device->name : "?");
}

static void tablet_tool_destroy(struct wl_listener *listener, void *data) {
	struct jw_tablet_tool *tool =
		wl_container_of(listener, tool, destroy);
	(void)data;
	wl_list_remove(&tool->destroy.link);
	wl_list_remove(&tool->set_cursor.link);
	wl_list_remove(&tool->link);
	if (tool->wlr_tool != NULL && tool->wlr_tool->data == tool) {
		tool->wlr_tool->data = NULL;
	}
	free(tool);
}

static void tablet_tool_set_cursor(struct wl_listener *listener,
		void *data) {
	struct jw_tablet_tool *tool =
		wl_container_of(listener, tool, set_cursor);
	struct wlr_tablet_v2_event_cursor *event = data;
	if (tool->v2 == NULL || event == NULL || event->seat_client == NULL) {
		return;
	}
	struct wlr_surface *focused = tool->v2->focused_surface;
	if (focused == NULL || focused->resource == NULL) {
		return;
	}
	struct wl_client *client = wl_resource_get_client(focused->resource);
	if (client != event->seat_client->client) {
		return;
	}
	if (event->surface == NULL) {
		wlr_cursor_set_xcursor(tool->server->cursor,
			tool->server->cursor_mgr, "default");
		return;
	}
	wlr_cursor_set_surface(tool->server->cursor, event->surface,
		event->hotspot_x, event->hotspot_y);
}

static struct jw_tablet_tool *tablet_tool_get(struct jw_server *server,
		struct wlr_tablet *wlr_tablet, struct wlr_tablet_tool *wlr_tool) {
	if (server == NULL || wlr_tool == NULL) {
		return NULL;
	}
	if (wlr_tool->data != NULL) {
		return wlr_tool->data;
	}
	if (server->tablet_v2 == NULL || wlr_tablet == NULL || wlr_tablet->data == NULL) {
		return NULL;
	}
	struct jw_tablet *tablet = wlr_tablet->data;
	struct jw_tablet_tool *tool = calloc(1, sizeof(*tool));
	if (tool == NULL) {
		return NULL;
	}
	tool->server = server;
	tool->tablet = tablet;
	tool->wlr_tool = wlr_tool;
	/* Add our destroy listener before the v2 tool so it runs first. */
	tool->destroy.notify = tablet_tool_destroy;
	wl_signal_add(&wlr_tool->events.destroy, &tool->destroy);
	wl_list_insert(&server->tablet_tools, &tool->link);
	tool->v2 = wlr_tablet_tool_create(server->tablet_v2, server->seat,
		wlr_tool);
	if (tool->v2 == NULL) {
		wl_list_remove(&tool->destroy.link);
		wl_list_remove(&tool->link);
		free(tool);
		return NULL;
	}
	wlr_tool->data = tool;
	tool->set_cursor.notify = tablet_tool_set_cursor;
	wl_signal_add(&tool->v2->events.set_cursor, &tool->set_cursor);
	return tool;
}

static bool tablet_surface_accepts(struct jw_tablet_tool *tool,
		struct wlr_surface *surface) {
	if (tool == NULL || tool->tablet == NULL || tool->tablet->v2 == NULL
			|| surface == NULL) {
		return false;
	}
	return wlr_surface_accepts_tablet_v2(surface, tool->tablet->v2);
}

static void tablet_tool_send_motion(struct jw_server *server,
		struct jw_tablet_tool *tool, uint32_t time_msec) {
	if (tool == NULL || tool->v2 == NULL || tool->tablet == NULL
			|| tool->tablet->v2 == NULL || server->locked) {
		process_cursor_motion(server, time_msec);
		return;
	}
	struct wlr_surface *surface = NULL;
	double sx = 0.0, sy = 0.0;
	toplevel_at(server, server->cursor->x, server->cursor->y, &surface,
		&sx, &sy);
	if (surface != NULL
			&& (wlr_surface_accepts_tablet_v2(surface, tool->tablet->v2)
				|| wlr_tablet_tool_v2_has_implicit_grab(tool->v2))) {
		wlr_tablet_v2_tablet_tool_notify_proximity_in(tool->v2,
			tool->tablet->v2, surface);
		wlr_tablet_v2_tablet_tool_notify_motion(tool->v2, sx, sy);
		tablet_pads_set_focus(server, surface);
		return;
	}
	wlr_tablet_v2_tablet_tool_notify_proximity_out(tool->v2);
	process_cursor_motion(server, time_msec);
}

static void server_cursor_tablet_axis(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_tablet_axis);
	struct wlr_tablet_tool_axis_event *event = data;
	notify_activity(server);
	if (event->updated_axes & (WLR_TABLET_TOOL_AXIS_X
			| WLR_TABLET_TOOL_AXIS_Y)) {
		wlr_cursor_warp_absolute(server->cursor,
			&event->tablet->base, event->x, event->y);
	}
	struct jw_tablet_tool *tool = tablet_tool_get(server, event->tablet,
		event->tool);
	tablet_tool_send_motion(server, tool, event->time_msec);
	if (tool == NULL || tool->v2 == NULL) {
		return;
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_PRESSURE) {
		wlr_tablet_v2_tablet_tool_notify_pressure(tool->v2,
			event->pressure);
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_DISTANCE) {
		wlr_tablet_v2_tablet_tool_notify_distance(tool->v2,
			event->distance);
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_TILT_X) {
		tool->tilt_x = event->tilt_x;
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_TILT_Y) {
		tool->tilt_y = event->tilt_y;
	}
	if (event->updated_axes & (WLR_TABLET_TOOL_AXIS_TILT_X
			| WLR_TABLET_TOOL_AXIS_TILT_Y)) {
		wlr_tablet_v2_tablet_tool_notify_tilt(tool->v2,
			tool->tilt_x, tool->tilt_y);
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_ROTATION) {
		wlr_tablet_v2_tablet_tool_notify_rotation(tool->v2,
			event->rotation);
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_SLIDER) {
		wlr_tablet_v2_tablet_tool_notify_slider(tool->v2,
			event->slider);
	}
	if (event->updated_axes & WLR_TABLET_TOOL_AXIS_WHEEL) {
		wlr_tablet_v2_tablet_tool_notify_wheel(tool->v2,
			event->wheel_delta, 0);
	}
}

static void server_cursor_tablet_proximity(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_tablet_proximity);
	struct wlr_tablet_tool_proximity_event *event = data;
	notify_activity(server);
	struct jw_tablet_tool *tool = tablet_tool_get(server, event->tablet,
		event->tool);
	wlr_cursor_warp_absolute(server->cursor, &event->tablet->base,
		event->x, event->y);
	if (event->state == WLR_TABLET_TOOL_PROXIMITY_OUT) {
		if (tool != NULL && tool->v2 != NULL) {
			wlr_tablet_v2_tablet_tool_notify_proximity_out(tool->v2);
			tool->down = false;
		}
		server->tablet_pointer_down = false;
		reset_cursor_mode(server);
		wlr_cursor_set_xcursor(server->cursor, server->cursor_mgr,
			"default");
		if (server->seat != NULL) {
			wlr_seat_pointer_clear_focus(server->seat);
		}
		return;
	}
	tablet_tool_send_motion(server, tool, event->time_msec);
}

static void server_cursor_tablet_tip(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_tablet_tip);
	struct wlr_tablet_tool_tip_event *event = data;
	notify_activity(server);
	wlr_cursor_warp_absolute(server->cursor, &event->tablet->base,
		event->x, event->y);
	struct jw_tablet_tool *tool = tablet_tool_get(server, event->tablet,
		event->tool);
	uint32_t state = event->state == WLR_TABLET_TOOL_TIP_DOWN
		? WL_POINTER_BUTTON_STATE_PRESSED
		: WL_POINTER_BUTTON_STATE_RELEASED;
	if (server->locked) {
		double sx = 0.0, sy = 0.0;
		struct wlr_surface *surface = lock_surface_at(server,
			server->cursor->x, server->cursor->y, &sx, &sy);
		if (surface != NULL) {
			focus_lock_surface(server, surface);
			wlr_seat_pointer_notify_enter(server->seat, surface,
				sx, sy);
			wlr_seat_pointer_notify_motion(server->seat,
				event->time_msec, sx, sy);
			wlr_seat_pointer_notify_button(server->seat,
				event->time_msec, BTN_LEFT, state);
		}
		return;
	}
	if (event->state == WLR_TABLET_TOOL_TIP_DOWN) {
		if (titlebar_press(server, BTN_LEFT, true)) {
			return;
		}
		double sx = 0.0, sy = 0.0;
		struct wlr_surface *surface = NULL;
		struct jw_toplevel *toplevel = toplevel_at(server,
			server->cursor->x, server->cursor->y, &surface, &sx, &sy);
		if (tablet_surface_accepts(tool, surface)) {
			if (toplevel != NULL) {
				focus_toplevel(server, toplevel);
			}
			wlr_tablet_v2_tablet_tool_notify_proximity_in(tool->v2,
				tool->tablet->v2, surface);
			wlr_tablet_v2_tablet_tool_notify_motion(tool->v2,
				sx, sy);
			wlr_tablet_v2_tablet_tool_notify_down(tool->v2);
			wlr_tablet_tool_v2_start_implicit_grab(tool->v2);
			tool->down = true;
			tablet_pads_set_focus(server, surface);
			return;
		}
		process_cursor_motion(server, event->time_msec);
		if (toplevel != NULL) {
			focus_toplevel(server, toplevel);
		}
		if (surface != NULL) {
			wlr_seat_pointer_notify_button(server->seat,
				event->time_msec, BTN_LEFT, state);
			server->tablet_pointer_down = true;
		}
		return;
	}
	if (tool != NULL && tool->down) {
		wlr_tablet_v2_tablet_tool_notify_up(tool->v2);
		tool->down = false;
		reset_cursor_mode(server);
		return;
	}
	if (server->tablet_pointer_down) {
		wlr_seat_pointer_notify_button(server->seat, event->time_msec,
			BTN_LEFT, state);
		server->tablet_pointer_down = false;
	}
	reset_cursor_mode(server);
}

static void server_cursor_tablet_button(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_tablet_button);
	struct wlr_tablet_tool_button_event *event = data;
	notify_activity(server);
	struct jw_tablet_tool *tool = tablet_tool_get(server, event->tablet,
		event->tool);
	if (tool != NULL && tool->v2 != NULL) {
		double sx = 0.0, sy = 0.0;
		struct wlr_surface *surface = NULL;
		toplevel_at(server, server->cursor->x, server->cursor->y,
			&surface, &sx, &sy);
		if (tablet_surface_accepts(tool, surface)
				|| wlr_tablet_tool_v2_has_implicit_grab(tool->v2)) {
			wlr_tablet_v2_tablet_tool_notify_button(tool->v2,
				event->button,
				(enum zwp_tablet_pad_v2_button_state)event->state);
			return;
		}
	}
	wlr_seat_pointer_notify_button(server->seat, event->time_msec,
		event->button,
		event->state == WLR_BUTTON_PRESSED
			? WL_POINTER_BUTTON_STATE_PRESSED
			: WL_POINTER_BUTTON_STATE_RELEASED);
}

static void server_cursor_axis(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_axis);
	struct wlr_pointer_axis_event *event = data;
	notify_activity(server);
	wlr_seat_pointer_notify_axis(server->seat, event->time_msec,
		event->orientation, event->delta, event->delta_discrete,
		event->source, event->relative_direction);
}

static void server_cursor_frame(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, cursor_frame);
	wlr_seat_pointer_notify_frame(server->seat);
}

static void output_frame(struct wl_listener *listener, void *data) {
	struct jw_output *output = wl_container_of(listener, output, frame);
	struct jw_server *server = output->server;
	struct wlr_scene_output *scene_output = wlr_scene_get_scene_output(
		server->scene, output->wlr_output);
	if (scene_output == NULL) {
		return;
	}
	wlr_scene_output_commit(scene_output, NULL);
	if (server->locked && server->session_lock != NULL
			&& !server->session_lock->locked_sent
			&& lock_surfaces_ready(server)) {
		output->lock_frame_done = true;
		maybe_send_locked(server);
	}
	struct timespec now;
	clock_gettime(CLOCK_MONOTONIC, &now);
	wlr_scene_output_send_frame_done(scene_output, &now);
}

static void output_request_state(struct wl_listener *listener, void *data) {
	struct jw_output *output =
		wl_container_of(listener, output, request_state);
	struct jw_server *server = output->server;
	const struct wlr_output_event_request_state *event = data;
	if (!wlr_output_commit_state(output->wlr_output, event->state)) {
		return;
	}
	if (server->shutting_down) {
		return;
	}
	if (output->wlr_output->enabled) {
		if (output->layout_output == NULL) {
			struct jw_output_config cfg;
			bool have_cfg = jw_config_for_output(
				output->wlr_output->name, &cfg);
			output_attach_layout_scene(server, output, &cfg,
				have_cfg);
		}
	} else if (output->layout_output != NULL) {
		output_detach_layout_scene(server, output);
	}
	output_relayout(server);
}

static void output_destroy(struct wl_listener *listener, void *data) {
	struct jw_output *output =
		wl_container_of(listener, output, destroy);
	struct jw_server *server = output->server;
	wl_list_remove(&output->frame.link);
	wl_list_remove(&output->request_state.link);
	wl_list_remove(&output->destroy.link);
	wl_list_remove(&output->link);
	if (!server->shutting_down) {
		if (output->scene_output != NULL) {
			wlr_scene_output_destroy(output->scene_output);
			output->scene_output = NULL;
		}
		if (output->layout_output != NULL) {
			wlr_output_layout_remove(server->output_layout,
				output->wlr_output);
			output->layout_output = NULL;
		}
	}
	free(output);
	if (!server->shutting_down) {
		arrange_layers(server);
		lock_update_backdrop(server);
		background_update_layout(server);
	}
}

static void server_new_output(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_output);
	struct wlr_output *wlr_output = data;
	wlr_output_init_render(wlr_output, server->allocator, server->renderer);

	struct wlr_output_state state;
	wlr_output_state_init(&state);
	struct jw_output_config cfg;
	bool have_cfg = jw_config_for_output(wlr_output->name, &cfg);
	bool enabled = !(have_cfg && cfg.has_enabled && !cfg.enabled);
	wlr_output_state_set_enabled(&state, enabled);
	bool custom = false;
	struct wlr_output_mode *mode = NULL;
	if (have_cfg && cfg.has_mode) {
		struct wlr_output_mode *candidate;
		wl_list_for_each(candidate, &wlr_output->modes, link) {
			if (candidate->width == cfg.width
					&& candidate->height == cfg.height) {
				mode = candidate;
				break;
			}
		}
		if (mode == NULL) {
			wlr_log(WLR_INFO,
				"output %s: using custom configured mode %dx%d",
				wlr_output->name, cfg.width, cfg.height);
			wlr_output_state_set_custom_mode(&state, cfg.width,
				cfg.height, 0);
			custom = true;
		}
	}
	if (!custom) {
		if (mode == NULL) {
			mode = wlr_output_preferred_mode(wlr_output);
		}
		if (mode != NULL) {
			wlr_output_state_set_mode(&state, mode);
		}
	}
	if (have_cfg && cfg.has_scale) {
		wlr_output_state_set_scale(&state, cfg.scale);
	}
	if (have_cfg && cfg.has_transform) {
		wlr_output_state_set_transform(&state,
			output_transform_from_config(cfg.transform));
	}
	if (!wlr_output_commit_state(wlr_output, &state)) {
		wlr_log(WLR_ERROR, "could not %s output %s",
			enabled ? "enable" : "configure", wlr_output->name);
	}
	wlr_output_state_finish(&state);

	struct jw_output *output = calloc(1, sizeof(*output));
	output->wlr_output = wlr_output;
	output->server = server;
	output->frame.notify = output_frame;
	wl_signal_add(&wlr_output->events.frame, &output->frame);
	output->request_state.notify = output_request_state;
	wl_signal_add(&wlr_output->events.request_state,
		&output->request_state);
	output->destroy.notify = output_destroy;
	wl_signal_add(&wlr_output->events.destroy, &output->destroy);
	wl_list_insert(&server->outputs, &output->link);

	if (have_cfg && cfg.has_scale) {
		wlr_log(WLR_INFO, "output %s scale %.2f", wlr_output->name,
			cfg.scale);
	}
	if (have_cfg && cfg.has_transform) {
		wlr_log(WLR_INFO, "output %s transform %s", wlr_output->name,
			jw_output_transform_name(cfg.transform));
	}
	if (enabled) {
		if (!output_attach_layout_scene(server, output, &cfg,
				have_cfg)) {
			wlr_log(WLR_ERROR, "could not place output %s",
				wlr_output->name);
		}
		wlr_log(WLR_INFO, "output %s ready", wlr_output->name);
	} else {
		wlr_log(WLR_INFO, "output %s disabled by config",
			wlr_output->name);
	}
	output_relayout(server);
	if (server->locked && enabled) {
		output->lock_frame_done = false;
		schedule_frames(server);
	}
}

static void toplevel_map(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel = wl_container_of(listener, toplevel, map);
	struct jw_server *server = toplevel->server;
	(void)data;
	if (toplevel->is_x11) {
		if (toplevel->x11_override) {
			apply_wm(server);
			return;
		}
		struct wlr_xwayland_surface *xs = toplevel->x11_surface;
		jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
		if (xs == NULL || win == NULL) {
			return;
		}
		jw_wm_update(&server->wm, toplevel->wm_id, xs->class,
			xs->title);
		jw_wm_set_mapped(&server->wm, toplevel->wm_id, true);
		jw_wm_layout(&server->wm);
		toplevel->has_disp = false;
		apply_wm(server);
		focus_toplevel(server, toplevel);
		win = jw_wm_find(&server->wm, toplevel->wm_id);
		if (win != NULL) {
			start_open_anim(toplevel, win);
			wlr_log(WLR_INFO, "x11 window %u mapped class=%s title=%s geometry=%d,%d %dx%d",
				win->id, win->app_id, win->title,
				win->geometry.x, win->geometry.y,
				win->geometry.width, win->geometry.height);
		}
		return;
	}
	toplevel_sync_role(toplevel);
	if (toplevel->is_page_surface) {
		jw_wm_page_set_surface(&server->wm, toplevel->page_id, true);
		jw_wm_layout(&server->wm);
		toplevel->has_disp = false;
		apply_wm(server);
		wlr_log(WLR_INFO, "page surface %s mapped", toplevel->page_id);
		return;
	}
	jw_wm_update(&server->wm, toplevel->wm_id,
		toplevel->xdg_toplevel->app_id, toplevel->xdg_toplevel->title);
	jw_wm_set_mapped(&server->wm, toplevel->wm_id, true);
	jw_wm_layout(&server->wm);
	toplevel->has_disp = false;
	apply_wm(server);
	focus_toplevel(server, toplevel);
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win != NULL) {
		start_open_anim(toplevel, win);
		wlr_log(WLR_INFO, "window %u mapped app=%s title=%s geometry=%d,%d %dx%d",
			win->id, win->app_id, win->title, win->geometry.x,
			win->geometry.y, win->geometry.width, win->geometry.height);
	}
}

static void toplevel_unmap(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel = wl_container_of(listener, toplevel, unmap);
	struct jw_server *server = toplevel->server;
	(void)data;
	if (toplevel == server->grabbed_toplevel) {
		reset_cursor_mode(server);
	}
	toplevel->animating = false;
	toplevel->anim_open = false;
	toplevel->has_disp = false;
	if (toplevel->is_x11 && toplevel->x11_override) {
		apply_wm(server);
		return;
	}
	if (!toplevel->is_x11 && toplevel->is_page_surface) {
		jw_page_window *row = jw_wm_page_find(&server->wm,
			toplevel->page_id);
		bool hidden = row != NULL && !row->visible;
		if (!hidden) {
			int gx = row != NULL ? row->geometry.x : toplevel->disp_x;
			int gy = row != NULL ? row->geometry.y : toplevel->disp_y;
			int gw = row != NULL ? row->geometry.width
				: toplevel->last_width;
			int gh = row != NULL ? row->geometry.height
				: toplevel->last_height;
			ghost_add(server, &toplevel->scene_tree->node,
				gx, gy, gw, gh);
		}
		jw_wm_page_set_surface(&server->wm, toplevel->page_id, false);
		apply_wm(server);
		focus_focused_wm(server);
		return;
	}
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win != NULL && win->mapped) {
		ghost_add(server, &toplevel->scene_tree->node,
			win->geometry.x, win->geometry.y,
			win->geometry.width, win->geometry.height);
	}
	jw_wm_set_mapped(&server->wm, toplevel->wm_id, false);
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
}

static void xdg_toplevel_commit(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, commit);
	struct jw_server *server = toplevel->server;
	if (toplevel->xdg_toplevel->base->initial_commit) {
		toplevel_sync_role(toplevel);
		if (!toplevel->is_page_surface) {
			jw_wm_update(&server->wm, toplevel->wm_id,
				toplevel->xdg_toplevel->app_id,
				toplevel->xdg_toplevel->title);
		}
		jw_wm_layout(&server->wm);
		apply_wm(server);
	}
}

static void xdg_toplevel_destroy(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, destroy);
	struct jw_server *server = toplevel->server;
	wl_list_remove(&toplevel->map.link);
	wl_list_remove(&toplevel->unmap.link);
	wl_list_remove(&toplevel->commit.link);
	wl_list_remove(&toplevel->destroy.link);
	wl_list_remove(&toplevel->request_move.link);
	wl_list_remove(&toplevel->request_resize.link);
	wl_list_remove(&toplevel->request_maximize.link);
	wl_list_remove(&toplevel->request_fullscreen.link);
	wl_list_remove(&toplevel->set_title.link);
	wl_list_remove(&toplevel->set_app_id.link);
	wl_list_remove(&toplevel->link);
	if (toplevel->is_page_surface) {
		jw_wm_page_set_surface(&server->wm, toplevel->page_id, false);
	} else {
		jw_wm_remove(&server->wm, toplevel->wm_id);
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
	free(toplevel);
}

static void begin_interactive(struct jw_toplevel *toplevel,
		enum jw_cursor_mode mode, uint32_t edges) {
	struct jw_server *server = toplevel->server;
	server->grabbed_toplevel = toplevel;
	server->cursor_mode = mode;
	if (mode == JW_CURSOR_MOVE) {
		server->grab_x = server->cursor->x - toplevel->scene_tree->node.x;
		server->grab_y = server->cursor->y - toplevel->scene_tree->node.y;
	} else {
	struct wlr_box geo_box_storage = {0};
	struct wlr_box *geo_box = NULL;
	if (toplevel->xdg_toplevel != NULL) {
		geo_box = &toplevel->xdg_toplevel->base->geometry;
	} else {
		jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
		geo_box_storage = (struct wlr_box){0, 0,
			win != NULL ? win->geometry.width : toplevel->last_width,
			win != NULL ? win->geometry.height : toplevel->last_height};
		geo_box = &geo_box_storage;
	}
		double border_x = (toplevel->scene_tree->node.x + geo_box->x)
			+ ((edges & WLR_EDGE_RIGHT) ? geo_box->width : 0);
		double border_y = (toplevel->scene_tree->node.y + geo_box->y)
			+ ((edges & WLR_EDGE_BOTTOM) ? geo_box->height : 0);
		server->grab_x = server->cursor->x - border_x;
		server->grab_y = server->cursor->y - border_y;
		server->grab_geobox = *geo_box;
		server->grab_geobox.x += toplevel->scene_tree->node.x;
		server->grab_geobox.y += toplevel->scene_tree->node.y;
		server->resize_edges = edges;
	}
}

static void xdg_toplevel_request_move(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, request_move);
	begin_interactive(toplevel, JW_CURSOR_MOVE, 0);
}

static void xdg_toplevel_request_resize(struct wl_listener *listener,
		void *data) {
	struct wlr_xdg_toplevel_resize_event *event = data;
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, request_resize);
	begin_interactive(toplevel, JW_CURSOR_RESIZE, event->edges);
}

static void xdg_toplevel_request_maximize(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, request_maximize);
	if (toplevel->xdg_toplevel->base->initialized) {
		wlr_xdg_surface_schedule_configure(toplevel->xdg_toplevel->base);
	}
}

static void xdg_toplevel_request_fullscreen(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, request_fullscreen);
	if (toplevel->xdg_toplevel->base->initialized) {
		wlr_xdg_surface_schedule_configure(toplevel->xdg_toplevel->base);
	}
}

static void xdg_toplevel_set_title(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, set_title);
	if (!toplevel->is_page_surface) {
		toplevel_sync_role(toplevel);
	}
	if (toplevel->is_page_surface) {
		return;
	}
	jw_wm_update(&toplevel->server->wm, toplevel->wm_id, NULL,
		toplevel->xdg_toplevel->title);
	refresh_frames(toplevel->server);
}

static void xdg_toplevel_set_app_id(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, set_app_id);
	struct jw_server *server = toplevel->server;
	toplevel_sync_role(toplevel);
	if (!toplevel->is_page_surface) {
		jw_wm_update(&server->wm, toplevel->wm_id,
			toplevel->xdg_toplevel->app_id, NULL);
	}
	if (toplevel->xdg_toplevel->base->initialized) {
		jw_wm_layout(&server->wm);
		apply_wm(server);
	}
}

struct jw_decoration {
	struct wlr_xdg_toplevel_decoration_v1 *decoration;
	bool commit_linked;
	struct wl_listener request_mode;
	struct wl_listener commit;
	struct wl_listener destroy;
};

static void decoration_set_server_side(struct jw_decoration *jd) {
	if (jd == NULL || jd->decoration == NULL
			|| jd->decoration->toplevel == NULL
			|| !jd->decoration->toplevel->base->initialized) {
		return;
	}
	wlr_xdg_toplevel_decoration_v1_set_mode(jd->decoration,
		WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
}

static void xdg_decoration_request_mode(struct wl_listener *listener,
		void *data) {
	struct jw_decoration *jd =
		wl_container_of(listener, jd, request_mode);
	(void)data;
	decoration_set_server_side(jd);
}

static void xdg_decoration_commit(struct wl_listener *listener, void *data) {
	struct jw_decoration *jd = wl_container_of(listener, jd, commit);
	(void)data;
	if (jd->decoration == NULL || jd->decoration->toplevel == NULL
			|| !jd->decoration->toplevel->base->initialized) {
		return;
	}
	decoration_set_server_side(jd);
	if (jd->commit_linked) {
		wl_list_remove(&jd->commit.link);
		jd->commit_linked = false;
	}
}

static void xdg_decoration_destroy(struct wl_listener *listener,
		void *data) {
	struct jw_decoration *jd = wl_container_of(listener, jd, destroy);
	(void)data;
	wl_list_remove(&jd->request_mode.link);
	if (jd->commit_linked) {
		wl_list_remove(&jd->commit.link);
	}
	wl_list_remove(&jd->destroy.link);
	free(jd);
}

static void server_new_xdg_decoration(struct wl_listener *listener,
		void *data) {
	(void)listener;
	struct wlr_xdg_toplevel_decoration_v1 *decoration = data;
	struct jw_decoration *jd = calloc(1, sizeof(*jd));
	if (jd == NULL) {
		return;
	}
	jd->decoration = decoration;
	jd->request_mode.notify = xdg_decoration_request_mode;
	wl_signal_add(&decoration->events.request_mode, &jd->request_mode);
	jd->destroy.notify = xdg_decoration_destroy;
	wl_signal_add(&decoration->events.destroy, &jd->destroy);
	if (decoration->toplevel != NULL
			&& decoration->toplevel->base->initialized) {
		decoration_set_server_side(jd);
	} else if (decoration->toplevel != NULL
			&& decoration->toplevel->base->surface != NULL) {
		jd->commit.notify = xdg_decoration_commit;
		wl_signal_add(&decoration->toplevel->base->surface->events.commit,
			&jd->commit);
		jd->commit_linked = true;
	}
}

static void server_new_xdg_toplevel(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_xdg_toplevel);
	struct wlr_xdg_toplevel *xdg_toplevel = data;
	struct jw_toplevel *toplevel = calloc(1, sizeof(*toplevel));
	toplevel->server = server;
	toplevel->xdg_toplevel = xdg_toplevel;
	toplevel->scene_tree = wlr_scene_xdg_surface_create(
		server->windows_tree, xdg_toplevel->base);
	toplevel->scene_tree->node.data = toplevel;
	xdg_toplevel->base->data = toplevel->scene_tree;
	frame_create(toplevel);
	struct jw_window *win = jw_wm_add(&server->wm, 0,
		xdg_toplevel->app_id, xdg_toplevel->title);
	if (win == NULL) {
		wlr_log(WLR_ERROR, "window table full; refusing a toplevel");
		wlr_xdg_toplevel_send_close(xdg_toplevel);
		free(toplevel);
		return;
	}
	toplevel->wm_id = win->id;
	wl_list_insert(&server->toplevels, &toplevel->link);

	toplevel->map.notify = toplevel_map;
	wl_signal_add(&xdg_toplevel->base->surface->events.map,
		&toplevel->map);
	toplevel->unmap.notify = toplevel_unmap;
	wl_signal_add(&xdg_toplevel->base->surface->events.unmap,
		&toplevel->unmap);
	toplevel->commit.notify = xdg_toplevel_commit;
	wl_signal_add(&xdg_toplevel->base->surface->events.commit,
		&toplevel->commit);
	toplevel->destroy.notify = xdg_toplevel_destroy;
	wl_signal_add(&xdg_toplevel->events.destroy, &toplevel->destroy);
	toplevel->request_move.notify = xdg_toplevel_request_move;
	wl_signal_add(&xdg_toplevel->events.request_move,
		&toplevel->request_move);
	toplevel->request_resize.notify = xdg_toplevel_request_resize;
	wl_signal_add(&xdg_toplevel->events.request_resize,
		&toplevel->request_resize);
	toplevel->request_maximize.notify = xdg_toplevel_request_maximize;
	wl_signal_add(&xdg_toplevel->events.request_maximize,
		&toplevel->request_maximize);
	toplevel->request_fullscreen.notify = xdg_toplevel_request_fullscreen;
	wl_signal_add(&xdg_toplevel->events.request_fullscreen,
		&toplevel->request_fullscreen);
	toplevel->set_title.notify = xdg_toplevel_set_title;
	wl_signal_add(&xdg_toplevel->events.set_title, &toplevel->set_title);
	toplevel->set_app_id.notify = xdg_toplevel_set_app_id;
	wl_signal_add(&xdg_toplevel->events.set_app_id,
		&toplevel->set_app_id);
}

static void x11_surface_associate(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_associate);
	struct jw_server *server = toplevel->server;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	(void)data;
	if (xs == NULL || xs->surface == NULL) {
		return;
	}
	if (toplevel->scene_tree == NULL) {
		toplevel->scene_tree = wlr_scene_tree_create(
			server->windows_tree);
		if (toplevel->scene_tree == NULL) {
			return;
		}
		toplevel->scene_tree->node.data = toplevel;
		toplevel->scene_surface = wlr_scene_surface_create(
			toplevel->scene_tree, xs->surface);
		if (!toplevel->x11_override) {
			frame_create(toplevel);
		}
	}
	if (!toplevel->x11_map_listening) {
		toplevel->map.notify = toplevel_map;
		wl_signal_add(&xs->surface->events.map, &toplevel->map);
		toplevel->unmap.notify = toplevel_unmap;
		wl_signal_add(&xs->surface->events.unmap, &toplevel->unmap);
		toplevel->x11_map_listening = true;
	}
	toplevel->x11_cfg_x = -1;
	toplevel->x11_cfg_y = -1;
	toplevel->x11_cfg_w = -1;
	toplevel->x11_cfg_h = -1;
	if (xs->surface->mapped) {
		toplevel_map(&toplevel->map, NULL);
	}
}

static void x11_clear_scene(struct jw_toplevel *toplevel) {
	if (toplevel->x11_map_listening) {
		wl_list_remove(&toplevel->map.link);
		wl_list_remove(&toplevel->unmap.link);
		toplevel->x11_map_listening = false;
	}
	if (toplevel->scene_tree != NULL) {
		wlr_scene_node_destroy(&toplevel->scene_tree->node);
		toplevel->scene_tree = NULL;
	}
	toplevel->animating = false;
	toplevel->anim_open = false;
	toplevel->scene_surface = NULL;
	toplevel->frame_tree = NULL;
	toplevel->frame_top = NULL;
	toplevel->frame_bottom = NULL;
	toplevel->frame_left = NULL;
	toplevel->frame_right = NULL;
	toplevel->titlebar = NULL;
	toplevel->titlebar_width = 0;
	toplevel->titlebar_app[0] = '\0';
	toplevel->titlebar_title[0] = '\0';
}

static void x11_surface_dissociate(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_dissociate);
	struct jw_server *server = toplevel->server;
	(void)data;
	if (toplevel == server->grabbed_toplevel) {
		reset_cursor_mode(server);
	}
	x11_clear_scene(toplevel);
	if (toplevel->x11_override) {
		apply_wm(server);
		return;
	}
	if (toplevel->wm_id != 0) {
		jw_wm_set_mapped(&server->wm, toplevel->wm_id, false);
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
}

static void x11_surface_destroy(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_destroy);
	struct jw_server *server = toplevel->server;
	(void)data;
	if (toplevel == server->grabbed_toplevel) {
		reset_cursor_mode(server);
	}
	wl_list_remove(&toplevel->x11_associate.link);
	wl_list_remove(&toplevel->x11_dissociate.link);
	wl_list_remove(&toplevel->x11_destroy.link);
	wl_list_remove(&toplevel->x11_request_configure.link);
	wl_list_remove(&toplevel->x11_request_move.link);
	wl_list_remove(&toplevel->x11_request_resize.link);
	wl_list_remove(&toplevel->x11_request_minimize.link);
	wl_list_remove(&toplevel->x11_request_maximize.link);
	wl_list_remove(&toplevel->x11_request_fullscreen.link);
	wl_list_remove(&toplevel->x11_request_activate.link);
	wl_list_remove(&toplevel->x11_set_title.link);
	wl_list_remove(&toplevel->x11_set_class.link);
	wl_list_remove(&toplevel->x11_set_override_redirect.link);
	wl_list_remove(&toplevel->x11_set_geometry.link);
	x11_clear_scene(toplevel);
	wl_list_remove(&toplevel->link);
	if (toplevel->x11_surface != NULL) {
		toplevel->x11_surface->data = NULL;
	}
	if (toplevel->wm_id != 0) {
		jw_wm_remove(&server->wm, toplevel->wm_id);
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
	free(toplevel);
}

static void x11_surface_set_title(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_set_title);
	struct jw_server *server = toplevel->server;
	(void)data;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	if (toplevel->wm_id != 0 && xs != NULL) {
		jw_wm_update(&server->wm, toplevel->wm_id, NULL,
			xs->title != NULL ? xs->title : "");
	}
	refresh_frames(server);
}

static void x11_surface_set_class(struct wl_listener *listener, void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_set_class);
	struct jw_server *server = toplevel->server;
	(void)data;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	if (toplevel->wm_id != 0 && xs != NULL) {
		const char *app = xs->class != NULL ? xs->class
			: (xs->instance != NULL ? xs->instance : "");
		jw_wm_update(&server->wm, toplevel->wm_id, app,
			xs->title != NULL ? xs->title : "");
	}
	refresh_frames(server);
}

static void x11_surface_set_override_redirect(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_set_override_redirect);
	struct jw_server *server = toplevel->server;
	(void)data;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	if (xs == NULL) {
		return;
	}
	bool override = xs->override_redirect;
	if (override == toplevel->x11_override) {
		return;
	}
	toplevel->x11_override = override;
	if (override) {
		if (toplevel->wm_id != 0) {
			jw_wm_remove(&server->wm, toplevel->wm_id);
			toplevel->wm_id = 0;
		}
		if (toplevel->frame_tree != NULL) {
			wlr_scene_node_set_enabled(&toplevel->frame_tree->node,
				false);
		}
		if (toplevel->titlebar != NULL) {
			wlr_scene_node_set_enabled(&toplevel->titlebar->node,
				false);
		}
	} else if (toplevel->wm_id == 0) {
		const char *app = xs->class != NULL ? xs->class
			: (xs->instance != NULL ? xs->instance : "x11");
		jw_window *win = jw_wm_add(&server->wm, 0, app,
			xs->title != NULL ? xs->title : "");
		if (win != NULL) {
			toplevel->wm_id = win->id;
		}
	}
	jw_wm_layout(&server->wm);
	apply_wm(server);
}

static void x11_surface_set_geometry(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_set_geometry);
	(void)data;
	if (toplevel->x11_override) {
		apply_wm(toplevel->server);
	}
}

static void x11_surface_request_configure(struct wl_listener *listener,
		void *data) {
	struct wlr_xwayland_surface_configure_event *event = data;
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_configure);
	struct jw_server *server = toplevel->server;
	if (toplevel->wm_id == 0 || event->width < 1 || event->height < 1) {
		return;
	}
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win == NULL || !win->floating || win->fullscreen) {
		return;
	}
	jw_wm_set_geometry(&server->wm, toplevel->wm_id,
		(struct jw_rect){event->x, event->y, event->width,
			event->height});
	jw_wm_layout(&server->wm);
	apply_wm(server);
}

static void x11_surface_request_move(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_move);
	(void)data;
	begin_interactive(toplevel, JW_CURSOR_MOVE, 0);
}

static void x11_surface_request_resize(struct wl_listener *listener,
		void *data) {
	struct wlr_xwayland_resize_event *event = data;
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_resize);
	begin_interactive(toplevel, JW_CURSOR_RESIZE, event->edges);
}

static void x11_surface_request_minimize(struct wl_listener *listener,
		void *data) {
	struct wlr_xwayland_minimize_event *event = data;
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_minimize);
	struct jw_server *server = toplevel->server;
	if (toplevel->wm_id == 0) {
		return;
	}
	jw_wm_set_minimized(&server->wm, toplevel->wm_id, event->minimize);
	jw_wm_layout(&server->wm);
	apply_wm(server);
	focus_focused_wm(server);
}

static void x11_surface_request_maximize(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_maximize);
	struct jw_server *server = toplevel->server;
	(void)data;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	if (toplevel->wm_id == 0 || xs == NULL) {
		return;
	}
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	bool want = xs->maximized_horz || xs->maximized_vert;
	if (win != NULL && win->fullscreen != want) {
		jw_wm_toggle_fullscreen(&server->wm, toplevel->wm_id);
		jw_wm_layout(&server->wm);
		apply_wm(server);
	}
}

static void x11_surface_request_fullscreen(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_fullscreen);
	struct jw_server *server = toplevel->server;
	(void)data;
	struct wlr_xwayland_surface *xs = toplevel->x11_surface;
	if (toplevel->wm_id == 0 || xs == NULL) {
		return;
	}
	jw_window *win = jw_wm_find(&server->wm, toplevel->wm_id);
	if (win != NULL && win->fullscreen != xs->fullscreen) {
		jw_wm_toggle_fullscreen(&server->wm, toplevel->wm_id);
		jw_wm_layout(&server->wm);
		apply_wm(server);
	}
}

static void x11_surface_request_activate(struct wl_listener *listener,
		void *data) {
	struct jw_toplevel *toplevel =
		wl_container_of(listener, toplevel, x11_request_activate);
	(void)data;
	focus_toplevel(toplevel->server, toplevel);
}

static void server_new_xwayland_surface(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_xwayland_surface);
	struct wlr_xwayland_surface *xs = data;
	struct jw_toplevel *toplevel = calloc(1, sizeof(*toplevel));
	if (toplevel == NULL) {
		return;
	}
	toplevel->server = server;
	toplevel->x11_surface = xs;
	toplevel->is_x11 = true;
	toplevel->x11_override = xs->override_redirect;
	toplevel->x11_cfg_x = -1;
	toplevel->x11_cfg_y = -1;
	toplevel->x11_cfg_w = -1;
	toplevel->x11_cfg_h = -1;
	xs->data = toplevel;
	if (!xs->override_redirect) {
		const char *app = xs->class != NULL ? xs->class
			: (xs->instance != NULL ? xs->instance : "x11");
		jw_window *win = jw_wm_add(&server->wm, 0, app,
			xs->title != NULL ? xs->title : "");
		if (win == NULL) {
			wlr_log(WLR_ERROR, "window table full; refusing an x11 window");
			wlr_xwayland_surface_close(xs);
			xs->data = NULL;
			free(toplevel);
			return;
		}
		toplevel->wm_id = win->id;
	}
	wl_list_insert(&server->toplevels, &toplevel->link);
	toplevel->x11_associate.notify = x11_surface_associate;
	wl_signal_add(&xs->events.associate, &toplevel->x11_associate);
	toplevel->x11_dissociate.notify = x11_surface_dissociate;
	wl_signal_add(&xs->events.dissociate, &toplevel->x11_dissociate);
	toplevel->x11_destroy.notify = x11_surface_destroy;
	wl_signal_add(&xs->events.destroy, &toplevel->x11_destroy);
	toplevel->x11_request_configure.notify =
		x11_surface_request_configure;
	wl_signal_add(&xs->events.request_configure,
		&toplevel->x11_request_configure);
	toplevel->x11_request_move.notify = x11_surface_request_move;
	wl_signal_add(&xs->events.request_move, &toplevel->x11_request_move);
	toplevel->x11_request_resize.notify = x11_surface_request_resize;
	wl_signal_add(&xs->events.request_resize,
		&toplevel->x11_request_resize);
	toplevel->x11_request_minimize.notify = x11_surface_request_minimize;
	wl_signal_add(&xs->events.request_minimize,
		&toplevel->x11_request_minimize);
	toplevel->x11_request_maximize.notify = x11_surface_request_maximize;
	wl_signal_add(&xs->events.request_maximize,
		&toplevel->x11_request_maximize);
	toplevel->x11_request_fullscreen.notify =
		x11_surface_request_fullscreen;
	wl_signal_add(&xs->events.request_fullscreen,
		&toplevel->x11_request_fullscreen);
	toplevel->x11_request_activate.notify = x11_surface_request_activate;
	wl_signal_add(&xs->events.request_activate,
		&toplevel->x11_request_activate);
	toplevel->x11_set_title.notify = x11_surface_set_title;
	wl_signal_add(&xs->events.set_title, &toplevel->x11_set_title);
	toplevel->x11_set_class.notify = x11_surface_set_class;
	wl_signal_add(&xs->events.set_class, &toplevel->x11_set_class);
	toplevel->x11_set_override_redirect.notify =
		x11_surface_set_override_redirect;
	wl_signal_add(&xs->events.set_override_redirect,
		&toplevel->x11_set_override_redirect);
	toplevel->x11_set_geometry.notify = x11_surface_set_geometry;
	wl_signal_add(&xs->events.set_geometry,
		&toplevel->x11_set_geometry);
}

static void xwayland_ready(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, xwayland_ready);
	(void)data;
	if (server->xwayland != NULL && server->xwayland->display_name != NULL) {
		setenv("DISPLAY", server->xwayland->display_name, true);
		wlr_log(WLR_INFO, "XWayland ready on DISPLAY=%s",
			server->xwayland->display_name);
	}
}

static void xdg_popup_commit(struct wl_listener *listener, void *data) {
	struct jw_popup *popup = wl_container_of(listener, popup, commit);
	if (popup->xdg_popup->base->initial_commit) {
		wlr_xdg_surface_schedule_configure(popup->xdg_popup->base);
	}
}

static void xdg_popup_destroy(struct wl_listener *listener, void *data) {
	struct jw_popup *popup = wl_container_of(listener, popup, destroy);
	wl_list_remove(&popup->commit.link);
	wl_list_remove(&popup->destroy.link);
	free(popup);
}

static void server_new_xdg_popup(struct wl_listener *listener, void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_xdg_popup);
	struct wlr_xdg_popup *xdg_popup = data;
	struct jw_popup *popup = calloc(1, sizeof(*popup));
	if (popup == NULL) {
		wlr_log(WLR_ERROR, "out of memory for an xdg_popup");
		return;
	}
	popup->xdg_popup = xdg_popup;
	/* A GTK menu opened from a layer-shell window (or another client
	 * without an xdg_surface parent) can reach us with parent NULL or a
	 * non-xdg parent. wlr_xdg_surface_try_from_wlr_surface() dereferences
	 * its argument, so never pass it NULL; an unparented popup goes in
	 * the windows tree and still gets its configure instead of taking the
	 * whole session down. */
	struct wlr_xdg_surface *parent = NULL;
	if (xdg_popup->parent != NULL) {
		parent = wlr_xdg_surface_try_from_wlr_surface(xdg_popup->parent);
	}
	struct wlr_scene_tree *parent_tree = server->windows_tree;
	if (parent != NULL && parent->data != NULL) {
		parent_tree = parent->data;
	}
	xdg_popup->base->data = wlr_scene_xdg_surface_create(parent_tree,
		xdg_popup->base);
	popup->commit.notify = xdg_popup_commit;
	wl_signal_add(&xdg_popup->base->surface->events.commit,
		&popup->commit);
	popup->destroy.notify = xdg_popup_destroy;
	wl_signal_add(&xdg_popup->events.destroy, &popup->destroy);
}

static void layer_surface_commit(struct wl_listener *listener, void *data) {
	struct jw_layer *layer = wl_container_of(listener, layer, commit);
	struct jw_server *server = layer->server;
	struct wlr_layer_surface_v1 *ls = layer->layer_surface;
	if (ls->initial_commit || ls->current.committed != 0) {
		arrange_layers(server);
	}
	if (ls->surface != NULL && ls->surface->mapped) {
		bool interactive = ls->current.keyboard_interactive
			!= ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE;
		if (interactive
				&& server->seat->keyboard_state.focused_surface != ls->surface) {
			focus_layer(server, layer);
		} else if (!interactive
				&& server->seat->keyboard_state.focused_surface == ls->surface) {
			focus_focused_wm(server);
		}
	}
}

static void layer_surface_map(struct wl_listener *listener, void *data) {
	struct jw_layer *layer = wl_container_of(listener, layer, map);
	struct wlr_layer_surface_v1 *ls = layer->layer_surface;
	if (ls->current.keyboard_interactive
			!= ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) {
		focus_layer(layer->server, layer);
	}
}

static void layer_surface_unmap(struct wl_listener *listener, void *data) {
	struct jw_layer *layer = wl_container_of(listener, layer, unmap);
	struct jw_server *server = layer->server;
	if (layer->layer_surface->surface != NULL
			&& server->seat->keyboard_state.focused_surface
				== layer->layer_surface->surface) {
		focus_focused_wm(server);
	}
}

static void layer_surface_destroy(struct wl_listener *listener, void *data) {
	struct jw_layer *layer = wl_container_of(listener, layer, destroy);
	struct jw_server *server = layer->server;
	wl_list_remove(&layer->commit.link);
	wl_list_remove(&layer->map.link);
	wl_list_remove(&layer->unmap.link);
	wl_list_remove(&layer->destroy.link);
	wl_list_remove(&layer->link);
	free(layer);
	arrange_layers(server);
}

static void server_new_layer_surface(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_layer_surface);
	struct wlr_layer_surface_v1 *layer_surface = data;
	if (layer_surface->output == NULL) {
		if (wl_list_empty(&server->outputs)) {
			wlr_layer_surface_v1_destroy(layer_surface);
			return;
		}
		struct jw_output *first =
			wl_container_of(server->outputs.next, first, link);
		layer_surface->output = first->wlr_output;
	}
	struct jw_layer *layer = calloc(1, sizeof(*layer));
	layer->server = server;
	layer->layer_surface = layer_surface;
	layer_surface->data = layer;
	layer->scene_layer = wlr_scene_layer_surface_v1_create(
		server->chrome_tree, layer_surface);
	layer->commit.notify = layer_surface_commit;
	wl_signal_add(&layer_surface->surface->events.commit,
		&layer->commit);
	layer->map.notify = layer_surface_map;
	wl_signal_add(&layer_surface->surface->events.map, &layer->map);
	layer->unmap.notify = layer_surface_unmap;
	wl_signal_add(&layer_surface->surface->events.unmap, &layer->unmap);
	layer->destroy.notify = layer_surface_destroy;
	wl_signal_add(&layer_surface->events.destroy, &layer->destroy);
	wl_list_insert(&server->layers, &layer->link);
	wlr_log(WLR_INFO, "layer surface %s (%s)",
		layer_surface->namespace != NULL ? layer_surface->namespace : "?",
		layer_surface->output != NULL
			? layer_surface->output->name : "?");
}

static void idle_inhibitor_destroy(struct wl_listener *listener, void *data) {
	struct jw_idle_inhibitor *inhibitor =
		wl_container_of(listener, inhibitor, destroy);
	struct jw_server *server = inhibitor->server;
	wl_list_remove(&inhibitor->destroy.link);
	free(inhibitor);
	if (server->idle_inhibitors > 0) {
		server->idle_inhibitors--;
	}
	if (server->idle_notifier != NULL) {
		wlr_idle_notifier_v1_set_inhibited(server->idle_notifier,
			server->idle_inhibitors > 0);
	}
}

static void server_new_idle_inhibitor(struct wl_listener *listener,
		void *data) {
	struct jw_server *server =
		wl_container_of(listener, server, new_idle_inhibitor);
	struct wlr_idle_inhibitor_v1 *inhibitor = data;
	struct jw_idle_inhibitor *track = calloc(1, sizeof(*track));
	if (track == NULL) {
		return;
	}
	track->server = server;
	inhibitor->data = track;
	track->destroy.notify = idle_inhibitor_destroy;
	wl_signal_add(&inhibitor->events.destroy, &track->destroy);
	server->idle_inhibitors++;
	if (server->idle_notifier != NULL) {
		wlr_idle_notifier_v1_set_inhibited(server->idle_notifier, true);
	}
}

static void add_headless_output(struct wlr_backend *backend, void *data) {
	struct jw_server *server = data;
	if (wlr_backend_is_headless(backend)) {
		wlr_headless_add_output(backend,
			(unsigned int)server->headless_width,
			(unsigned int)server->headless_height);
	}
}

static void stop_startup_child(pid_t pid) {
	if (pid <= 0) {
		return;
	}
	kill(pid, SIGTERM);
	kill(-pid, SIGTERM);
	for (int i = 0; i < 20; i++) {
		pid_t done = waitpid(pid, NULL, WNOHANG);
		if (done == pid || done < 0) {
			kill(-pid, SIGKILL);
			return;
		}
		struct timespec pause = {0, 100000000};
		nanosleep(&pause, NULL);
	}
	kill(pid, SIGKILL);
	kill(-pid, SIGKILL);
	waitpid(pid, NULL, 0);
}

static int signal_terminate(int signum, void *data) {
	(void)signum;
	wl_display_terminate(data);
	return 0;
}

static int parse_size(const char *text, int *width, int *height) {
	int w = 0, h = 0;
	if (sscanf(text, "%dx%d", &w, &h) != 2 || w < 1 || h < 1) {
		return 0;
	}
	*width = w;
	*height = h;
	return 1;
}

int main(int argc, char *argv[]) {
	char *startup_cmd = NULL;
	bool verbose = false;
	int headless_w = 0, headless_h = 0;

	static const struct option long_options[] = {
		{"headless", required_argument, NULL, 'H'},
		{"startup", required_argument, NULL, 's'},
		{"verbose", no_argument, NULL, 'v'},
		{"help", no_argument, NULL, 'h'},
		{NULL, 0, NULL, 0},
	};
	int c;
	while ((c = getopt_long(argc, argv, "H:s:vh", long_options, NULL)) != -1) {
		switch (c) {
		case 'H':
			if (!parse_size(optarg, &headless_w, &headless_h)) {
				fprintf(stderr, "jawnos-compositor: --headless wants WxH, got '%s'\n",
					optarg);
				return 2;
			}
			break;
		case 's':
			startup_cmd = optarg;
			break;
		case 'v':
			verbose = true;
			break;
		case 'h':
		default:
			printf("Usage: %s [--headless WxH] [--startup CMD] [--verbose]\n",
				argv[0]);
			return c == 'h' ? 0 : 1;
		}
	}

	struct jw_server server = {0};
	server.headless_width = headless_w;
	server.headless_height = headless_h;
	if (headless_w > 0) {
		if (getenv("WLR_BACKENDS") == NULL) {
			setenv("WLR_BACKENDS", "headless", 1);
		}
		if (getenv("WLR_RENDERER") == NULL) {
			setenv("WLR_RENDERER", "pixman", 1);
		}
		/* wlroots creates a default 1280x720 output; we add our own
		 * sized output below, so ask it for none. */
		if (getenv("WLR_HEADLESS_OUTPUTS") == NULL) {
			setenv("WLR_HEADLESS_OUTPUTS", "0", 1);
		}
	}

	wlr_log_init(verbose ? WLR_DEBUG : WLR_INFO, NULL);
	wl_list_init(&server.toplevels);
	wl_list_init(&server.layers);
	wl_list_init(&server.keyboards);
	wl_list_init(&server.touches);
	wl_list_init(&server.tablets);
	wl_list_init(&server.tablet_pads);
	wl_list_init(&server.tablet_tools);
	wl_list_init(&server.outputs);
	wl_list_init(&server.ghosts);
	jw_wm_init(&server.wm, headless_w > 0 ? headless_w : 1024,
		headless_h > 0 ? headless_h : 768);
	jw_input_config_load(&server.input_config);

	server.wl_display = wl_display_create();
	if (server.wl_display == NULL) {
		wlr_log(WLR_ERROR, "failed to create the Wayland display");
		return 1;
	}
	server.backend = wlr_backend_autocreate(
		wl_display_get_event_loop(server.wl_display), NULL);
	if (server.backend == NULL) {
		wlr_log(WLR_ERROR, "failed to create wlr_backend");
		return 1;
	}
	if (headless_w > 0) {
		if (wlr_backend_is_multi(server.backend)) {
			wlr_multi_for_each_backend(server.backend,
				add_headless_output, &server);
		} else if (wlr_backend_is_headless(server.backend)) {
			wlr_headless_add_output(server.backend,
				(unsigned int)headless_w, (unsigned int)headless_h);
		}
	}
	server.renderer = wlr_renderer_autocreate(server.backend);
	if (server.renderer == NULL) {
		wlr_log(WLR_ERROR, "failed to create wlr_renderer");
		return 1;
	}
	wlr_renderer_init_wl_display(server.renderer, server.wl_display);
	server.allocator = wlr_allocator_autocreate(server.backend,
		server.renderer);
	if (server.allocator == NULL) {
		wlr_log(WLR_ERROR, "failed to create wlr_allocator");
		return 1;
	}

	server.compositor = wlr_compositor_create(server.wl_display, 5,
		server.renderer);
	server.screencopy = wlr_screencopy_manager_v1_create(
		server.wl_display);
	server.image_copy_capture = wlr_ext_image_copy_capture_manager_v1_create(
		server.wl_display, 1);
	server.image_capture_sources =
		wlr_ext_output_image_capture_source_manager_v1_create(
			server.wl_display, 1);
	if (server.screencopy == NULL || server.image_copy_capture == NULL
			|| server.image_capture_sources == NULL) {
		wlr_log(WLR_ERROR, "could not create the screen capture protocols");
	}
	wlr_subcompositor_create(server.wl_display);
	wlr_data_device_manager_create(server.wl_display);
	server.export_dmabuf_mgr = wlr_export_dmabuf_manager_v1_create(
		server.wl_display);
	if (server.export_dmabuf_mgr == NULL) {
		wlr_log(WLR_ERROR, "failed to create export-dmabuf manager");
	}
	server.idle_notifier = wlr_idle_notifier_v1_create(server.wl_display);
	server.idle_inhibit = wlr_idle_inhibit_v1_create(server.wl_display);
	if (server.idle_inhibit != NULL) {
		server.new_idle_inhibitor.notify = server_new_idle_inhibitor;
		wl_signal_add(&server.idle_inhibit->events.new_inhibitor,
			&server.new_idle_inhibitor);
	}
	server.output_layout = wlr_output_layout_create(server.wl_display);
	server.xdg_output = wlr_xdg_output_manager_v1_create(
		server.wl_display, server.output_layout);
	if (server.xdg_output == NULL) {
		wlr_log(WLR_ERROR, "failed to create xdg-output manager");
	}
	server.scene = wlr_scene_create();
	server.scene_layout = wlr_scene_attach_output_layout(server.scene,
		server.output_layout);
	server.windows_tree = wlr_scene_tree_create(&server.scene->tree);
	server.chrome_tree = wlr_scene_tree_create(&server.scene->tree);
	server.overlay_tree = wlr_scene_tree_create(&server.scene->tree);
	server.background_tree = wlr_scene_tree_create(&server.scene->tree);
	/* Creation order is the stack: background, windows, chrome, overlays. */
	wlr_scene_node_lower_to_bottom(&server.background_tree->node);
	server.background_rgb[0] = 0x2e;
	server.background_rgb[1] = 0x34;
	server.background_rgb[2] = 0x40;
	server.background_rect = wlr_scene_rect_create(server.background_tree,
		1024, 768, (float[4]){
			server.background_rgb[0] / 255.0f,
			server.background_rgb[1] / 255.0f,
			server.background_rgb[2] / 255.0f,
			1.0f,
		});
	server.lock_blank = wlr_scene_rect_create(server.overlay_tree, 1024, 768,
		(float[4]){0.0f, 0.0f, 0.0f, 1.0f});
	wlr_scene_node_set_enabled(&server.overlay_tree->node, false);

	server.new_output.notify = server_new_output;
	wl_signal_add(&server.backend->events.new_output, &server.new_output);

	server.xdg_shell = wlr_xdg_shell_create(server.wl_display, 3);
	server.new_xdg_toplevel.notify = server_new_xdg_toplevel;
	wl_signal_add(&server.xdg_shell->events.new_toplevel,
		&server.new_xdg_toplevel);
	server.new_xdg_popup.notify = server_new_xdg_popup;
	wl_signal_add(&server.xdg_shell->events.new_popup,
		&server.new_xdg_popup);
	server.xdg_decoration = wlr_xdg_decoration_manager_v1_create(
		server.wl_display);
	if (server.xdg_decoration != NULL) {
		server.new_xdg_decoration.notify = server_new_xdg_decoration;
		wl_signal_add(&server.xdg_decoration->events.new_toplevel_decoration,
			&server.new_xdg_decoration);
	}

	server.layer_shell = wlr_layer_shell_v1_create(server.wl_display, 4);
	server.new_layer_surface.notify = server_new_layer_surface;
	wl_signal_add(&server.layer_shell->events.new_surface,
		&server.new_layer_surface);

	server.session_lock_mgr = wlr_session_lock_manager_v1_create(
		server.wl_display);
	server.new_session_lock.notify = server_new_session_lock;
	wl_signal_add(&server.session_lock_mgr->events.new_lock,
		&server.new_session_lock);

	server.cursor = wlr_cursor_create();
	wlr_cursor_attach_output_layout(server.cursor, server.output_layout);
	const char *cursor_theme = getenv("XCURSOR_THEME");
	const char *cursor_size = getenv("XCURSOR_SIZE");
	server.cursor_mgr = wlr_xcursor_manager_create(cursor_theme,
		cursor_size != NULL ? atoi(cursor_size) : 24);

	server.cursor_motion.notify = server_cursor_motion;
	wl_signal_add(&server.cursor->events.motion,
		&server.cursor_motion);
	server.cursor_motion_absolute.notify = server_cursor_motion_absolute;
	wl_signal_add(&server.cursor->events.motion_absolute,
		&server.cursor_motion_absolute);
	server.cursor_button.notify = server_cursor_button;
	wl_signal_add(&server.cursor->events.button,
		&server.cursor_button);
	server.cursor_axis.notify = server_cursor_axis;
	wl_signal_add(&server.cursor->events.axis, &server.cursor_axis);
	server.cursor_frame.notify = server_cursor_frame;
	wl_signal_add(&server.cursor->events.frame, &server.cursor_frame);
	server.cursor_touch_down.notify = server_cursor_touch_down;
	wl_signal_add(&server.cursor->events.touch_down,
		&server.cursor_touch_down);
	server.cursor_touch_up.notify = server_cursor_touch_up;
	wl_signal_add(&server.cursor->events.touch_up,
		&server.cursor_touch_up);
	server.cursor_touch_motion.notify = server_cursor_touch_motion;
	wl_signal_add(&server.cursor->events.touch_motion,
		&server.cursor_touch_motion);
	server.cursor_touch_cancel.notify = server_cursor_touch_cancel;
	wl_signal_add(&server.cursor->events.touch_cancel,
		&server.cursor_touch_cancel);
	server.cursor_touch_frame.notify = server_cursor_touch_frame;
	wl_signal_add(&server.cursor->events.touch_frame,
		&server.cursor_touch_frame);
	server.cursor_tablet_axis.notify = server_cursor_tablet_axis;
	wl_signal_add(&server.cursor->events.tablet_tool_axis,
		&server.cursor_tablet_axis);
	server.cursor_tablet_proximity.notify =
		server_cursor_tablet_proximity;
	wl_signal_add(&server.cursor->events.tablet_tool_proximity,
		&server.cursor_tablet_proximity);
	server.cursor_tablet_tip.notify = server_cursor_tablet_tip;
	wl_signal_add(&server.cursor->events.tablet_tool_tip,
		&server.cursor_tablet_tip);
	server.cursor_tablet_button.notify = server_cursor_tablet_button;
	wl_signal_add(&server.cursor->events.tablet_tool_button,
		&server.cursor_tablet_button);

	server.new_input.notify = server_new_input;
	wl_signal_add(&server.backend->events.new_input,
		&server.new_input);
	server.seat = wlr_seat_create(server.wl_display, "seat0");
	server.tablet_v2 = wlr_tablet_v2_create(server.wl_display);
	server.request_cursor.notify = seat_request_cursor;
	wl_signal_add(&server.seat->events.request_set_cursor,
		&server.request_cursor);
	server.pointer_focus_change.notify = seat_pointer_focus_change;
	wl_signal_add(&server.seat->pointer_state.events.focus_change,
		&server.pointer_focus_change);
	server.request_set_selection.notify = seat_request_set_selection;
	wl_signal_add(&server.seat->events.request_set_selection,
		&server.request_set_selection);
	server.xwayland = wlr_xwayland_create(server.wl_display,
		server.compositor, true);
	if (server.xwayland != NULL) {
		wlr_xwayland_set_seat(server.xwayland, server.seat);
		server.new_xwayland_surface.notify =
			server_new_xwayland_surface;
		wl_signal_add(&server.xwayland->events.new_surface,
			&server.new_xwayland_surface);
		server.xwayland_ready.notify = xwayland_ready;
		wl_signal_add(&server.xwayland->events.ready,
			&server.xwayland_ready);
		if (server.xwayland->display_name != NULL) {
			setenv("DISPLAY", server.xwayland->display_name, true);
		}
	} else {
		wlr_log(WLR_ERROR, "failed to create XWayland");
	}
	server.animate = true;
	const char *animations = getenv("JAWNOS_COMPOSITOR_ANIMATIONS");
	if (animations != NULL && (strcmp(animations, "0") == 0
			|| strcmp(animations, "off") == 0
			|| strcmp(animations, "false") == 0)) {
		server.animate = false;
	}
	server.anim_timer = wl_event_loop_add_timer(
		wl_display_get_event_loop(server.wl_display), anim_tick, &server);
	ipc_start(&server);

	const char *socket = wl_display_add_socket_auto(server.wl_display);
	if (socket == NULL) {
		wlr_log(WLR_ERROR, "failed to create a Wayland socket");
		wlr_backend_destroy(server.backend);
		wl_display_destroy(server.wl_display);
		return 1;
	}
	if (!wlr_backend_start(server.backend)) {
		wlr_log(WLR_ERROR, "failed to start the backend");
		wlr_backend_destroy(server.backend);
		wl_display_destroy(server.wl_display);
		return 1;
	}
	setenv("WAYLAND_DISPLAY", socket, true);
	wl_event_loop_add_signal(wl_display_get_event_loop(server.wl_display),
		SIGINT, signal_terminate, server.wl_display);
	wl_event_loop_add_signal(wl_display_get_event_loop(server.wl_display),
		SIGTERM, signal_terminate, server.wl_display);

	if (startup_cmd != NULL) {
		pid_t pid = fork();
		if (pid == 0) {
			sigset_t unblocked;
			setpgid(0, 0);
			/* wl_event_loop_add_signal() handles SIGINT/SIGTERM through a
			 * signalfd with both signals blocked in the process mask, and a
			 * fork inherits that mask. Unblock them here so the session
			 * services, the desktop view and the jawn-web host can be
			 * stopped with SIGTERM instead of only SIGKILL. */
			sigemptyset(&unblocked);
			sigaddset(&unblocked, SIGINT);
			sigaddset(&unblocked, SIGTERM);
			sigprocmask(SIG_UNBLOCK, &unblocked, NULL);
			execl("/bin/sh", "/bin/sh", "-c", startup_cmd,
				(void *)NULL);
			_exit(127);
		}
		if (pid > 0) {
			setpgid(pid, pid);
			server.startup_pid = pid;
		}
	}
	wlr_log(WLR_INFO, "jawnos-compositor running on WAYLAND_DISPLAY=%s",
		socket);
	wl_display_run(server.wl_display);
	server.shutting_down = true;

	stop_startup_child(server.startup_pid);
	ghosts_clear(&server);
	if (server.anim_timer != NULL) {
		wl_event_source_remove(server.anim_timer);
		server.anim_timer = NULL;
	}
	wl_display_destroy_clients(server.wl_display);
	wl_list_remove(&server.new_xdg_toplevel.link);
	wl_list_remove(&server.new_xdg_popup.link);
	if (server.xdg_decoration != NULL) {
		wl_list_remove(&server.new_xdg_decoration.link);
	}
	wl_list_remove(&server.new_layer_surface.link);
	wl_list_remove(&server.new_session_lock.link);
	wl_list_remove(&server.cursor_motion.link);
	wl_list_remove(&server.cursor_motion_absolute.link);
	wl_list_remove(&server.cursor_button.link);
	wl_list_remove(&server.cursor_axis.link);
	wl_list_remove(&server.cursor_frame.link);
	wl_list_remove(&server.cursor_touch_down.link);
	wl_list_remove(&server.cursor_touch_up.link);
	wl_list_remove(&server.cursor_touch_motion.link);
	wl_list_remove(&server.cursor_touch_cancel.link);
	wl_list_remove(&server.cursor_touch_frame.link);
	wl_list_remove(&server.cursor_tablet_axis.link);
	wl_list_remove(&server.cursor_tablet_proximity.link);
	wl_list_remove(&server.cursor_tablet_tip.link);
	wl_list_remove(&server.cursor_tablet_button.link);
	wl_list_remove(&server.new_input.link);
	wl_list_remove(&server.request_cursor.link);
	wl_list_remove(&server.pointer_focus_change.link);
	wl_list_remove(&server.request_set_selection.link);
	if (server.xwayland != NULL) {
		wl_list_remove(&server.new_xwayland_surface.link);
		wl_list_remove(&server.xwayland_ready.link);
		wlr_xwayland_destroy(server.xwayland);
	}
	wl_list_remove(&server.new_output.link);
	if (server.idle_inhibit != NULL) {
		wl_list_remove(&server.new_idle_inhibitor.link);
	}
	jw_ipc_destroy(server.ipc);
	wlr_scene_node_destroy(&server.scene->tree.node);
	wlr_xcursor_manager_destroy(server.cursor_mgr);
	wlr_cursor_destroy(server.cursor);
	wlr_allocator_destroy(server.allocator);
	wlr_renderer_destroy(server.renderer);
	wlr_backend_destroy(server.backend);
	wl_display_destroy(server.wl_display);
	return 0;
}
