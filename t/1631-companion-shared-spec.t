# tests-for: lib/JawnOS/Domain/Voice.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_sound.pm public/js/manager/thejawn_companion.js public/js/manager/persona_face.js public/js/manager/companion_overlay.js desktop/jawnos_desktop/widget.py
# covers:    one server-owned companion spec - the greeting pools, the wardrobe
#            order and the six size boxes - delivered on the wake readings,
#            with each client adopting it and keeping an identical pre-fetch
#            fallback (this test is the drift guard for those copies)

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

my $root = "$FindBin::Bin/..";

my $tmp = tempdir(CLEANUP => 1);
local $ENV{XDG_CONFIG_HOME} = "$tmp/config";
local $ENV{XDG_STATE_HOME} = "$tmp/state";
local $ENV{JAWNOS_WAKEWORD} = "$tmp/jawnos-wakeword";

require JawnOS::Domain::Voice;

# ---- the server owns the tables ----------------------------------------

my @house_outfits = qw(plain sweater doctor cap scarf suit jeans
	leather_jacket top_hat ballcap toque cowboy_hat hoodie);
my $outfits = JawnOS::Domain::Voice::voice_companion_outfits();
is_deeply($outfits, \@house_outfits, 'the wardrobe is the house order');

my $greetings = JawnOS::Domain::Voice::voice_companion_greetings();
is_deeply([ sort keys %{$greetings} ], [qw(day evening morning tired)],
	'there are four greeting pools');
is(scalar @{ $greetings->{'morning'} }, 4, 'the morning pool has four openers');
is_deeply($greetings->{'tired'}, [ 'Hey.', 'Hey. Quiet out.', 'Hey. Still here.' ],
	'the tired pool is the house words');

my $desktop = JawnOS::Domain::Voice::voice_companion_sizes('desktop');
my $mobile = JawnOS::Domain::Voice::voice_companion_sizes('mobile');
is_deeply($desktop->{'medium'}, [ 72, 86 ], 'desktop Medium is 72x86');
is_deeply($mobile->{'medium'}, [ 56, 67 ], 'a phone Medium is one step down');
is_deeply([ sort keys %{$desktop} ],
	[qw(gigantic humungous large medium small xl)], 'six sizes, no more');
is(scalar keys %{$mobile}, 6, 'the phone table has the same six');

# ---- the readings every surface polls carry the spec --------------------

my $status = JawnOS::Domain::Voice::voice_status({ inputs => [] });
is_deeply($status->{'outfits'}, $outfits, 'the wake reading carries the wardrobe');
is_deeply($status->{'greetings'}, $greetings, 'the wake reading carries the greetings');
is_deeply($status->{'sizes'}, $desktop, 'the wake reading carries the desktop boxes');
is_deeply($status->{'sizes_mobile'}, $mobile, 'and the phone boxes');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_sound.pm");
like($controller, qr{greetings => eval \{ JawnOS::Domain::Voice::voice_companion_greetings\(\) \}},
	'the overlay reading carries the greetings');
like($controller, qr{outfits => eval \{ JawnOS::Domain::Voice::voice_companion_outfits\(\) \}},
	'the overlay reading carries the wardrobe');
like($controller, qr{sizes => \$sizes}, 'the overlay reading carries the boxes');
unlike($controller, qr{my %dims =},
	'the overlay reading no longer keeps its own size table');

# ---- the page keeps a same-shaped pre-fetch copy ------------------------

my $face_js = read_file("$root/public/js/manager/persona_face.js");
like($face_js, qr{function thejawnFaceSetOutfits}, 'the rig can adopt a wardrobe');
my ($js_outfits) = $face_js =~ /var THEJAWN_OUTFITS = \[(.*?)\];/s;
my @js_outfits = $js_outfits =~ /'([^']+)'/g;
is_deeply(\@js_outfits, $outfits, 'persona_face.js fallback matches the server wardrobe');

my $companion_js = js_source('public/js/manager/thejawn_companion.js');
like($companion_js, qr{function thejawnCompanionAdoptSpec}, 'the page adopts the server spec');
like($companion_js, qr{reading\.greetings}, 'the page caches the server greetings');
like($companion_js, qr{thejawnFaceSetOutfits\(reading\.outfits\)},
	'the page adopts the server wardrobe');
like($companion_js, qr{reading\.sizes_mobile}, 'the page adopts the phone boxes');
like($companion_js, qr{thejawnCompanionSizes \|\| THEJAWN_COMPANION_SIZES},
	'the page prefers the server boxes');
like($companion_js, qr{thejawnCompanionGreetingPools}, 'the picker reads the adopted pools');
like($companion_js, qr{thejawnCompanionAdoptSpec\(w\)}, 'every wake poll adopts the spec');
like($companion_js, qr{medium: \[72, 86\]}, 'the page Medium fallback matches');

my ($js_greet) = $companion_js =~ /var THEJAWN_GREETINGS = \{(.*?)\n\};/s;
for my $key (qw(tired morning day evening)) {
	my ($line) = $js_greet =~ /\b$key: \[(.*?)\],?/s;
	my @words = $line =~ /'([^']*)'/g;
	is_deeply(\@words, $greetings->{$key}, "the page $key pool matches the server");
}

my $overlay = read_file("$root/public/js/manager/companion_overlay.js");
like($overlay, qr{thejawnFaceSetOutfits\(state\.outfits\)},
	'the overlay adopts the server wardrobe');

# ---- the native widget keeps a same-shaped pre-fetch copy ---------------

my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");
like($widget, qr{self\.greetings = data\["greetings"\]}, 'the widget caches the server greetings');
like($widget, qr{self\.outfits = \[str\(n\) for n in data\["outfits"\]},
	'the widget adopts the server wardrobe');
like($widget, qr{self\.sizes = data\["sizes"\]}, 'the widget adopts the server boxes');
like($widget, qr{def svg_outfits\(svg, fallback=None\)}, 'the widget wardrobe takes the server order');
like($widget, qr{self\.greetings if isinstance\(self\.greetings, dict\)},
	'the greeting uses the adopted pools');
like($widget, qr{"medium": \(72, 86\)}, 'the widget Medium fallback matches');

my ($py_outfits) = $widget =~ /^OUTFITS = \[(.*?)\]/ms;
my @py_outfits = $py_outfits =~ /"([^"]+)"/g;
is_deeply(\@py_outfits, $outfits, 'the widget fallback matches the server wardrobe');

my ($py_greet) = $widget =~ /^GREETINGS = \{(.*?)\n\}/ms;
for my $key (qw(tired morning day evening)) {
	my ($line) = $py_greet =~ /"$key": \[(.*?)\],?/s;
	my @words = $line =~ /"([^"]*)"/g;
	is_deeply(\@words, $greetings->{$key}, "the widget $key pool matches the server");
}

done_testing();
