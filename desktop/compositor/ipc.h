/* The JawnOS compositor's window-control socket.
 *
 * One newline request per connection, one JSON line response. The socket is
 * user-only (0600) and its path comes from JAWNOS_COMPOSITOR_SOCKET, then
 * XDG_RUNTIME_DIR/jawnos-compositor.sock. The policy stays in wm.c; main.c
 * supplies the action callbacks that reach the wlroots toplevels.
 */
#ifndef JAWNOS_IPC_H
#define JAWNOS_IPC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <wayland-server-core.h>
#include "wm.h"
#include "config.h"

struct jw_ipc;

#define JW_IPC_OUTPUT_NAME_MAX 64
#define JW_IPC_OUTPUT_MODES_MAX 512

struct jw_output_row {
	char name[JW_IPC_OUTPUT_NAME_MAX];
	int x, y, width, height;
	int mode_width, mode_height;
	double scale;
	char transform[24];
	bool enabled;
	char modes[JW_IPC_OUTPUT_MODES_MAX];
};

struct jw_ipc_ops {
	void *data;
	bool (*focus)(void *data, uint32_t id);
	bool (*close)(void *data, uint32_t id);
	bool (*fullscreen)(void *data, uint32_t id);
	bool (*floating)(void *data, uint32_t id);
	bool (*minimize)(void *data, uint32_t id, bool minimized);
	bool (*move)(void *data, uint32_t id, int x, int y, int w, int h);
	bool (*desk)(void *data, uint32_t desk);
	bool (*cycle)(void *data, int direction);
	bool (*snapshot)(void *data, uint32_t id, const char *path, int scale,
		int *width, int *height, int *origin_x, int *origin_y,
		char *err, size_t errlen);
	bool (*screenshot)(void *data, const char *path, const char *output,
		int *width, int *height, int *origin_x, int *origin_y,
		char *err, size_t errlen);
	bool (*dpms)(void *data, bool on);
	bool (*background_colour)(void *data, const char *colour,
		char *err, size_t errlen);
	bool (*background_image)(void *data, const char *path,
		const char *colour, int *width, int *height,
		char *err, size_t errlen);
	bool (*page_clear)(void *data);
	bool (*page_set)(void *data, const char *id, const char *app,
		uint32_t desk, int x, int y, int w, int h, uint64_t stack,
		bool visible, const char *title);
	bool (*page_focus)(void *data, const char *id);
	bool (*page_snapshot)(void *data, const char *id, const char *path,
		int scale, int *width, int *height, int *origin_x, int *origin_y,
		char *err, size_t errlen);
	bool (*outputs)(void *data, struct jw_output_row *rows, size_t max,
		size_t *count);
	bool (*output_mode)(void *data, const char *name, int width, int height,
		int *applied_width, int *applied_height, char *err, size_t errlen);
	bool (*output_scale)(void *data, const char *name, double scale,
		double *applied_scale, char *err, size_t errlen);
	bool (*output_transform)(void *data, const char *name,
		jw_output_transform transform, jw_output_transform *applied,
		char *err, size_t errlen);
	bool (*output_enable)(void *data, const char *name, bool enabled,
		char *err, size_t errlen);
};

void jw_ipc_default_socket_path(char *buf, size_t len);
struct jw_ipc *jw_ipc_create(struct wl_display *display, jw_wm *wm,
	const struct jw_ipc_ops *ops, const char *socket_path);
void jw_ipc_destroy(struct jw_ipc *ipc);

#endif
