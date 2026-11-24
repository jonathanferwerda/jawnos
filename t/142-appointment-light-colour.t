# tests-for: lib/JawnOS/Domain/Contrast.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Log.pm
# covers:    A colour is the light face of an appointment and dark_colour the dark one. An app born
#            on a dark desktop stored that cut's own step as its colour, so a later light theme painted
#            its plates near-black. The light face now comes back from the dark cut's pair.
#            The press-time preview's app_colour_map carries the same pair and ink,
#            and app_window_places returns a pinned window's saved box.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojo::SQLite;

# The desktop's colour schemes ship a light and a dark cut with the same six-step
# ramp. An appointment's stored colour is the light face and dark_colour the dark
# one; dark_colour_for() maps a light step onto its dark pair. The reverse was
# missing, so an app whose colour was seeded while a dark cut was in charge (it
# took the step from that cut's ramp) stayed near-black on every later light
# theme - the phone report "the appointments look like a dark theme".

# --- the light pair of a dark step ------------------------------------------
is( &subs::light_colour_for('#1a1f27'), '#eef2f7',
	'Nord Dark step 0 comes back as Nord light step 0' );
is( &subs::light_colour_for('#394658'), '#a7b8d0',
	'Nord Dark step 3 comes back as Nord light step 3' );

# --- a colour that already is the light face is left alone ------------------
is( &subs::light_colour_for('#eef2f7'), '#eef2f7', 'a light scheme step is unchanged' );
is( &subs::light_colour_for('#6e6e73'), '#6e6e73',
	'a step both cuts share (Graphite last) is not mistaken for a dark one' );
is( &subs::light_colour_for('#123456'), '#123456',
	'a hand-picked colour no scheme knows is untouched' );
is( &subs::light_colour_for(undef), undef, 'no colour, no change' );

# --- the pair ---------------------------------------------------------------
my ($light, $dark) = &subs::appointment_colours('#394658', '#374456');
is( $light, '#a7b8d0', 'a dark-cut colour becomes the light face' );
is( $dark, '#394658', 'and the stored colour it replaced is the dark face' );

($light, $dark) = &subs::appointment_colours('#dba0c4', undef);
is( $light, '#dba0c4', 'a real light face is kept' );
is( $dark, &subs::dark_colour_for('#dba0c4'), 'its dark face is still derived' );

($light, $dark) = &subs::appointment_colours('#dba0c4', '#a03d79');
is( $dark, '#a03d79', 'a row that already names its dark face keeps it' );

# --- the settings getter hands both faces to every render -------------------
my $sandbox = JawnOSTest::sandbox();
my $dbfile  = "$sandbox/appointment-light-colour.db";
my $sql     = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db      = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(), database => $dbfile, db => $db,
	dbh => $db->dbh, sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
};
$subs::say_quiet = 1;

my $now = &subs::rightNow();
my $add = sub {
	my ($app, $setting, $value) = @_;
	$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
		'row-' . $app . '-' . $setting, $app, $setting, 'computer', $value, $now);
};
$add->('demotown_appt', 'uuid', 'u-demotown');
$add->('demotown_appt', 'colour', '#394658');
$add->('demotown_appt', 'dark_colour', '#374456');
$add->('free_appt', 'uuid', 'u-free');
$add->('free_appt', 'colour', '#dba0c4');
$add->('pinned_appt', 'place', 'lock');
$add->('pinned_appt', 'dimensions', '{"left":40,"top":50,"width":500,"height":600,"vw":1366,"vh":703}');
$add->('tiled_appt', 'place', 'tile');
$add->('tiled_appt', 'dimensions', '{"left":10,"top":20,"width":400,"height":500,"vw":1366,"vh":703}');
$add->('broken_appt', 'place', 'lock');
$add->('broken_appt', 'dimensions', 'not json');

my $demotown = &subs::settings_grabber({ app => 'demotown_appt' });
is( $demotown->{'colour'}, '#a7b8d0',
	'the settings getter paints a light desk with the light pair' );
is( $demotown->{'dark_colour'}, '#394658',
	'and a dark desk with the colour the row stored' );

my $free = &subs::settings_grabber({ app => 'free_appt' });
is( $free->{'colour'}, '#dba0c4', 'a light appointment keeps its colour' );
is( $free->{'dark_colour'}, &subs::dark_colour_for('#dba0c4'),
	'and gets the usual derived dark face' );

# --- the press-time preview's map carries the same pair ----------------------
# a colour only another device class holds is adopted onto this one, so the
# real window's settings_grabber and the preview read the same value
$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
	'row-house_appt-colour', 'house_appt', 'colour', 'phone', '#abcdef', $now);
my $colour_map = &subs::app_colour_map([]);
my $adopted = $db->query('select value from settings where app=? and setting=? and device=?',
	'house_appt', 'colour', 'computer')->hash;
is( $colour_map->{'house_appt'}->{'colour'}, '#abcdef',
	'a house-only colour reaches the preview map' );
is( $adopted->{'value'}, '#abcdef',
	'and is adopted onto this device for the real window' );
is( $colour_map->{'demotown_appt'}->{'colour'}, '#a7b8d0',
	'the preview map normalises a dark-born colour to its light face' );
is( $colour_map->{'demotown_appt'}->{'dark'}, '#394658',
	'and keeps the stored dark face' );
is( $colour_map->{'demotown_appt'}->{'ink'}, &subs::contrast_ink('#a7b8d0'),
	'with the contrast ink the real navbar uses' );
