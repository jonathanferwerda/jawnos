/*
 * jawnos-lock-ui -- the JawnOS padlock lock surface.
 *
 * This is the Wayland side of jawnos-lock: it takes an ext-session-lock-v1
 * lock, draws the padlock screen on every output with Cairo and handles the
 * one interaction the lock needs (unlocking by a fingerprint elsewhere). The
 * Python driver (desktop/jawnos_desktop/lock.py) owns the house handshake and
 * talks to this process over stdin/stdout:
 *
 *   stdout: locked     the compositor sent ext_session_lock_v1.locked
 *           ask        the person pressed Enter/Space or clicked
 *           finished   the compositor refused or ended the lock
 *   stdin:  unlock     unlock_and_destroy the session lock and exit
 *           status T   replace the status line and redraw
 *
 * Keeping the frame drawing here keeps the lock screen alive with the shell
 * closed; the driver only needs the ordinary manager client.
 */
#define _GNU_SOURCE

#include <cairo.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <wayland-client.h>

#include "ext-session-lock-v1-client-protocol.h"

struct lock_ui;

struct lock_output {
	struct wl_list link;
	struct wl_output *wl_output;
	uint32_t global_name;
};

struct lock_surface {
	struct wl_list link;
	struct lock_ui *ui;
	struct wl_output *output;
	struct wl_surface *wl_surface;
	struct ext_session_lock_surface_v1 *lock_surface;
	struct wl_buffer *buffer;
	void *pixels;
	size_t pixels_size;
	int width;
	int height;
	int stride;
	int fd;
	bool configured;
};

struct lock_ui {
	struct wl_display *display;
	struct wl_registry *registry;
	struct wl_compositor *compositor;
	struct wl_shm *shm;
	struct wl_seat *seat;
	struct wl_keyboard *keyboard;
	struct wl_pointer *pointer;
	struct ext_session_lock_manager_v1 *lock_manager;
	struct ext_session_lock_v1 *lock;
	struct wl_list outputs;
	struct wl_list surfaces;
	char title[256];
	char status[512];
	char hint[256];
	bool locked;
	bool finish_seen;
	bool unlock_sent;
	bool stdin_open;
	bool run;
};

static volatile sig_atomic_t stop_signalled;

static void emit_line(const char *line) {
	fprintf(stdout, "%s\n", line);
	fflush(stdout);
}

static void rounded_rect(cairo_t *cr, double x, double y, double w, double h,
		double r) {
	if (r > w / 2.0) r = w / 2.0;
	if (r > h / 2.0) r = h / 2.0;
	cairo_new_sub_path(cr);
	cairo_arc(cr, x + w - r, y + r, r, -M_PI / 2.0, 0.0);
	cairo_arc(cr, x + w - r, y + h - r, r, 0.0, M_PI / 2.0);
	cairo_arc(cr, x + r, y + h - r, r, M_PI / 2.0, M_PI);
	cairo_arc(cr, x + r, y + r, r, M_PI, 3.0 * M_PI / 2.0);
	cairo_close_path(cr);
}

static void draw_text(cairo_t *cr, const char *text, double cx, double y,
		double size, double max_width, bool bold, double r, double g,
		double b) {
	if (text == NULL || *text == '\0') {
		return;
	}
	cairo_select_font_face(cr, "sans", CAIRO_FONT_SLANT_NORMAL,
		bold ? CAIRO_FONT_WEIGHT_BOLD : CAIRO_FONT_WEIGHT_NORMAL);
	double chosen = size;
	cairo_text_extents_t ext;
	for (int i = 0; i < 16; i++) {
		cairo_set_font_size(cr, chosen);
		cairo_text_extents(cr, text, &ext);
		if (ext.width <= max_width || chosen <= 8.0) {
			break;
		}
		chosen *= 0.88;
	}
	cairo_set_source_rgb(cr, r, g, b);
	cairo_move_to(cr, cx - (ext.width / 2.0 + ext.x_bearing), y);
	cairo_show_text(cr, text);
}

