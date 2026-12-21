# tests-for: lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Contrast.pm perl/subroutines.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_display_app.pm lib/JawnOS/Controller/manager_configure3.pm lib/JawnOS/Manager/Part13.pm lib/JawnOS/Routes/manager_display_app.pm lib/JawnOS/Manager/Core1_tables_hooks.pm lib/JawnOS/Routes.pm lib/JawnOS/Controller/manager_misc6.pm templates/apps/display.html.ep templates/display/device_picker.html.ep templates/configure/misc_setting_list.html.ep templates/padlock.html.ep templates/start_menu/start_menu.html.ep public/js/manager/display.js public/js/manager/display/ public/js/chunks/backgroundprinter.js public/js/manager/desk.js public/js/screensaver.js public/js/manager/manager/07_timeshift.js public/images/wallpapers/ perl/help/topics_apps.pl perl/help/topics_features.pl
# covers:    The Display app: a misc setting reads the device row first, then its
#            class, then the house row; the wallpaper catalog and pick; and the
#            route, help, menu and script wiring.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

my $repo = root();

# A value shaped like a machine's signatorial (16 lower-case hex), so the
# precedence test does not depend on this checkout's identity files.
my $ME = 'aaaaaaaaaaaaaaaa';
my $CLASS = &subs::device_setter();
ok(defined $CLASS && length $CLASS, 'the machine reports its device class');

# --- misc_setting: the device row first, then the class, then all -----------
&subs::setting_setter({ app => 'misc', setting => 'display_probe', value => 'house', device => 'all' });
is(&subs::misc_setting('display_probe', $ME), 'house',
	'a machine with no row of its own reads the house row');

&subs::setting_setter({ app => 'misc', setting => 'display_probe', value => 'class', device => $CLASS });
is(&subs::misc_setting('display_probe', $ME), 'class',
	'a machine with no row of its own reads its class');

&subs::setting_setter({ app => 'misc', setting => 'display_probe', value => 'mine', device => $ME });
is(&subs::misc_setting('display_probe', $ME), 'mine',
	'the machine row shadows its class and the house row');

is(&subs::misc_setting('display_probe', $CLASS), 'class',
	'an explicit class ignores a machine row and falls through to all');
is(&subs::misc_setting('display_probe', 'all'), 'house',
	'an explicit all reads the house row');
ok(!defined &subs::misc_setting('display_probe_missing', $ME),
	'an unset setting is undef, never the class value');

