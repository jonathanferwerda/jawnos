/* Per-machine compositor configuration (outputs).
 *
 * The same "output NAME ..." lines the Sway session used are read from
 * $JAWNOS_COMPOSITOR_CONFIG_DIR, else $XDG_CONFIG_HOME/jawnos-compositor,
 * else $HOME/.config/jawnos-compositor: the `config` file and the
 * `config.d` files ending in `.conf` (sorted by name, later lines win):
 *
 *   output DP-3 mode 1366x768
 *   output DP-3 position 0 0
 *   output HDMI-1 position 1366 0
 *   output HDMI-1 scale 2
 *   output * enable
 *   output DP-3 disable
 */
#ifndef JAWNOS_CONFIG_H
#define JAWNOS_CONFIG_H

#include <stdbool.h>
#include <stddef.h>

struct jw_output_config {
	bool has_mode;
	int width;
	int height;
	bool has_position;
	int x;
	int y;
	bool has_scale;
	double scale;
	bool has_enabled;
	bool enabled;
};

bool jw_parse_output_mode_line(const char *line, char *name, size_t name_len,
	int *width, int *height);
bool jw_parse_output_line(const char *line, char *name, size_t name_len,
	struct jw_output_config *out);
void jw_config_dir(char *buf, size_t len);
bool jw_config_for_output(const char *output_name,
	struct jw_output_config *out);
bool jw_config_mode_for_output(const char *output_name, int *width, int *height);

#endif