static void draw_lock_screen(struct lock_surface *s) {
	struct lock_ui *ui = s->ui;
	int width = s->width;
	int height = s->height;
	if (width <= 0 || height <= 0 || s->pixels == NULL) {
		return;
	}
	cairo_surface_t *target = cairo_image_surface_create_for_data(
		(unsigned char *)s->pixels, CAIRO_FORMAT_ARGB32,
		width, height, s->stride);
	cairo_t *cr = cairo_create(target);

	/* The locked screen is always black with its own ink, like the page. */
	cairo_set_source_rgb(cr, 0x10 / 255.0, 0x10 / 255.0, 0x10 / 255.0);
	cairo_paint(cr);

	double w = (double)width;
	double h = (double)height;
	double unit = fmin(w, h) / 10.0;
	if (unit < 26.0) {
		unit = 26.0;
	}
	double cx = w / 2.0;
	double cy = h / 2.0;
	double body_w = unit * 2.30;
	double body_h = unit * 1.75;
	double body_x = cx - body_w / 2.0;
	double body_y = cy - unit * 0.55;

	/* padlock: shackle, body, keyhole */
	cairo_set_line_width(cr, unit * 0.24);
	cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
	cairo_set_source_rgb(cr, 0.96, 0.96, 0.96);
	cairo_arc(cr, cx, body_y, unit * 0.72, M_PI, 2.0 * M_PI);
	cairo_stroke(cr);

	rounded_rect(cr, body_x, body_y, body_w, body_h, unit * 0.28);
	cairo_set_source_rgb(cr, 0.96, 0.96, 0.96);
	cairo_fill(cr);

	cairo_set_source_rgb(cr, 0x10 / 255.0, 0x10 / 255.0, 0x10 / 255.0);
	cairo_arc(cr, cx, body_y + body_h * 0.38, unit * 0.22, 0.0,
		2.0 * M_PI);
	cairo_fill(cr);
	cairo_rectangle(cr, cx - unit * 0.09,
		body_y + body_h * 0.45, unit * 0.18, unit * 0.35);
	cairo_fill(cr);

	/* A green ring around the keyhole ties it to the fingerprint ways in. */
	cairo_set_source_rgb(cr, 0x2b / 255.0, 0xbb / 255.0, 0x66 / 255.0);
	cairo_set_line_width(cr, unit * 0.06);
	cairo_arc(cr, cx, body_y + body_h * 0.38, unit * 0.36, 0.0,
		2.0 * M_PI);
	cairo_stroke(cr);

	double title_y = body_y + body_h + unit * 1.45;
	draw_text(cr, ui->title, cx, title_y, unit * 0.60, w * 0.86,
		true, 0.96, 0.96, 0.96);
	draw_text(cr, ui->status, cx, title_y + unit * 1.05, unit * 0.43,
		w * 0.86, false, 0.78, 0.78, 0.78);
	draw_text(cr, ui->hint, cx, title_y + unit * 1.95, unit * 0.36,
		w * 0.84, false, 0.55, 0.55, 0.55);

	cairo_destroy(cr);
	cairo_surface_destroy(target);
}

static void commit_surface(struct lock_surface *s) {
	if (s->wl_surface == NULL || s->buffer == NULL) {
		return;
	}
	draw_lock_screen(s);
	wl_surface_attach(s->wl_surface, s->buffer, 0, 0);
	wl_surface_damage(s->wl_surface, 0, 0, s->width, s->height);
	wl_surface_commit(s->wl_surface);
}

static void destroy_surface_buffer(struct lock_surface *s) {
	if (s->buffer != NULL) {
		wl_buffer_destroy(s->buffer);
		s->buffer = NULL;
	}
	if (s->pixels != NULL && s->pixels != MAP_FAILED) {
		munmap(s->pixels, s->pixels_size);
	}
	s->pixels = NULL;
	s->pixels_size = 0;
	if (s->fd >= 0) {
		close(s->fd);
		s->fd = -1;
	}
}

