/* Input settings read from the Sway session's config.
 *
 * The compositor reads the same `input "<selector>" { ... }` blocks the Sway
 * fallback uses from ~/.config/sway/config and its config.d/ so keyboard
 * layouts and pointer/touchpad settings keep one home per machine. This
 * module is pure (no wlroots, no libinput): it parses the text and matches
 * rules to a device name/type; main.c applies the result.
 */
#ifndef JAWNOS_INPUT_CONFIG_H
#define JAWNOS_INPUT_CONFIG_H

#include <stdbool.h>
#include <stddef.h>

#define JW_INPUT_MAX_RULES 32
#define JW_INPUT_TEXT_MAX 96
#define JW_INPUT_OPTIONS_MAX 256

typedef enum jw_accel_profile {
	JW_ACCEL_UNSET = 0,
	JW_ACCEL_ADAPTIVE,
	JW_ACCEL_FLAT,
} jw_accel_profile;

typedef enum jw_click_method {
	JW_CLICK_UNSET = 0,
	JW_CLICK_NONE,
	JW_CLICK_BUTTON_AREAS,
	JW_CLICK_CLICKFINGER,
} jw_click_method;

typedef enum jw_scroll_method {
	JW_SCROLL_UNSET = 0,
	JW_SCROLL_NONE,
	JW_SCROLL_TWO_FINGER,
	JW_SCROLL_EDGE,
	JW_SCROLL_ON_BUTTON_DOWN,
} jw_scroll_method;

typedef struct jw_input_rule {
	char selector[JW_INPUT_TEXT_MAX];
	bool xkb_layout_set;
	char xkb_layout[JW_INPUT_TEXT_MAX];
	bool xkb_variant_set;
	char xkb_variant[JW_INPUT_TEXT_MAX];
	bool xkb_options_set;
	char xkb_options[JW_INPUT_OPTIONS_MAX];
	bool tap_set;
	bool tap;
	bool natural_scroll_set;
	bool natural_scroll;
	bool left_handed_set;
	bool left_handed;
	bool dwt_set;
	bool dwt;
	bool middle_emulation_set;
	bool middle_emulation;
	bool accel_profile_set;
	jw_accel_profile accel_profile;
	bool click_method_set;
	jw_click_method click_method;
	bool scroll_method_set;
	jw_scroll_method scroll_method;
	bool pointer_accel_set;
	double pointer_accel;
} jw_input_rule;

typedef struct jw_input_config {
	jw_input_rule rules[JW_INPUT_MAX_RULES];
	size_t count;
	bool repeat_rate_set;
	int repeat_rate;
	bool repeat_delay_set;
	int repeat_delay;
} jw_input_config;

void jw_input_config_init(jw_input_config *cfg);

/* Parse the sway `input ...` statements and the top-level repeat_rate /
 * repeat_delay commands from config text. Returns the number
 * of rules added; existing rules are kept and new ones appended. */
size_t jw_input_config_parse_text(jw_input_config *cfg, const char *text);

/* Load the per-machine Sway config: $JAWNOS_SWAY_CONFIG when set, else
 * $XDG_CONFIG_HOME/sway/config (or $HOME/.config/sway/config) followed by
 * every non-hidden file in its config.d/. Missing files are not an error. */
bool jw_input_config_load(jw_input_config *cfg);

bool jw_input_selector_matches(const char *selector, const char *name,
	const char *type);

/* Merge every matching rule (in file order) into out. Sway's type:pointer
 * selector also matches a touchpad (both are pointer devices). */
void jw_input_config_match(const jw_input_config *cfg, const char *name,
	const char *type, jw_input_rule *out);

#endif
