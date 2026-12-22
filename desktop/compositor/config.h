/* Per-machine compositor configuration (output modes).
 *
 * The same "output NAME mode WxH" line the Sway session used is read from
 * $JAWNOS_COMPOSITOR_CONFIG_DIR, else $XDG_CONFIG_HOME/jawnos-compositor,
 * else $HOME/.config/jawnos-compositor: the `config` file and the
 * `config.d` files ending in `.conf`.
 */
#ifndef JAWNOS_CONFIG_H
#define JAWNOS_CONFIG_H

#include <stdbool.h>
#include <stddef.h>

bool jw_parse_output_mode_line(const char *line, char *name, size_t name_len,
	int *width, int *height);
void jw_config_dir(char *buf, size_t len);
bool jw_config_mode_for_output(const char *output_name, int *width, int *height);

#endif