static int create_surface_buffer(struct lock_surface *s, int width,
		int height) {
	if (s->ui->shm == NULL) {
		return -1;
	}
	int stride = cairo_format_stride_for_width(CAIRO_FORMAT_ARGB32,
		width);
	int size = stride * height;
	int fd = memfd_create("jawnos-lock", MFD_CLOEXEC);
	if (fd < 0) {
		char name[64];
		snprintf(name, sizeof(name), "/jawnos-lock-%d-%d",
			(int)getpid(), (int)(uintptr_t)s);
		shm_unlink(name);
		fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
		if (fd >= 0) {
			shm_unlink(name);
		}
	}
	if (fd < 0 || ftruncate(fd, size) < 0) {
		if (fd >= 0) close(fd);
		return -1;
	}
	void *pixels = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE,
		MAP_SHARED, fd, 0);
	if (pixels == MAP_FAILED) {
		close(fd);
		return -1;
	}
	struct wl_shm_pool *pool = wl_shm_create_pool(s->ui->shm, fd, size);
	if (pool == NULL) {
		munmap(pixels, (size_t)size);
		close(fd);
		return -1;
	}
	struct wl_buffer *buffer = wl_shm_pool_create_buffer(pool, 0,
		width, height, stride, WL_SHM_FORMAT_ARGB8888);
	wl_shm_pool_destroy(pool);
	if (buffer == NULL) {
		munmap(pixels, (size_t)size);
		close(fd);
		return -1;
	}
	s->buffer = buffer;
	s->pixels = pixels;
	s->pixels_size = (size_t)size;
	s->width = width;
	s->height = height;
	s->stride = stride;
	s->fd = fd;
	return 0;
}

static void lock_surface_handle_configure(void *data,
		struct ext_session_lock_surface_v1 *lock_surface,
		uint32_t serial, uint32_t width, uint32_t height) {
	struct lock_surface *s = data;
	ext_session_lock_surface_v1_ack_configure(lock_surface, serial);
	if (width == 0 || height == 0 || width > 8192 || height > 8192) {
		return;
	}
	if (s->buffer == NULL || s->width != (int)width
			|| s->height != (int)height) {
		destroy_surface_buffer(s);
		if (create_surface_buffer(s, (int)width, (int)height) < 0) {
			return;
		}
	}
	commit_surface(s);
	s->configured = true;
}

static const struct ext_session_lock_surface_v1_listener lock_surface_listener = {
	.configure = lock_surface_handle_configure,
};

static void create_lock_surface(struct lock_ui *ui, struct lock_output *out) {
	if (ui->lock == NULL || ui->compositor == NULL) {
		return;
	}
	struct lock_surface *s = calloc(1, sizeof(*s));
	if (s == NULL) {
		return;
	}
	s->ui = ui;
	s->output = out->wl_output;
	s->fd = -1;
	s->wl_surface = wl_compositor_create_surface(ui->compositor);
	if (s->wl_surface == NULL) {
		free(s);
		return;
	}
	s->lock_surface = ext_session_lock_v1_get_lock_surface(ui->lock,
		s->wl_surface, out->wl_output);
	ext_session_lock_surface_v1_add_listener(s->lock_surface,
		&lock_surface_listener, s);
	wl_list_insert(&ui->surfaces, &s->link);
}

static void redraw_all(struct lock_ui *ui) {
	struct lock_surface *s;
	wl_list_for_each(s, &ui->surfaces, link) {
		if (s->configured && s->buffer != NULL) {
			commit_surface(s);
		}
	}
	wl_display_flush(ui->display);
}

static void request_unlock(struct lock_ui *ui) {
	if (ui->unlock_sent) {
		return;
	}
	ui->unlock_sent = true;
	ui->run = false;
	if (ui->lock != NULL) {
		if (ui->locked) {
			ext_session_lock_v1_unlock_and_destroy(ui->lock);
		} else {
			ext_session_lock_v1_destroy(ui->lock);
		}
		ui->lock = NULL;
	}
	wl_display_flush(ui->display);
	/* The protocol asks for a sync so the server sees the request even as
	 * the client exits right after it. */
	wl_display_roundtrip(ui->display);
}

static void lock_handle_locked(void *data, struct ext_session_lock_v1 *lock) {
	(void)lock;
	struct lock_ui *ui = data;
	if (ui->unlock_sent) {
		return;
	}
	ui->locked = true;
	emit_line("locked");
}

static void lock_handle_finished(void *data,
		struct ext_session_lock_v1 *lock) {
	struct lock_ui *ui = data;
	if (ui->unlock_sent) {
		return;
	}
	ui->finish_seen = true;
	emit_line("finished");
	if (ui->locked) {
		ui->unlock_sent = true;
		ext_session_lock_v1_unlock_and_destroy(lock);
	} else {
		ext_session_lock_v1_destroy(lock);
	}
	ui->lock = NULL;
	ui->run = false;
	wl_display_flush(ui->display);
}