# --- the still catalog ------------------------------------------------------
my $landscapes = &subs::wallpaper_landscapes();
my @photos = grep { ($_->{'group'} // '') eq 'landscape' } @{$landscapes};
my @new    = grep { ($_->{'group'} // '') eq 'photo' } @{$landscapes};
my @art    = grep { ($_->{'group'} // '') eq 'art' } @{$landscapes};
is(scalar @photos, 15, 'the manifest names the fifteen CC0 photographs');
is(scalar @new, 54, 'and the fifty-four staged photographs');
is(scalar @art, 11, 'and the eleven JawnOS wallpapers');
is(scalar @{$landscapes}, 80, 'the picker sees all three catalogs');
like($landscapes->[0]->{'url'}, qr{^/images/screensavers/landscapes/},
	'a landscape carries the URL the browser opens');
is($landscapes->[0]->{'title'}, 'Alone in the unspoilt wilderness',
	'and its title travels with it');
# Each of the fifteen CC0 landscapes names its tone, so the backdrop printer need
# not sample them; the aurora night is the only dark one.
my %dark_still = map { $_ => 1 } qw(07-lofoten.jpg);
foreach my $still ( @photos ) {
	my $want = $dark_still{$still->{'file'} // ''} ? 'dark' : 'light';
	is($still->{'tone'} // '', $want, ($still->{'file'} // '') . " names a $want tone");
}
my ($aurora) = grep { $_->{'file'} eq 'aurora-dark.svg' } @{$landscapes};
ok($aurora, 'the generated art is in the catalog');
is($aurora->{'tone'}, 'dark', 'a dark picture says so');
like($aurora->{'url'}, qr{^/images/wallpapers/}, 'and comes from its own directory');

# --- an unlabelled still leaves the tone for the painter to sample ----------
# The manifest default is no longer a guessed "light": an entry with no tone
# hands '' through so backgroundprinter samples its pixels.
require File::Temp;
require File::Path;
{
	my $root = File::Temp::tempdir(CLEANUP => 1);
	File::Path::make_path("$root/public/images/screensavers/landscapes");
	open my $fh, '>', "$root/public/images/screensavers/landscapes/manifest.json" or die $!;
	print $fh encode_json({ dir => '/x/', images => [
		{ file => 'unlabelled.jpg', title => 't', author => 'a', license => 'CC0', source => 'https://e' },
		{ file => 'labelled.jpg', title => 't', author => 'a', license => 'CC0', tone => 'dark', source => 'https://e' },
	] });
	close $fh;
	local *subs::wallpaper_asset_root = sub { $root };
	my %by = map { ($_->{'file'} // '') => $_ } @{ &subs::wallpaper_landscapes() };
	is($by{'unlabelled.jpg'}->{'tone'} // 'missing', '', 'an unlabelled still leaves its tone empty');
	is($by{'labelled.jpg'}->{'tone'} // 'missing', 'dark', 'a labelled still keeps its tone');
}

my %per_category;
$per_category{ $_->{'category'} // '' }++ for @new;
is($per_category{$_}, 6, "the $_ group holds six photographs")
	for qw(buildings people cityscapes underwater animals astronomy paintings cartoons technology);
my ($city) = grep { $_->{'file'} eq 'cityscapes-01-hong-kong.jpg' } @{$landscapes};
ok($city, 'a staged photograph is in the catalog');
is($city->{'category'}, 'cityscapes', 'it carries its picker category');
is($city->{'tone'}, 'dark', 'and its tone');
like($city->{'url'}, qr{^/images/wallpapers/photos/}, 'and its full-size URL');
like($city->{'thumb'}, qr{/cityscapes-01-hong-kong\.thumb\.jpg$}, 'with a thumbnail for the picker');

# --- the house catalog ------------------------------------------------------
my $house = [
	{ uuid => 'abc12345', f => '/media/Pictures/autumn.jpg', app => 'gallery', server_time => '7', tone => 'dark' },
	{ uuid => 'nofile99', f => '' },
];
&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => encode_json($house) });
my $house_list = &subs::wallpaper_house();
is(scalar @{$house_list}, 1, 'a catalog entry without a file is skipped');
is($house_list->[0]->{'uuid'}, 'abc12345', 'the real entry survives');
like($house_list->[0]->{'url'}, qr{^/file_open\?file=},
	'a house picture is addressed by /file_open');

# --- a stored value must still name a real picture --------------------------
is(&subs::wallpaper_value_clean('plain'), 'plain', 'plain is kept');
is(&subs::wallpaper_value_clean('shuffle'), 'shuffle', 'shuffle is kept');
is(&subs::wallpaper_value_clean('theme'), 'theme', 'theme is kept');
is(&subs::wallpaper_value_clean('landscape:01-wilderness.jpg'),
	'landscape:01-wilderness.jpg', 'a manifest file is kept');
is(&subs::wallpaper_value_clean('landscape:aurora-dark.svg'),
	'landscape:aurora-dark.svg', 'a JawnOS wallpaper is kept');
ok(!defined &subs::wallpaper_value_clean('landscape:./manifest.json'),
	'a path that is not a plain file name is refused');
ok(!defined &subs::wallpaper_value_clean('landscape:gone.jpg'),
	'a file the manifest does not hold is refused');
is(&subs::wallpaper_value_clean('house:abc12345'), 'house:abc12345',
	'a catalog uuid is kept');
ok(!defined &subs::wallpaper_value_clean('house:missing'),
	'a uuid the catalog does not hold is refused');
ok(!defined &subs::wallpaper_value_clean('explode'), 'an unknown kind is refused');

# --- the pick the desk paints ----------------------------------------------
&subs::setting_setter({ app => 'misc', setting => 'wallpaper_opacity', value => '0.35', device => $ME });
&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'plain', device => $ME });
my $pick = &subs::wallpaper_pick($ME);
is($pick->{'kind'}, 'plain', 'plain resolves to the theme paint');
is($pick->{'opacity'}, 0.35, 'the stored opacity travels with the pick');

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'landscape:01-wilderness.jpg', device => $ME });
$pick = &subs::wallpaper_pick($ME);
is($pick->{'kind'}, 'landscape', 'a landscape resolves to its still');
like($pick->{'url'}, qr{^/images/screensavers/landscapes/01-wilderness\.jpg$},
	'with a static URL backgroundprinter can draw');
is($pick->{'file'}, '01-wilderness.jpg', 'and the file name is carried');
is($pick->{'tone'}, 'light', 'the still pick carries its tone for the painter');

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'house:abc12345', device => $ME });
$pick = &subs::wallpaper_pick($ME);
is($pick->{'kind'}, 'house', 'a house pick resolves to the catalog entry');
is($pick->{'house'}->{'uuid'}, 'abc12345', 'the entry is the one stored');
like($pick->{'house'}->{'url'}, qr{^/file_open\?file=},
	'and backgroundprinter gets a /file_open URL');
is($pick->{'tone'}, 'dark', 'a house pick carries the entry tone when it has one');

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'shuffle', device => $ME });
$pick = &subs::wallpaper_pick($ME);
ok($pick->{'kind'} eq 'house' || $pick->{'kind'} eq 'landscape',
	'shuffle resolves to one real picture');
is($pick->{'shuffle'}, 1, 'and reports that it was a shuffle');
is($pick->{'timeout'}, 300, 'with the default five-minute timeout');

# --- a shuffle keeps to the theme's tone ------------------------------------
# A dark theme draws only dark pictures and a light theme only light ones, so a
# shuffled desk never flashes a daylight scene under dark chrome. A picture that
# names no tone (a house upload made before tones were measured) stays eligible,
# because the desk cannot prove it wrong; only a labelled picture of the opposite
# tone is refused.
my $toned = &subs::wallpaper_tone_pool([
	{ tone => 'dark', title => 'night' },
	{ tone => 'light', title => 'day' },
	{ title => 'unmeasured' },
], 'dark');
is_deeply([ map { $_->{'title'} } @{$toned} ], [ 'night', 'unmeasured' ],
	'a dark pool keeps dark and unmeasured pictures and drops a light one');
$toned = &subs::wallpaper_tone_pool([
	{ tone => 'dark' }, { tone => 'light' }, {}
], 'light');
is(scalar @{$toned}, 2, 'a light pool keeps light and unmeasured pictures');

# --- a house picture is measured when it is uploaded ------------------------
# The picture's tone is read from its own bytes while they are still plain, so
# a house picture joins the catalogue knowing which side it belongs to. A
# machine with neither ImageMagick nor ffmpeg cannot answer, and the entry stays
# unmeasured (eligible for either theme) rather than guessed.
my $photo_dir = "$repo/public/images/wallpapers/photos";
my $dark_probe = &subs::wallpaper_image_tone("$photo_dir/astronomy-01-andromeda.jpg");
SKIP: {
	skip 'no ImageMagick or ffmpeg to measure a picture tone', 3 unless length $dark_probe;
	is($dark_probe, 'dark', 'a night photograph measures dark');
	is(&subs::wallpaper_image_tone("$photo_dir/cartoons-02-polar-bear.jpg"), 'light',
		'a daylight photograph measures light');
	is(&subs::wallpaper_image_tone("$repo/public/images/wallpapers/aurora-dark.svg"), 'dark',
		'a transparent wallpaper reads its own colours, not the space behind them');
}
is(&subs::wallpaper_image_tone('/no/such/picture.jpg'), '',
	'a picture that cannot be read stays unmeasured');
my $uploader = read_file("$repo/lib/JawnOS/Manager/Part13.pm");
like($uploader, qr/\$data->\{'type'\}.*eq 'image'.*wallpaper_image_tone/s,
	'the upload measures an image before file_encrypter seals it');
my $configure3 = read_file("$repo/lib/JawnOS/Controller/manager_configure3.pm");
like($configure3, qr/elsif \(\$function eq 'background'\) \{.*?wallpaper_image_tone/s,
	'and a background added without a tone is measured while it is still plain');

# --- the one-time backfill places an old house catalogue --------------------
# A picture catalogued before tones existed is measured the next time Display
# opens. A sealed picture is opened with the house key (and the security
# passwords file_decrypter tries here represented by the test secret), measured,
# and the catalogue row is written back. A batch is capped so an old shelf fills
# over a few visits.
if (length $dark_probe) {
	require File::Temp;
	require File::Path;
	my $root = File::Temp::tempdir(CLEANUP => 1);
	my $night = "$root/night.jpg";
	my $day = "$root/day.jpg";
	my $sealed = "$root/night.jpg.enc";
	write_file($night, read_file("$photo_dir/astronomy-01-andromeda.jpg"));
	write_file($day, read_file("$photo_dir/cartoons-02-polar-bear.jpg"));
	my $secret = 'wallpaper-tone-fixture';
	my $sealed_ok = &subs::seal_file($night, $sealed, $secret, 'aes-256-ctr');
	SKIP: {
		skip 'no cipher here to seal the fixture picture', 6 unless $sealed_ok;
		my $old = [
			{ uuid => 'plaindark1', f => $night },
			{ uuid => 'plainlight2', f => $day },
			{ uuid => 'sealeddark3', f => $sealed },
		];
		&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => encode_json($old) });
		is(&subs::wallpaper_house_tones_backfill(2, [$secret], ['aes-256-ctr']), 2,
			'a capped batch fills the plaintext pictures');
		my $after = decode_json(&subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }));
		is($after->[0]->{'tone'} // '', 'dark', 'the first picture measures dark');
		is($after->[1]->{'tone'} // '', 'light', 'the second measures light');
		ok(!length($after->[2]->{'tone'} // ''), 'the sealed picture waits for a later visit');
		is(&subs::wallpaper_house_tones_backfill(5, [$secret], ['aes-256-ctr']), 1,
			'the next visit opens the sealed picture');
		$after = decode_json(&subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }));
		is($after->[2]->{'tone'} // '', 'dark', 'and measures it through the house key');
		unlink $night, $day, $sealed;
	}
}

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'shuffle', device => $ME });
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => 'nord', device => 'all' });
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => 'nord', device => $CLASS });
$subs::theme_state_memo = undef;
my %shuffled;
foreach my $step ( 0 .. 40 ) {
	local *subs::rightNow = sub { 1_000_000_000 + $step * 300_000 };
	my $one = &subs::wallpaper_pick($ME);
	$shuffled{ $one->{'tone'} // '' }++;
	is($one->{'tone'}, 'dark', "a dark theme's shuffle draws a dark picture (window $step)");
}
ok($shuffled{'dark'}, 'the dark shuffle really drew pictures');

&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => 'jawnfish', device => 'all' });
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => 'jawnfish', device => $CLASS });
$subs::theme_state_memo = undef;
%shuffled = ();
foreach my $step ( 0 .. 40 ) {
	local *subs::rightNow = sub { 2_000_000_000 + $step * 300_000 };
	my $one = &subs::wallpaper_pick($ME);
	$shuffled{ $one->{'tone'} // '' }++;
	is($one->{'tone'}, 'light', "a light theme's shuffle draws a light picture (window $step)");
}
ok($shuffled{'light'}, 'the light shuffle really drew pictures');
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => '', device => 'all' });
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => '', device => $CLASS });
$subs::theme_state_memo = undef;

