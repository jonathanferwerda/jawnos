# tests-for: lib/JawnOS/Domain/TravelLook.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm public/js/manager/travel.js perl/help/topics_people.pl
# covers:    A Travel look is one cache row per tile cell, kept for a year and
#            refreshed when the same ground is looked at again; an expired row is
#            dropped on read even before the alarm sweeps it; the settle hook
#            posts a look; the route reads the view's bounds.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Sereal::Encoder qw(encode_sereal);
use JawnOSTest;

my $root = root();
subs::preload('travel_look_key travel_look_save travel_look_list travel_look_contains travel_look_context');

# --------------------------------------------------------------- the cell key
# Two views inside one z15 tile cell share a key; a different zoom is a
# different ground, because the cell is named at the zoom it was looked at.
my $a = subs::travel_look_key(43.0100, -80.5100, 42.9900, -80.4800, 15);
my $b = subs::travel_look_key(43.0080, -80.5080, 42.9920, -80.4820, 15);
is($a, $b, 'two views inside one tile cell share a look key');
like($a, qr/^z15:\d+:\d+$/, 'the key names the zoom and the tile cell');

my $c = subs::travel_look_key(43.0100, -80.5100, 42.9900, -80.4800, 16);
isnt($a, $c, 'a different zoom is a different cell');

ok(defined subs::travel_look_key(43.0100, -80.5100, 42.9900, -80.4800, 40), 'a wild zoom is clamped, not refused');

ok(!defined subs::travel_look_key(42.99, -80.5, 43.01, -80.4, 15), 'a box turned upside down is not a view');
ok(!defined subs::travel_look_key('', '', '', '', 15), 'an empty box is not a view');

# --------------------------------------------------------------- save + warranty
my (@saved);
local *subs::rightNow = sub { 1_700_000_000_000 };
local *subs::cache_set = sub { my ($params, $data) = @_; push @saved, { params => $params, data => $data }; return 1 };
my $look = subs::travel_look_save({
	nw => { lat => 43.0100, lon => -80.5100 },
	se => { lat => 42.9900, lon => -80.4800 },
	z => 15, provider => 'osm', placed => 1, fixes => 12, visits => 2,
});
ok(ref $look eq 'HASH', 'a valid look saves');
is(scalar @saved, 1, 'one cache write');
is($saved[0]{'params'}{'app'}, 'travel', 'the look lives under the travel app');
is($saved[0]{'params'}{'context'}, 'travel_look', 'in its own cache context');
is($saved[0]{'params'}{'subcontext'}, $a, 'keyed by the tile cell');
is($saved[0]{'params'}{'warranty'}, '-1y', 'a look is kept for a year');
is($saved[0]{'data'}{'fixes'}, 12, 'the look carries what the house knew about the ground');
is($saved[0]{'data'}{'at'}, 1_700_000_000_000, 'stamped with the moment it was looked at');
ok(!exists $saved[0]{'params'}{'device'}, 'the look is per-device like other cache rows');

my $bad = subs::travel_look_save({ nw => { lat => 0, lon => 0 }, se => { lat => 0, lon => 0 } });
ok(!defined $bad, 'an empty box is not saved');
is(scalar @saved, 1, 'a refused look writes nothing');

# --------------------------------------------------------------- read + expiry
my $now = 1_700_000_000_000;
my $live = 1_700_000_000_000 + 1000 * 86400;      # a year-ish ahead
my $dead = $now - 1000;
package FakeCursor;
sub hashes { return $_[0]->{'rows'} }
package main;

local *subs::device_setter = sub { 'computer' };
my $rows = [
	{ subcontext => 'z15:1:2', warranty => $live, server_time => $now,
	  data => encode_sereal({ key => 'z15:1:2', nw => { lat => 43.01, lon => -80.51 },
		se => { lat => 42.99, lon => -80.48 }, z => 15, provider => 'osm', at => $now - 50 }) },
	{ subcontext => 'z15:3:4', warranty => $dead, server_time => $now - 5000,
	  data => encode_sereal({ key => 'z15:3:4', nw => { lat => 42.81, lon => -80.51 },
		se => { lat => 42.79, lon => -80.48 }, z => 15, provider => 'osm', at => $now - 400000 }) },
];
my (@queries);
local *subs::db_query = sub { push @queries, [ @_ ]; return bless { rows => $rows }, 'FakeCursor' };
local *subs::rightNow = sub { $now };
my $list = subs::travel_look_list({});
is(scalar @{$list}, 1, 'an expired look is not returned');
is($list->[0]{'key'}, 'z15:1:2', 'the live look survives');
is($list->[0]{'expires'}, $live, 'and names when its warranty runs out');
like($queries[0][0], qr/context = \?/, 'the list reads the travel_look context');
like($queries[0][0], qr/device = \?/, 'and only this device');

# --------------------------------------------------------------- contains
ok(subs::travel_look_contains({ nw => { lat => 43.01, lon => -80.51 }, se => { lat => 42.99, lon => -80.48 } }, 43.0, -80.5),
	'a position inside the look is inside its ground');
ok(!subs::travel_look_contains({ nw => { lat => 43.01, lon => -80.51 }, se => { lat => 42.99, lon => -80.48 } }, 44.0, -80.5),
	'a position outside is outside');
ok(!subs::travel_look_contains({}, 43.0, -80.5), 'a malformed look contains nothing');

# ------------------------------------------------------------- the route row
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my @post = $routes =~ /\[\s*(\d+)\s*,\s*'post'\s*,\s*'\/manager\/travel\/look'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @post, 2, 'the look POST route is registered') or diag("rows: " . scalar @post);
is($post[1], "action_$post[0]", 'the POST row names the action for its own index');
my @get = $routes =~ /\[\s*(\d+)\s*,\s*'get'\s*,\s*'\/manager\/travel\/look'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @get, 2, 'the look GET route is registered') or diag("rows: " . scalar @get);
is($get[1], "action_$get[0]", 'the GET row names the action for its own index');
isnt($post[0], $get[0], 'the two rows use different route indexes');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($controller, qr/^\s*sub\s+\Q$post[1]\E\b/m, 'the POST action exists in the controller');
like($controller, qr/^\s*sub\s+\Q$get[1]\E\b/m, 'the GET action exists in the controller');
like($controller, qr/sub\s+travel_look_view_from/, 'the view parser is shared by the look route');
like($controller, qr/\$c->param\('nw_lat'\)/, 'the view parser reads the engine bounds');
like($controller, qr/travel_look_save/, 'the POST action saves the look');
like($controller, qr/travel_look_list/, 'the GET action lists the live looks');

# --------------------------------------------------------------- the client
my $travel_js = read_file("$root/public/js/manager/travel.js");
like($travel_js, qr/function travelLookSave\(win\)/, 'the client saves a look');
like($travel_js, qr#/manager/travel/look#, 'by posting to the look route');
like($travel_js, qr/travelLookSave\(w\)/, 'from the settle hook');
like($travel_js, qr/if \(st\.lookSent === key\) \{ return; \}/, 'a cell already sent is not sent again');

# --------------------------------------------------------------- the help topic
my $topic = read_file("$root/perl/help/topics_people.pl");
like($topic, qr/kept as a look/, 'the travel topic describes saved looks');
like($topic, qr/refreshed whenever you look at the same ground again/, 'and names the refresh');

# --------------------------------------------------------------- the loader map
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/travel_look_save/, 'the look subs are registered in the domain loader');

done_testing();