static const struct ext_session_lock_v1_listener lock_listener = {
	.locked = lock_handle_locked,
	.finished = lock_handle_finished,
};

static void emit_ask(struct lock_ui *ui) {
	if (ui->locked && !ui->unlock_sent) {
		emit_line("ask");
	}
}

static void keyboard_handle_keymap(void *data, struct wl_keyboard *keyboard,
		uint32_t format, int32_t fd, uint32_t size) {
	(void)data;
	(void)keyboard;
	(void)format;
	(void)size;
	if (fd >= 0) {
		close(fd);
	}
}

static void keyboard_handle_enter(void *data, struct wl_keyboard *keyboard,
		uint32_t serial, struct wl_surface *surface,
		struct wl_array *keys) {
	(void)data;
	(void)keyboard;
	(void)serial;
	(void)surface;
	(void)keys;
}

static void keyboard_handle_leave(void *data, struct wl_keyboard *keyboard,
		uint32_t serial, struct wl_surface *surface) {
	(void)data;
	(void)keyboard;
	(void)serial;
	(void)surface;
}

static void keyboard_handle_key(void *data, struct wl_keyboard *keyboard,
		uint32_t serial, uint32_t time, uint32_t key, uint32_t state) {
	(void)keyboard;
	(void)serial;
	(void)time;
	struct lock_ui *ui = data;
	/* KEY_ENTER 28, KEY_KPENTER 96, KEY_SPACE 57 (Linux evdev codes). */
	if (state == WL_KEYBOARD_KEY_STATE_PRESSED
			&& (key == 28 || key == 96 || key == 57)) {
		emit_ask(ui);
	}
}

static void keyboard_handle_modifiers(void *data,
		struct wl_keyboard *keyboard, uint32_t serial,
		uint32_t mods_depressed, uint32_t mods_latched,
		uint32_t mods_locked, uint32_t group) {
	(void)data;
	(void)keyboard;
	(void)serial;
	(void)mods_depressed;
	(void)mods_latched;
	(void)mods_locked;
	(void)group;
}

static void keyboard_handle_repeat_info(void *data,
		struct wl_keyboard *keyboard, int32_t rate, int32_t delay) {
	(void)data;
	(void)keyboard;
	(void)rate;
	(void)delay;
}

static const struct wl_keyboard_listener keyboard_listener = {
	.keymap = keyboard_handle_keymap,
	.enter = keyboard_handle_enter,
	.leave = keyboard_handle_leave,
	.key = keyboard_handle_key,
	.modifiers = keyboard_handle_modifiers,
	.repeat_info = keyboard_handle_repeat_info,
};

static void pointer_handle_enter(void *data, struct wl_pointer *pointer,
		uint32_t serial, struct wl_surface *surface, wl_fixed_t sx,
		wl_fixed_t sy) {
	(void)data;
	(void)pointer;
	(void)serial;
	(void)surface;
	(void)sx;
	(void)sy;
}

static void pointer_handle_leave(void *data, struct wl_pointer *pointer,
		uint32_t serial, struct wl_surface *surface) {
	(void)data;
	(void)pointer;
	(void)serial;
	(void)surface;
}

static void pointer_handle_motion(void *data, struct wl_pointer *pointer,
		uint32_t time, wl_fixed_t sx, wl_fixed_t sy) {
	(void)data;
	(void)pointer;
	(void)time;
	(void)sx;
	(void)sy;
}

static void pointer_handle_button(void *data, struct wl_pointer *pointer,
		uint32_t serial, uint32_t time, uint32_t button, uint32_t state) {
	(void)pointer;
	(void)serial;
	(void)time;
	(void)button;
	struct lock_ui *ui = data;
	if (state == WL_POINTER_BUTTON_STATE_PRESSED) {
		emit_ask(ui);
	}
}

static void pointer_handle_axis(void *data, struct wl_pointer *pointer,
		uint32_t time, uint32_t axis, wl_fixed_t value) {
	(void)data;
	(void)pointer;
	(void)time;
	(void)axis;
	(void)value;
}

