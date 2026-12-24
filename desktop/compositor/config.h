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
 *   output HDMI-1 transform 90
 *   output * enable
 *   output DP-3 disable
 */
#ifndef JAWNOS_CONFIG_H
#define JAWNOS_CONFIG_H

#include <stdbool.h>
#include <stddef.h>

typedef enum jw_output_transform {
	JW_TRANSFORM_UNSET = 0,
	JW_TRANSFORM_NORMAL,
	JW_TRANSFORM_90,
	JW_TRANSFORM_180,
	JW_TRANSFORM_270,
	JW_TRANSFORM_FLIPPED,
	JW_TRANSFORM_FLIPPED_90,
	JW_TRANSFORM_FLIPPED_180,
	JW_TRANSFORM_FLIPPED_270,
} jw_output_transform;

struct jw_output_config {
	bool has_mode;
	int width;
	int height;
	bool has_position;
	int x;
	int y;
	bool has_scale;
	double scale;
	bool has_transform;
	jw_output_transform transform;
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
bool jw_output_transform_from_string(const char *text,
	jw_output_transform *out);
const char *jw_output_transform_name(jw_output_transform transform);

#endif
