# tests-for: lib/JawnOS/Domain/Desk.pm templates/layouts/manager.html.ep lib/JawnOS/Domain/Loader.pm
# covers:    the manager layout's one server-side bootstrap. Desk::desk_bootstrap
#            builds the settings/static pieces once and reuses them until the
#            stamp (version, code, app roster, settings aggregate, config thumb)
#            moves; the theme-dependent values are recomputed per call. The
#            refresh probe file is read behind its own mtime:size cache, with the
#            same endpoint/device validation as before. The layout itself no
#            longer re-runs the helpers or opens the probe file inline.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);
use RepoSource;

require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	desk_bootstrap desk_bootstrap_forget desk_bootstrap_stamp
	desk_bootstrap_stable desk_refresh_probe
);

my $root = repo_root();

# --- loader registration ----------------------------------------------------
for my $name (qw(desk_bootstrap desk_bootstrap_forget desk_bootstrap_stamp desk_bootstrap_stable desk_refresh_probe)) {
	ok(subs::provides($name), "$name is registered in the domain loader");
}

# --- the layout calls the bootstrap, not the helpers ------------------------
my $layout = read_file("$root/templates/layouts/manager.html.ep");
like($layout, qr/\Q&subs::desk_bootstrap()\E/, 'the layout builds one desk bootstrap');
like($layout, qr/\Q&subs::desk_refresh_probe()\E/, 'the layout reads the probe through its cache');
for my $helper (qw(tax_catalog store_tax_settings app_colour_map app_window_places workspace_house_read cursor_css machine_hostname)) {
	unlike($layout, qr/&subs::$helper\s*\(/, "the layout no longer calls $helper directly");
}
unlike($layout, qr/open\(my \$pf, '<', \$probe_file\)/, 'the probe file is not opened inline');

# --- the probe file is read behind its own stat thumb -----------------------
{
	my $dir   = tempdir(CLEANUP => 1);
	my $probe = "$dir/refresh_probe";
	local *subs::home = sub { $probe };
	local %subs::desk_probe_file_cache = ();

	my $missing = subs::desk_refresh_probe();
	is($missing->{'endpoint'}, '', 'a missing probe file has no endpoint');
	is($missing->{'device'}, '', 'and no device label');

	open(my $fh, '>', $probe) or die "$probe: $!";
	print $fh "https://collector.example/probe\nhandheld-1\n";
	close $fh;

	my $first = subs::desk_refresh_probe();
	is($first->{'endpoint'}, 'https://collector.example/probe', 'the endpoint is read from the file');
	is($first->{'device'}, 'handheld-1', 'and the device label');
	is(subs::desk_refresh_probe(), $first, 'an unchanged file is served from the stat cache');

	open(my $bad, '>', $probe) or die "$probe: $!";
	print $bad "ftp://not-http\nbad device!\n";
	close $bad;
	utime(time - 10, time - 10, $probe);

	my $invalid = subs::desk_refresh_probe();
	isnt($invalid, $first, 'a changed file is re-read');
	is($invalid->{'endpoint'}, '', 'a non-http endpoint is refused');
	is($invalid->{'device'}, '', 'an invalid device label is refused');
}

# --- the stable build wires every helper once -------------------------------
{
	my %misc = (
		ui_zoom              => '110',
		corner_radius        => '15',
		window_effects       => 'light',
		indexed_windows      => 'all',
		dock_position        => 'top',
		taskbar_position     => 'top',
		search_placement     => 'taskbar',
		start_button_side    => 'left',
		dock_icons           => 'hidden',
		dock_transparent     => 'on',
		dock_windows         => 'off',
		taskbar_height       => '50',
		navbar_height        => '40',
		window_border        => '0',
		window_border_colour => '#abcabc',
		button_border        => '0',
		button_border_colour => '#defdef',
		clothesline_height   => '60',
		clothesline_on       => 'off',
		windows_cover_clotheslines => 'on',
		clock_format         => '12',
		clock_timezone       => 'America/Toronto',
		clock_notifications  => 'off',
		dock_pins            => '{"left":[{"app":"music"}]}',
		shell_layout         => '{"workspaces":[{"id":"w1"}]}',
		taskbar_order        => '{"taskbar":["music"]}',
		taskbar_window_order => '["music"]',
		taskbar_autohide     => 'on',
	);
	local *subs::misc_setting = sub { my ($key) = @_; return $misc{$key} };
	local *subs::setting_grabber = sub {
		my ($opt) = @_;
		my ($app, $setting) = ($opt->{'app'}, $opt->{'setting'});
		return 'on'      if $app eq 'health'  && $setting eq 'guide_weather_clothes';
		return '1.13'    if $app eq 'me'      && $setting eq 'tax';
		return '1.05'    if $app eq 'me'      && $setting eq 'sales_tax';
		return '.03'     if $app eq 'keyboard' && $setting eq 'trackpad_sensitivity';
		return '.5'      if $app eq 'keyboard' && $setting eq 'clothesline_sensitivity';
		return 'checked' if $app eq 'keyboard' && $setting eq 'appt_walkman_global';
		return undef;
	};
	local *subs::language = sub { 'fr' };
	local *subs::language_dir = sub { 'ltr' };
	local *subs::lang_js = sub { '{"hello":"bonjour"}' };
	local *subs::ai_model_favourites = sub { [ 'model-a', 'model-b' ] };
	local *subs::code_revision = sub { { parts => { js => 'J' }, commit => 'C', fingerprint => 'F' } };
	local *subs::config_reader = sub { { ws_multiplex => 1 } };
	local *subs::tax_catalog = sub { [ { code => 'HST', name => 'HST', rate => 13 } ] };
	local *subs::store_tax_settings = sub { { enabled => 1, default_codes => ['HST'], catalog => [], countries => ['CA'] } };
	local *subs::cash_rounding_setting = sub { { setting => 'auto', home_currency => 'CAD', step => 0.05 } };
	local *subs::machine_hostname = sub { 'testhost' };
	local *subs::workspace_house_read = sub { [ { id => 'desk-1' } ] };
	local *subs::app_colour_map = sub { { alpha => { colour => '#111111' } } };
	local *subs::app_window_places = sub { { alpha => { left => 1, top => 2 } } };
	local *subs::accessibility_assist_for = sub { { text_size => 'on', contrast => 'off', reduced_motion => 'on' } };
	local *subs::signatorial_designer = sub { 'sig-1' };
	local *subs::cursor_css = sub { 'CURSOR-CSS' };

	local $gb::known_appts = { alpha => 1, beta => 1 };
	local %Manager::manager_app_scripts = ( alpha => ['a.js'] );
	local %Manager::manager_app_entry = ( alpha => 'a' );
	local %Manager::manager_toggle_apps = ( alpha => 'x' );
	local @subs::colour_scheme_order = ('one');
	local %subs::colour_schemes = ( one => [ 'a', 'b', '#222222', '#333333' ] );

	my $b = subs::desk_bootstrap_stable();

	is($b->{'language'}, 'fr', 'language is read once');
	is($b->{'language_dir'}, 'ltr', 'and its direction');
	is($b->{'lang_js'}, '{"hello":"bonjour"}', 'the JS catalog rides along');
	is($b->{'ui_zoom'}, '110', 'the zoom setting');
	is($b->{'guide_weather'}, 1, 'the Guide weather switch is normalised to 1/0');
	is($b->{'ai_model_favourites_json'}, encode_json([ 'model-a', 'model-b' ]), 'the starred models are pre-encoded');
	is($b->{'page_parts_json'}, encode_json({ js => 'J' }), 'the page parts are pre-encoded');
	is($b->{'page_revision'}, 'C', 'the revision prefers the commit');
	is($b->{'ws_multiplex'}, 'true', 'the multiplex flag is a JS literal');
	is($b->{'tax'}, '1.13', 'the tax multiplier');
	is($b->{'sales_tax'}, '1.05', 'and the sales tax');
	is($b->{'tax_catalog_json'}, encode_json([ { code => 'HST', name => 'HST', rate => 13 } ]), 'the tax catalog is pre-encoded');
	is($b->{'store_tax_json'}, encode_json({ enabled => 1, default_codes => ['HST'], catalog => [], countries => ['CA'] }), 'the store tax settings are pre-encoded');
	is($b->{'cash_rounding_json'}, encode_json({ setting => 'auto', home_currency => 'CAD', step => 0.05 }), 'the cash rounding is pre-encoded');
	is($b->{'trackpad_sensitivity'}, '.03', 'the keyboard damping');
	is($b->{'clothesline_sensitivity'}, '.5', 'and the clothesline damping');
	is($b->{'corner_misc'}, '15', 'the Misc corner slider');
	is($b->{'window_effects_level'}, 'light', 'the window effects level');
	is($b->{'indexed_windows'}, 'all', 'the indexed-window policy');
	is($b->{'machine_hostname'}, 'testhost', 'the machine name');
	is($b->{'machine_hostname_json'}, encode_json('testhost'), 'encoded for the page');
	is($b->{'bar'}{'dock_position'}, 'top', 'the bar reads its settings once');
	is($b->{'bar'}{'appt_walkman_global'}, 'checked', 'the walkman tick');
	is($b->{'bar'}{'windows_cover_clotheslines'}, 'on', 'the per-device clothesline cover switch');
	is_deeply(decode_json($b->{'bar'}{'dock_pins_json'}), { left => [ { app => 'music' } ] }, 'dock pins are JSON');
	is($b->{'bar'}{'house_workspace_json'}, encode_json([ { id => 'desk-1' } ]), 'the house desks are JSON');
	is($b->{'builtin_apps_json'}, encode_json({ alpha => 1, beta => 1 }), 'the built-in app set');
	is($b->{'app_colours_json'}, encode_json({ alpha => { colour => '#111111' } }), 'the app colour map is pre-encoded');
	is($b->{'app_places_json'}, encode_json({ alpha => { left => 1, top => 2 } }), 'the pinned places are pre-encoded');
	is($b->{'app_scripts_json'}, encode_json({ alpha => ['a.js'] }), 'the app script map');
	is($b->{'app_entry_json'}, encode_json({ alpha => 'a' }), 'the app entry map');
	is($b->{'toggle_apps_json'}, encode_json({ alpha => 'x' }), 'the toggle app map');
	is($b->{'colour_windows_json'}, encode_json({ '#222222' => '#333333' }), 'the curated window shades');
	is_deeply($b->{'assist'}, { text_size => 'on', contrast => 'off', reduced_motion => 'on' }, 'the accessibility assist values');
	is($b->{'cursor_css'}, 'CURSOR-CSS', 'the cursor sheet');
}

# --- the bootstrap caches the stable half, the theme stays live ------------
{
	subs::desk_bootstrap_forget();
	my $stamp = 'A';
	my $stable_calls = 0;
	my $fresh_calls  = 0;

	local *subs::desk_bootstrap_stamp = sub { $stamp };
	local *subs::desk_bootstrap_stable = sub {
		$stable_calls++;
		return {
			stable => 'one',
			bar    => { dock_position => 'bottom' },
			assist => { text_size => 'off' },
		};
	};
	local *subs::active_theme_bundle = sub {
		$fresh_calls++;
		return {
			slug => 'themed', font => 'Serif', corner => '9', custom => 1,
			panel => 'p', panel_2 => 'p2', window => 'w', line => 'l', ink => 'i', ink_muted => 'im',
		};
	};
	local *subs::corner_radius = sub { 9 };
	local *subs::texture_name = sub { 'soft' };
	local *subs::icon_set = sub { 'glyphs' };
	local *subs::cursor_set = sub { 'pointers' };
	local *subs::theme_signature = sub { 'SIG' };
	local *subs::theme_base_signature = sub { 'BASE' };
	local *subs::active_manager_background = sub { ( '#000000', '' ) };
	local *subs::theme_is_dark = sub { 1 };
	local *subs::theme_panel_css = sub { 'PANEL-CSS' };
	local *subs::setting_grabber = sub { 'FONT' };

	my $a = subs::desk_bootstrap();
	is($a->{'stable'}, 'one', 'the stable half is returned');
	is($stable_calls, 1, 'the stable builder runs on a miss');
	is($fresh_calls, 1, 'and the theme is read once');
	is($a->{'texture'}, 'soft', 'the theme-dependent texture');
	is($a->{'theme_dark'}, 1, 'the dark-face flag');
	is($a->{'theme_base_sig'}, 'BASE', 'the stable base signature');
	is($a->{'title_font'}, 'Serif', 'the theme font wins over the Misc setting');
	is(decode_json($a->{'theme_chrome_json'})->{'panel'}, 'p', 'the custom chrome is pre-encoded');

	my $b = subs::desk_bootstrap();
	is($stable_calls, 1, 'an unchanged stamp reuses the stable build');
	is($fresh_calls, 2, 'but the theme is recomputed for the new request');
	is($b->{'stable'}, 'one', 'and the stable values survive');

	$stamp = 'B';
	subs::desk_bootstrap();
	is($stable_calls, 2, 'a moved stamp rebuilds the stable half');

	subs::desk_bootstrap_forget();
}

done_testing();