static void pointer_handle_frame(void *data, struct wl_pointer *pointer) {
	(void)data;
	(void)pointer;
}

static void pointer_handle_axis_source(void *data,
		struct wl_pointer *pointer, uint32_t axis_source) {
	(void)data;
	(void)pointer;
	(void)axis_source;
}

static void pointer_handle_axis_stop(void *data, struct wl_pointer *pointer,
		uint32_t time, uint32_t axis) {
	(void)data;
	(void)pointer;
	(void)time;
	(void)axis;
}

static void pointer_handle_axis_discrete(void *data,
		struct wl_pointer *pointer, uint32_t axis, int32_t discrete) {
	(void)data;
	(void)pointer;
	(void)axis;
	(void)discrete;
}

static const struct wl_pointer_listener pointer_listener = {
	.enter = pointer_handle_enter,
	.leave = pointer_handle_leave,
	.motion = pointer_handle_motion,
	.button = pointer_handle_button,
	.axis = pointer_handle_axis,
	.frame = pointer_handle_frame,
	.axis_source = pointer_handle_axis_source,
	.axis_stop = pointer_handle_axis_stop,
	.axis_discrete = pointer_handle_axis_discrete,
};

static void seat_handle_capabilities(void *data, struct wl_seat *seat,
		uint32_t caps) {
	struct lock_ui *ui = data;
	if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && ui->keyboard == NULL) {
		ui->keyboard = wl_seat_get_keyboard(seat);
		wl_keyboard_add_listener(ui->keyboard, &keyboard_listener, ui);
	} else if (!(caps & WL_SEAT_CAPABILITY_KEYBOARD)
			&& ui->keyboard != NULL) {
		wl_keyboard_release(ui->keyboard);
		ui->keyboard = NULL;
	}
	if ((caps & WL_SEAT_CAPABILITY_POINTER) && ui->pointer == NULL) {
		ui->pointer = wl_seat_get_pointer(seat);
		wl_pointer_add_listener(ui->pointer, &pointer_listener, ui);
	} else if (!(caps & WL_SEAT_CAPABILITY_POINTER)
			&& ui->pointer != NULL) {
		wl_pointer_release(ui->pointer);
		ui->pointer = NULL;
	}
}

static void seat_handle_name(void *data, struct wl_seat *seat,
		const char *name) {
	(void)data;
	(void)seat;
	(void)name;
}

static const struct wl_seat_listener seat_listener = {
	.capabilities = seat_handle_capabilities,
	.name = seat_handle_name,
};

static void registry_handle_global(void *data, struct wl_registry *registry,
		uint32_t name, const char *interface, uint32_t version) {
	struct lock_ui *ui = data;
	if (strcmp(interface, wl_compositor_interface.name) == 0) {
		uint32_t bind_version = version < 4 ? version : 4;
		ui->compositor = wl_registry_bind(registry, name,
			&wl_compositor_interface, bind_version);
	} else if (strcmp(interface, wl_shm_interface.name) == 0) {
		ui->shm = wl_registry_bind(registry, name,
			&wl_shm_interface, 1);
	} else if (strcmp(interface, wl_seat_interface.name) == 0) {
		uint32_t bind_version = version < 5 ? version : 5;
		ui->seat = wl_registry_bind(registry, name,
			&wl_seat_interface, bind_version);
		wl_seat_add_listener(ui->seat, &seat_listener, ui);
	} else if (strcmp(interface, wl_output_interface.name) == 0) {
		struct lock_output *out = calloc(1, sizeof(*out));
		if (out == NULL) {
			return;
		}
		out->wl_output = wl_registry_bind(registry, name,
			&wl_output_interface, 1);
		if (out->wl_output == NULL) {
			free(out);
			return;
		}
		out->global_name = name;
		wl_list_insert(ui->outputs.prev, &out->link);
		if (ui->lock != NULL) {
			create_lock_surface(ui, out);
		}
	} else if (strcmp(interface,
			ext_session_lock_manager_v1_interface.name) == 0) {
		ui->lock_manager = wl_registry_bind(registry, name,
			&ext_session_lock_manager_v1_interface, 1);
	}
}