# --- Follow theme ----------------------------------------------------------
# An unset value is Follow theme now: the active theme's own wallpaper, so a
# dark theme lands on its dark picture without an explicit pick on every device.
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => 'nord', device => 'all' });
&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => '', device => $ME });
&subs::setting_setter({ app => 'misc', setting => 'wallpaper_opacity', value => '', device => $ME });
$pick = &subs::wallpaper_pick($ME);
is($pick->{'kind'}, 'landscape', 'an unset wallpaper follows the active theme');
is($pick->{'file'}, 'cityscapes-06-victoria-harbour.jpg', 'and paints the dark picture the theme names');
is($pick->{'opacity'}, 1, 'an unset opacity is fully opaque');

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'theme', device => $ME });
$pick = &subs::wallpaper_pick($ME);
is($pick->{'file'}, 'cityscapes-06-victoria-harbour.jpg', 'Follow theme resolves the same picture');

&subs::setting_setter({ app => 'misc', setting => 'wallpaper', value => 'plain', device => $ME });
$pick = &subs::wallpaper_pick($ME);
is($pick->{'kind'}, 'plain', 'an explicit Plain overrides the theme picture');
&subs::setting_setter({ app => 'misc', setting => 'appearance_theme', value => '', device => 'all' });

# --- every preset names a wallpaper of its own tone -------------------------
my %still = map { ($_->{'file'} => $_) } @{$landscapes};
foreach my $slug ( @subs::theme_preset_order ) {
	my $bundle = &subs::theme_bundle($slug);
	my $value = $bundle->{'wallpaper'} // '';
	like($value, qr/^landscape:/, "$slug names a wallpaper");
	my ($file) = $value =~ /^landscape:(.+)$/;
	my $tone = $still{$file} ? ($still{$file}->{'tone'} // '') : '';
	my $want = ($bundle->{'scheme'} // '') =~ /Dark$/ ? 'dark' : 'light';
	is($tone, $want, "$slug names a $want picture");
}

# --- a shuffle is stable inside its timeout window --------------------------
&subs::setting_setter({ app => 'misc', setting => 'wallpaper_timeout', value => '', device => $ME });
is(&subs::wallpaper_timeout($ME), 300, 'an unset shuffle timeout is five minutes');
&subs::setting_setter({ app => 'misc', setting => 'wallpaper_timeout', value => '900', device => $ME });
is(&subs::wallpaper_timeout($ME), 900, 'a stored shuffle timeout is read');
{
	local *subs::rightNow = sub { 1_000_000_000 };
	my $one = &subs::wallpaper_shuffle_index('abc', 10, 300);
	my $again = &subs::wallpaper_shuffle_index('abc', 10, 300);
	is($one, $again, 'the same window draws the same picture');
	cmp_ok($one, '<', 10, 'and a real pool index');
	local *subs::rightNow = sub { 1_000_000_000 + 300_000 };
	my $next = &subs::wallpaper_shuffle_index('abc', 10, 300);
	cmp_ok($next, '<', 10, 'the next window draws a real index');
}

# --- the route, help and script wiring -------------------------------------
my $routes = read_file("$repo/lib/JawnOS/Routes/manager_display_app.pm");
like($routes, qr{'/manager/display'}, 'the Display page route is registered');
like($routes, qr{'/manager/display/save'}, 'the local save route is registered');
like($routes, qr{'/manager/display/house_remove'}, 'the house remove route is registered');
my $controller = read_file("$repo/lib/JawnOS/Controller/manager_display_app.pm");
like($controller, qr/sub action_99900\b/, 'the page action exists');
like($controller, qr/sub action_99901\b/, 'the save action exists');
like($controller, qr/sub action_99902\b/, 'the remove action exists');
like($controller, qr/wallpaper_house_tones_backfill/, 'the page action starts the old-catalogue tone backfill');

require "$repo/perl/help.pl";
ok(ref $help::topic{'display'} eq 'HASH', 'the help registry has a Display topic');
is($help::topic{'display'}->{'app'}, 'display', 'the topic names the display app');

my $picker_js = read_file("$repo/public/js/manager/display/01_device_picker.js");
like($picker_js, qr{/manager/display/machines}, 'the dropdown asks for the machines');
like($picker_js, qr{/manager/display/set_remote}, 'and sends a remote change to set_remote');
like($picker_js, qr{Remote control is not available yet},
	'a missing transport has a friendly message');
my $display_js = read_file("$repo/public/js/manager/display.js");
like($display_js, qr{/manager/display/save}, 'This device still saves locally');
my $restore_js = read_file("$repo/public/js/manager/display/05_restore.js");
like($restore_js, qr/displayBindIfPresent/, 'a restored Display window binds itself');
like($restore_js, qr/MutationObserver/, 'a window inserted later binds when it appears');
like($display_js, qr/typeof signatorial/, 'the bind falls back to the page signatorial');
like($picker_js, qr{find\('option\[data-remote\]'\)\.remove\(\)}, 'a rebind clears only the marked remote options');
like($picker_js, qr/attr\('data-remote', '1'\)/, 'a fetched remote machine is marked data-remote');
unlike($picker_js, qr{filter\(function \(\) \{ return this\.value !== ''; \}\)\.remove\(\)},
	'a rebind keeps the local Me and device-class options');
like($picker_js, qr/function displayPillsInit/, 'the pills are bound from the app script, not inline');
unlike(read_file("$repo/templates/display/device_picker.html.ep"), qr/<script>/, 'the include carries no inline script');

my $printer = read_file("$repo/public/js/chunks/backgroundprinter.js");
like($printer, qr{/file_open\?file=}, 'the backdrop painter can draw a house file');
like($printer, qr{wallpaper\['kind'\]}, 'and reads the wallpaper pick');

# --- the pick is authoritative, independent of the legacy toggle -----------
my $misc6 = read_file("$repo/lib/JawnOS/Controller/manager_misc6.pm");
like($misc6, qr/my \$wallpaper_setting = &subs::misc_setting\('wallpaper'\);/,
	'the viewer and the rail ask for the explicit wallpaper setting');
like($misc6, qr/\$appts->\{'__specs'\}->\{'wallpaper'\} = eval \{ &subs::wallpaper_pick\(\) \};/,
	'the viewer attaches the pick without the legacy background_images gate');
like($misc6, qr/\$payload\{'wallpaper'\} = eval \{ &subs::wallpaper_pick\(\) \};/,
	'the rail attaches the pick too');
my $handbook_js = read_file("$repo/public/js/manager/manager/08_handbook.js");
like($handbook_js, qr/wallpaper\['kind'\]/,
	'the viewer paints a pick even when the legacy toggle is off');
my $desk_js = read_file("$repo/public/js/manager/desk.js");
like($desk_js, qr/show_backdrop/,
	'the desk rail follows the pick and keeps the legacy toggle in step');
my $wallpaper_js = read_file("$repo/public/js/manager/display/02_wallpaper.js");
like($wallpaper_js, qr/response\.this_machine/,
	'the Display page paints the machine-effective pick');
like($controller, qr/this_machine \? &subs::wallpaper_pick\(\) : &subs::wallpaper_pick\(\$device\)/,
	'the save answers with the pick this machine will show');

like($misc6, qr/\$appts->\{'__specs'\}->\{'wallpaper'\} = eval \{ &subs::wallpaper_pick\(\) \};.*?if \(\(\$appts->\{'updateable'\}/s,
	'the viewer attaches the pick before the nothing-new short-circuit');
like($misc6, qr/if \(\$attach_wallpaper\) \{\s*\$appts->\{'__specs'\}->\{'wallpaper'\} = eval \{ &subs::wallpaper_pick\(\) \};/s,
	'every pick is attached unconditionally there, shuffle included: its clock-bucket pick is stable for the timeout, so the one-second polls repeat the same picture');
unlike($misc6, qr/\$wallpaper_setting ne 'shuffle'/,
	'shuffle is not left out of the short-circuit, which blanked the backdrop on the first nothing-new pass after a full pass');
my $timeshift_js = read_file("$repo/public/js/manager/manager/07_timeshift.js");
like($timeshift_js, qr/Object\.assign\(\{\}, response\['__specs'\] \|\| \{\}, respons\['__specs'\]\)/,
	'the nothing-new answer merges into the last specs so a missing picture is not wiped');
like($timeshift_js, qr/var short_wallpaper = respons\['__specs'\]\['wallpaper'\]/,
	'the nothing-new pick is read before the slide repaints');
like($timeshift_js, qr/response\.appts\['__specs'\]\['wallpaper'\] = short_wallpaper/,
	'and written into the payload a timeline pan redraws from, so the old shuffle picture cannot return');
like($timeshift_js, qr/appts\['__specs'\]\['wallpaper'\] = short_wallpaper/,
	'including the live appts the graphicalize slide paints');
like($timeshift_js, qr/backgroundPrinter\(response, response\)/,
	'the nothing-new pass repaints the fresh pick instead of waiting for a full pass');
$wallpaper_js = read_file("$repo/public/js/manager/display/02_wallpaper.js");
like($wallpaper_js, qr/displayWallpaperHold/, 'a pressed pick is held against an in-flight answer');
like($wallpaper_js, qr/response\.appts\['__specs'\]\['wallpaper'\] = pick/,
	'the optimistic pick is written into the live payload the timeline pan redraws from');
like($wallpaper_js, qr/displayWallpaperOpenSelected/, 'the selected picture opens its group');
like($wallpaper_js, qr/tone: landscapes\[i\]\.tone/, 'a local landscape pick carries the catalog tone');
like($wallpaper_js, qr/tone: picked\.tone/, 'and a local shuffle pick carries its tone');
like($wallpaper_js, qr/entryTone === tone/, 'a local shuffle keeps to the theme\'s light or dark tone');
like($wallpaper_js, qr/hasClass\('dark_theme'\)/, 'and reads the dark theme from the page');
like($printer, qr/displayWallpaperHold/, 'the painter prefers the held pick');
like($printer, qr/function backgroundToneApply/, 'the painter publishes the backdrop tone');
like($printer, qr/function backgroundToneProbe/, 'and samples a picture that names none');
like($printer, qr/jawnosWallpaperTone/, 'the tone is readable by the printers');
like($printer, qr/tone: wallpaper\['tone'\]/, 'a landscape pick keeps its tone');

# --- a theme carries a wallpaper, and the page can choose the shuffle wait ---
is(&subs::theme_safe_wallpaper('landscape:aurora-dark.svg'), 'landscape:aurora-dark.svg',
	'a theme may name a JawnOS wallpaper');
is(&subs::theme_safe_wallpaper('house:abc12345'), 'house:abc12345',
	'or a house picture');
is(&subs::theme_safe_wallpaper('theme'), '', 'a theme cannot follow itself');
is(&subs::theme_safe_wallpaper('shuffle'), '', 'nor shuffle its own dressing');
is(&subs::theme_safe_wallpaper('landscape:../x.svg'), '',
	'and a path outside the catalog is refused');

like($controller, qr/wallpaper_timeout => &subs::misc_setting\('wallpaper_timeout'/,
	'the page reads the shuffle timeout');
like($controller, qr/\$key eq 'wallpaper_timeout'/,
	'the local save validates it');
like($wallpaper_js, qr/#display_wallpaper_timeout/,
	'the page saves the shuffle timeout');
like($picker_js, qr/state\.wallpaper_timeout/,
	'a tab change shows the device timeout');
my $display_tpl = read_file("$repo/templates/apps/display.html.ep");
like($display_tpl, qr/data-value="theme"/, 'the page offers Follow theme');

# --- the zoom slider remembers, and the scale lands on release --------------
# The slider sits inside the page the zoom scales: previewing on every drag
# moved the thumb out from under the hand, so the release could land on a value
# nobody chose, or on none at all, and a dragged zoom was never remembered. A
# drag now only moves the reading; the release saves the number, this machine
# wears it at once, and the windows are re-fitted to the new desk.
my $zoom_card_js = read_file("$repo/public/js/manager/display/04_zoom.js");
like($display_tpl, qr/id="display_zoom"[^>]*min="20"[^>]*max="200"/,
	'the Accessibility card carries the zoom slider');
like($picker_js, qr/#display_zoom'\)\.val\(state\.ui_zoom/,
	'opening or switching a device sets the slider from its saved value');
like($picker_js, qr/#display_zoom_value'\)\.text\(state\.ui_zoom/,
	'and the reading beside it');
like($zoom_card_js, qr/off\('input\.display_zoom'\)\.on\('input\.display_zoom', '#display_zoom'/,
	'the slider has one input handler');
unlike($zoom_card_js, qr/if \(s && !s\.remote && typeof jawnosZoomApply === 'function'\) \{ jawnosZoomApply\(value\); \}/,
	'a drag no longer repaints the desk under the hand');
like($zoom_card_js, qr/value < 20 \|\| value > 200/,
	'the chosen scale stays inside the slider range');
like($zoom_card_js, qr/displaySave\(self, s\.device, \{ ui_zoom: value \}, function\(response\)/,
	'the release saves the chosen scale for the device');
like($zoom_card_js, qr/jawnosZoomApply\(value\);/, 'and this machine wears it at once');
like($zoom_card_js, qr/windowFitAllSoon\(1\);/, 'the windows are re-fitted to the new desk, past the unchanged-viewport short-circuit');
like($zoom_card_js, qr/if \(local\) \{ displayDeviceApply\(self, s\.device\); \}/,
	'a refused save puts the reading back on the saved value');
my $display_topics = read_file("$repo/perl/help/topics_apps.pl");
like($display_topics, qr/Letting go saves the value for the selected device and this screen wears it at once/,
	'the help says the scale lands when you let go');
like($zoom_card_js, qr/function displayZoomLive\(\)/,
	'one helper reads the scale the page is wearing');
like($zoom_card_js, qr/typeof jawnosZoomFactor == 'function'/,
	'from the root reader the layout publishes');
like($zoom_card_js, qr/pct < 20 \|\| pct > 200/,
	'kept inside the slider range');
like($zoom_card_js, qr/function displayZoomSync\(win, device\)/,
	'one helper paints it into the slider');
like($zoom_card_js, qr/#display_zoom'\)\.val\(live\)/,
	'so an opened Accessibility card shows the scale in force');
like($zoom_card_js, qr/#display_zoom_value'\)\.text\(live\)/,
	'and its reading beside it');
like($zoom_card_js, qr/device !== me\) \{ return 0; \}/,
	'and a class or remote row leaves the slider to the saved value');
like($display_topics, qr/splits the screen at the middle of what you can see/,
	'the topic describes the zoom-correct half snap');

like($display_tpl, qr/<details class="display_wallpaper_group"/,
	'and one collapsible group per wallpaper category');
# --- the Accessibility pill carries the gaze, face and voice controls ---------
like($display_tpl, qr/data-pill="accessibility"/, 'the Accessibility pill is drawn');
like($display_tpl, qr/data-card="gaze" data-group="accessibility"/, 'the gaze card lives under Accessibility');
like($display_tpl, qr/id="health_eye_tracking"/, 'with the Eye tracking switch');
like($display_tpl, qr/id="health_face_tracking"/, 'and the Facial recognition switch in its own card');
like($display_tpl, qr/id="health_voice_record"/, 'and the voice recognition controls');
like($display_tpl, qr/class="display_help_q"/, 'long gaze help sits behind a question mark');
like($display_tpl, qr/hint="<%= &subs::ui\(/, 'the question mark carries the help as a hint');
like($display_tpl, qr/#display \.health_voice_profile/, 'the voice profile rows are styled in Display');
like($controller, qr/eye_tracking\s*=>\s*_health_eye_tracking_on\(\)/, 'the Display controller passes the gaze switches');
like($controller, qr/voice_ready\s*=>\s*\$voice_state->\{'ready'\}/, 'and the voice profile state');
my $acc_js = read_file("$repo/public/js/manager/display/06_accessibility.js");
like($acc_js, qr/function displayAccessibilityInit/, 'a Display part syncs the accessibility controls');
like($acc_js, qr/jawnosEyeTrackingApply/, 'it brings the gaze switches in step');
like($display_js, qr/displayAccessibilityInit\(w\);/, 'the window bind calls it');
like(read_file("$repo/lib/JawnOS/Manager/Core1_tables_hooks.pm"), qr/display\s*=>\s*\[qw\([^)]*persona_voice\.js/, 'Display loads the voice recorder script in its chunk');
like($display_tpl, qr/id="display_wallpaper_timeout"/, 'and the shuffle timeout select');
my $misc_tpl = read_file("$repo/templates/configure/misc_setting_list.html.ep");
like($misc_tpl, qr/id="theme_wallpaper"/, 'the theme editor names a wallpaper');
like($misc_tpl, qr/jawnosThemeWallpaperRefresh/, 'and a theme switch refreshes the desk picture');
my $misc10 = read_file("$repo/lib/JawnOS/Controller/manager_misc10.pm");
like($misc10, qr/\$setting eq 'wallpaper_timeout'/,
	'the remote writer accepts the shuffle timeout');
like($misc10, qr/\$value eq 'theme'/, 'and Follow theme');
my $misc_controller = read_file("$repo/lib/JawnOS/Controller/manager_configure.pm");
like($misc_controller, qr/theme_safe_wallpaper\(\$c->param\('wallpaper'\)\)/,
	'the theme save validates its wallpaper');

done_testing();
