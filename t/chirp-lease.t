# tests-for: lib/JawnOS/Domain/Chirp.pm lib/JawnOS/Domain/Headless.pm lib/JawnOS/Manager/Part13.pm lib/JawnOS/Controller/manager_misc5.pm templates/start_menu/start_menu.html.ep public/js/manager/manager/06_appointment_distance.js perl/help/topics_features.pl
# covers:    The place lease: a chirped rating is written as a local file with
#            an expiry, read only while it is live, applied by the place reader
#            without lowering a manual place or a dangerous room, and shown as
#            the chirp site source in the start menu, the JS icon and Help.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use RepoSource;
require JawnOS::Domain::Chirp;
require JawnOS::Domain::Headless;

my $root = repo_root();
my $dir  = tempdir(CLEANUP => 1);
my $path = "$dir/place.json";
local $ENV{'JAWNOS_CHIRP_LEASE'} = $path;

my $lease = {
	rating => 1, source => 'chirp', sender => 0x2222,
	heard_at => 1000, until => 2000,
};

# --- write and read, expiry, mode and clear --------------------------------
ok(subs::chirp_lease_write($lease, $path), 'a lease is written');
is(subs::chirp_lease_path(), $path, 'the env names the lease path');
my $st = [ stat($path) ];
is($st->[2] & 07777, 0600, 'the lease is private to the machine');
my $read = subs::chirp_lease_read($path, 1500);
is(ref $read, 'HASH', 'a live lease reads back');
is($read->{'rating'}, 1, 'the rating survives');
is(subs::chirp_lease_rating(1500, $path), 1, 'the live rating is 1');
ok(!defined subs::chirp_lease_read($path, 2000), 'a lease at its until is gone');
is(subs::chirp_lease_rating(2000, $path), 0, 'the expired rating is 0');

ok(subs::chirp_lease_write($lease), 'the env path is the default');
is(subs::chirp_lease_rating(1500), 1, 'the default reader sees it');
is(subs::chirp_lease_clear($path), 1, 'the lease clears');
ok(!-e $path, 'the file is gone');

# --- presence payload and the listener's lease helper ---------------------
my $payload = subs::chirp_presence_payload(1, 77);
is(subs::chirp_presence_rating($payload), 1, 'the presence rating reads');
is(subs::chirp_presence_rating("\x00"), 0, 'a zero rating is refused');
is(subs::chirp_presence_rating(''), 0, 'an empty payload is refused');

my $frame = subs::chirp_frame_new({
	key => 'lease-key', type => subs::chirp_type_id('presence'),
	origin => 0x2222, destination => 0, seq => 1, slot => 100,
	payload => $payload,
});
my $from = subs::chirp_lease_from_frame($frame, 5000);
is(ref $from, 'HASH', 'a presence frame makes a lease');
is($from->{'rating'}, 1, 'the lease carries the rating');
is($from->{'sender'}, 0x2222, 'the lease names the sender');
is($from->{'slot'}, 100, 'the lease keeps the slot');
is($from->{'until'}, 75_000, 'the lease lasts seventy seconds');
is($from->{'source'}, 'chirp', 'the source is the chirp');
my $not_presence = subs::chirp_frame_new({ key => 'lease-key', type => 4, origin => 0x2222, slot => 100, payload => $payload });
ok(!defined subs::chirp_lease_from_frame($not_presence, 5000), 'another type makes no place lease');

# --- the place reader's precedence ----------------------------------------
subs::chirp_lease_write($lease);
my $lost = { site_rating => 2, site_type => 'public', site_source => 'lost' };
subs::chirp_place_apply($lost, 1500);
is($lost->{'site_type'}, 'private', 'a chirp lowers a lost public place');
is($lost->{'site_rating'}, 1, 'the rating follows');
is($lost->{'site_source'}, 'chirp', 'the source is named');

my $manual = { site_rating => 2, site_type => 'public', site_source => 'manual' };
subs::chirp_place_apply($manual, 1500);
is_deeply($manual, { site_rating => 2, site_type => 'public', site_source => 'manual' },
	'a manual place is not lowered');

my $dangerous = { site_rating => 3, site_type => 'dangerous', site_source => 'navigation' };
subs::chirp_place_apply($dangerous, 1500);
is_deeply($dangerous, { site_rating => 3, site_type => 'dangerous', site_source => 'navigation' },
	'a dangerous room is not lowered');

subs::chirp_lease_write({ %{$lease}, rating => 3, until => 2000 });
my $public = { site_rating => 2, site_type => 'public', site_source => 'navigation' };
subs::chirp_place_apply($public, 1500);
is($public->{'site_type'}, 'dangerous', 'a dangerous chirp raises the room');
is($public->{'site_rating'}, 3, 'the dangerous rating follows');
is($public->{'site_source'}, 'chirp', 'the dangerous source is named');

subs::chirp_lease_write({ %{$lease}, until => 1000 });
my $expired = { site_rating => 2, site_type => 'public', site_source => 'lost' };
subs::chirp_place_apply($expired, 1500);
is_deeply($expired, { site_rating => 2, site_type => 'public', site_source => 'lost' },
	'an expired lease leaves the place alone');

# --- the consumers use the helper and name the source --------------------
my $headless = scalar read_file("$root/lib/JawnOS/Domain/Headless.pm");
like($headless, qr/&chirp_place_apply\(\$entry\)/, 'the place reader applies the chirp');
like($headless, qr/site_source'} = 'chirp'/, 'the helper names the chirp source');
my $part13 = scalar read_file("$root/lib/JawnOS/Manager/Part13.pm");
like($part13, qr/chirp_place_apply/, 'the navigation returner applies the chirp');
my $misc5 = scalar read_file("$root/lib/JawnOS/Controller/manager_misc5.pm");
like($misc5, qr/chirp_place_apply/, 'the borrowed-fix returner applies the chirp');
my $tpl = scalar read_file("$root/templates/start_menu/start_menu.html.ep");
like($tpl, qr/chirp_place_apply/, 'the start menu applies the chirp');
like($tpl, qr/site_source'}\s+eq\s+'chirp'/, 'the start menu draws a chirp border');
my $js = scalar read_file("$root/public/js/manager/manager/06_appointment_distance.js");
like($js, qr/source == 'chirp'/, 'the JS icon knows the chirp source');
my $help = scalar read_file("$root/perl/help/topics_features.pl");
like($help, qr/chirp its private place/, 'the Help topic explains the chirp place');

done_testing();