static void remove_lock_output(struct lock_ui *ui, struct lock_output *out) {
	struct lock_surface *s, *tmp;
	wl_list_for_each_safe(s, tmp, &ui->surfaces, link) {
		if (s->output != out->wl_output) {
			continue;
		}
		if (s->lock_surface != NULL) {
			ext_session_lock_surface_v1_destroy(s->lock_surface);
		}
		if (s->wl_surface != NULL) {
			wl_surface_destroy(s->wl_surface);
		}
		destroy_surface_buffer(s);
		wl_list_remove(&s->link);
		free(s);
	}
	wl_list_remove(&out->link);
	if (out->wl_output != NULL) {
		wl_output_destroy(out->wl_output);
	}
	free(out);
}

static void registry_handle_global_remove(void *data,
		struct wl_registry *registry, uint32_t name) {
	struct lock_ui *ui = data;
	(void)registry;
	struct lock_output *out, *tmp;
	wl_list_for_each_safe(out, tmp, &ui->outputs, link) {
		if (out->global_name == name) {
			remove_lock_output(ui, out);
			break;
		}
	}
}

static const struct wl_registry_listener registry_listener = {
	.global = registry_handle_global,
	.global_remove = registry_handle_global_remove,
};

static void handle_stdin_line(struct lock_ui *ui, const char *line) {
	if (strcmp(line, "unlock") == 0) {
		request_unlock(ui);
		return;
	}
	if (strncmp(line, "status ", 7) == 0) {
		snprintf(ui->status, sizeof(ui->status), "%s", line + 7);
		redraw_all(ui);
		return;
	}
	if (strcmp(line, "status") == 0) {
		ui->status[0] = '\0';
		redraw_all(ui);
		return;
	}
}

static void read_stdin(struct lock_ui *ui, char *buf, size_t *len,
		bool *open) {
	char chunk[2048];
	ssize_t got = read(STDIN_FILENO, chunk, sizeof(chunk));
	if (got > 0) {
		if (*len + (size_t)got >= 4096) {
			*len = 0;
		}
		memcpy(buf + *len, chunk, (size_t)got);
		*len += (size_t)got;
		char *start = buf;
		for (;;) {
			char *nl = memchr(start, '\n', buf + *len - start);
			if (nl == NULL) {
				break;
			}
			*nl = '\0';
			if (nl > start && nl[-1] == '\r') {
				nl[-1] = '\0';
			}
			handle_stdin_line(ui, start);
			start = nl + 1;
		}
		size_t left = (size_t)(buf + *len - start);
		if (left > 0 && start != buf) {
			memmove(buf, start, left);
		}
		*len = left;
	} else if (got == 0) {
		*open = false;
	}
}

static void signal_handler(int signum) {
	(void)signum;
	stop_signalled = 1;
}

static void print_usage(const char *prog) {
	fprintf(stderr, "usage: %s [--title TEXT] [--status TEXT] "
		"[--hint TEXT]\n", prog);
}