is( $colour_map->{'demotown_appt'}->{'dark_ink'}, &subs::contrast_ink('#394658'),
	'and the dark face\'s ink' );
is( $colour_map->{'free_appt'}->{'colour'}, '#dba0c4',
	'a light appointment keeps its colour in the preview map' );
is( $colour_map->{'free_appt'}->{'dark'}, &subs::dark_colour_for('#dba0c4'),
	'and its derived dark face' );

# --- a caller that names its apps gets only those ----------------------------
# The manager page asks for its windows, and the house carries a colour for
# every gallery track too: the whole map was 123KB of a 214KB page.
my $named_map = &subs::app_colour_map(['demotown_appt']);
is( $named_map->{'demotown_appt'}->{'colour'}, '#a7b8d0',
	'a named app is in the map');
ok( !exists $named_map->{'free_appt'},
	'an app the caller did not name is left out' );
ok( !exists $named_map->{'house_appt'},
	'and an unrelated house-only colour is not shipped with it' );
# The desk's own lists still get their colours: gallery, folders and music are
# in the named set, so their press previews keep the real navbar paint.
my $container_map = &subs::app_colour_map([qw(gallery folders music)]);
ok( exists $container_map->{$_}, "$_ keeps its colour in a named map" )
	for qw(gallery folders music);
ok( !exists $container_map->{'demotown_appt'},
	'and an app not named is still left out' );

# --- pinned places ----------------------------------------------------------
my $places = &subs::app_window_places();
is( $places->{'pinned_appt'}->{'left'}, 40, 'a pinned window place keeps its left' );
is( $places->{'pinned_appt'}->{'top'}, 50, 'and its top' );
is( $places->{'pinned_appt'}->{'width'}, 500, 'and its width' );
is( $places->{'pinned_appt'}->{'height'}, 600, 'and its height' );
is( $places->{'pinned_appt'}->{'vw'}, 1366, 'with the screen it was saved on' );
is( $places->{'pinned_appt'}->{'vh'}, 703, 'on both axes' );
ok( !exists $places->{'tiled_appt'}, 'a tiled window is not in the roster' );
ok( !exists $places->{'broken_appt'}, 'a pinned window with no readable box is left out' );

# --- a machine app's place and its box may live on different devices --------
# Music is a machine app: settings_grabber reads the machine's own row, then
# fills the keys it has not written from the device class. The press preview
# has to pair those two rows the same way, or the window opens at its anchor
# while the prediction cascades.
{
	local $gb::signatorial = 'machine-place-test';
	local @gb::machine_setting_apps = ('music_split');
	my $machine = &subs::setting_machine_device();
	$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
		'row-music_split-place', 'music_split', 'place', 'computer', 'lock', $now);
	$db->query('insert into settings (uuid, app, setting, device, value, server_time) values (?,?,?,?,?,?)',
		'row-music_split-dimensions', 'music_split', 'dimensions', $machine,
		'{"left":700,"top":44,"width":700,"height":809,"vw":1400,"vh":900}', $now + 1);
	my $split = &subs::app_window_places();
	is( $split->{'music_split'}->{'left'}, 700,
		'a machine app pairs its class place with the box on its machine row' );
	is( $split->{'music_split'}->{'height'}, 809, 'and keeps the saved box' );
}

# --- the appointment viewer reads the same pair -----------------------------
my $root = root();
my $log  = read_file("$root/lib/JawnOS/Domain/Log.pm");
like( $log, qr/&subs::appointment_colours\(/,
	'the appointment viewer normalises the pair with the shared helper' );
unlike( $log, qr/\$appts->\{\$a->\{'app'\}\}->\{'setting'\}->\{'dark_colour'\} = &subs::dark_colour_for\(/,
	'the viewer no longer derives the dark face alone' );

# --- the gate and denial background follows the theme's light line ----------
# The old fallback drew every channel above 130, which is a bright page even
# when the house is dark. The gate/denial helper keeps the random page but
# takes the dark side of the line, and a theme palette still supplies the hue.
{
	local *subs::theme_palette = sub { () };
	local *subs::theme_state = sub { (1, '', '', {}, '', 0) };
	local *subs::theme_is_dark = sub { 1 };
	for my $n (1..20) {
		my $c = &subs::random_background_colour();
		like( $c, qr/^[0-9a-f]{6}$/, "dark gate background $n is six hex digits" );
		my ($r, $g, $b) = map { hex } ($c =~ /(..)(..)(..)/);
		ok( $r < 131 && $g < 131 && $b < 131, "dark theme keeps $c dark" );
	}
}
{
	local *subs::theme_palette = sub { () };
	local *subs::theme_state = sub { (0, '', '', {}, '', 0) };
	local *subs::theme_is_dark = sub { 0 };
	for my $n (1..20) {
		my $c = &subs::random_background_colour();
		my ($r, $g, $b) = map { hex } ($c =~ /(..)(..)(..)/);
		ok( $r > 130 && $g > 130 && $b > 130, "light theme keeps $c bright" );
	}
}
{
	local *subs::theme_palette = sub { ('#eef2f7') };
	local *subs::theme_is_dark = sub { 1 };
	my $expect = &subs::dark_surface_colour('#eef2f7');
	$expect =~ s/^#//;
	is( &subs::random_background_colour(), $expect,
		'a configured palette supplies the hue, darkened for a dark theme' );
}

done_testing();