int main(int argc, char *argv[]) {
	struct lock_ui ui;
	memset(&ui, 0, sizeof(ui));
	wl_list_init(&ui.outputs);
	wl_list_init(&ui.surfaces);
	snprintf(ui.title, sizeof(ui.title), "The house is locked.");
	snprintf(ui.status, sizeof(ui.status),
		"Waiting for your fingerprint on another device.");
	snprintf(ui.hint, sizeof(ui.hint),
		"Press Enter or click to ask again.");

	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--title") == 0 && i + 1 < argc) {
			snprintf(ui.title, sizeof(ui.title), "%s", argv[++i]);
		} else if (strcmp(argv[i], "--status") == 0 && i + 1 < argc) {
			snprintf(ui.status, sizeof(ui.status), "%s", argv[++i]);
		} else if (strcmp(argv[i], "--hint") == 0 && i + 1 < argc) {
			snprintf(ui.hint, sizeof(ui.hint), "%s", argv[++i]);
		} else if (strcmp(argv[i], "--help") == 0
				|| strcmp(argv[i], "-h") == 0) {
			print_usage(argv[0]);
			return 0;
		} else {
			print_usage(argv[0]);
			return 2;
		}
	}

	signal(SIGPIPE, SIG_IGN);
	signal(SIGINT, signal_handler);
	signal(SIGTERM, signal_handler);

	ui.display = wl_display_connect(NULL);
	if (ui.display == NULL) {
		fprintf(stderr, "jawnos-lock-ui: cannot connect to Wayland: %s\n",
			strerror(errno));
		return 1;
	}
	ui.registry = wl_display_get_registry(ui.display);
	wl_registry_add_listener(ui.registry, &registry_listener, &ui);
	if (wl_display_roundtrip(ui.display) < 0) {
		fprintf(stderr, "jawnos-lock-ui: Wayland roundtrip failed\n");
		return 1;
	}
	if (ui.lock_manager == NULL || ui.compositor == NULL || ui.shm == NULL) {
		fprintf(stderr, "jawnos-lock-ui: the compositor does not support "
			"ext-session-lock-v1\n");
		return 1;
	}

	ui.lock = ext_session_lock_manager_v1_lock(ui.lock_manager);
	ext_session_lock_v1_add_listener(ui.lock, &lock_listener, &ui);
	struct lock_output *out;
	wl_list_for_each(out, &ui.outputs, link) {
		create_lock_surface(&ui, out);
	}
	ui.run = true;
	ui.stdin_open = true;
	char input[4096];
	size_t input_len = 0;
	int display_fd = wl_display_get_fd(ui.display);

	while (ui.run && !stop_signalled) {
		while (wl_display_prepare_read(ui.display) != 0) {
			if (wl_display_dispatch_pending(ui.display) < 0) {
				ui.run = false;
				break;
			}
		}
		if (!ui.run) {
			break;
		}
		wl_display_flush(ui.display);
		struct pollfd fds[2];
		nfds_t nfds = 1;
		fds[0].fd = display_fd;
		fds[0].events = POLLIN;
		fds[0].revents = 0;
		if (ui.stdin_open) {
			fds[1].fd = STDIN_FILENO;
			fds[1].events = POLLIN;
			fds[1].revents = 0;
			nfds = 2;
		}
		int ready = poll(fds, nfds, -1);
		if (ready < 0) {
			wl_display_cancel_read(ui.display);
			if (errno == EINTR) {
				continue;
			}
			break;
		}
		if (fds[0].revents & POLLIN) {
			if (wl_display_read_events(ui.display) < 0) {
				ui.run = false;
				break;
			}
		} else {
			wl_display_cancel_read(ui.display);
		}
		if (wl_display_dispatch_pending(ui.display) < 0) {
			ui.run = false;
			break;
		}
		if (nfds == 2 && (fds[1].revents & (POLLIN | POLLHUP))) {
			read_stdin(&ui, input, &input_len, &ui.stdin_open);
		}
	}

	if (!ui.unlock_sent && ui.lock != NULL) {
		if (!ui.locked) {
			ext_session_lock_v1_destroy(ui.lock);
			ui.lock = NULL;
			wl_display_flush(ui.display);
		}
		/* A locked client that exits without unlocking leaves the session
		 * locked on purpose: the compositor keeps the black frame. */
	}
	struct lock_surface *s, *tmp;
	wl_list_for_each_safe(s, tmp, &ui.surfaces, link) {
		if (s->lock_surface != NULL) {
			ext_session_lock_surface_v1_destroy(s->lock_surface);
		}
		if (s->wl_surface != NULL) {
			wl_surface_destroy(s->wl_surface);
		}
		destroy_surface_buffer(s);
		wl_list_remove(&s->link);
		free(s);
	}
	struct lock_output *out, *otmp;
	wl_list_for_each_safe(out, otmp, &ui.outputs, link) {
		remove_lock_output(&ui, out);
	}
	if (ui.keyboard != NULL) wl_keyboard_release(ui.keyboard);
	if (ui.pointer != NULL) wl_pointer_release(ui.pointer);
	if (ui.seat != NULL) wl_seat_destroy(ui.seat);
	if (ui.lock_manager != NULL) {
		ext_session_lock_manager_v1_destroy(ui.lock_manager);
	}
	if (ui.registry != NULL) wl_registry_destroy(ui.registry);
	if (ui.display != NULL) {
		wl_display_flush(ui.display);
		wl_display_disconnect(ui.display);
	}
	return ui.finish_seen ? 1 : 0;
}
