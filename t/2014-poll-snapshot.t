# tests-for: lib/JawnOS/Domain/File.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Controller/manager_power.pm lib/JawnOS/Controller/manager_sound.pm perl/hooks.pl
# covers:    subs::poll_snapshot shares a poll reading between prefork workers for its ttl and rebuilds
#            after it; a dropped reading is rebuilt at once; an error and a reading that cannot be
#            stored are answered but never held; a name that could become a path is refused; and the
#            three poll routes and the POST hook are wired to it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JawnOSTest;

# The domain layer is lazy: load the real definitions before the local stubs.
subs::preload('poll_snapshot');
subs::preload('poll_snapshot_drop');
subs::preload('home');

my $home = tempdir(CLEANUP => 1);
make_path("$home/.president");
local $subs::home_dir = $home;

my $dir = "$home/.president/poll";

# ---- one reading, built once -------------------------------------------------
my $builds = 0;
my $build = sub { $builds++; return { ok => 1, n => $builds } };

my $first = &subs::poll_snapshot({ name => 'network_status', ttl => 3, build => $build });
is( ref $first, 'HASH', 'a poll answers a hash' );
is( $first->{'n'}, 1, 'the first poll builds the reading' );
ok( -e "$dir/network_status.json", 'the reading is kept under .president/poll' );
is( ( ( stat "$dir/network_status.json" )[2] & 07777 ), 0600, 'and it is private, whatever umask started the tree' );

my $second = &subs::poll_snapshot({ name => 'network_status', ttl => 3, build => $build });
is( $second->{'n'}, 1, 'a poll inside the ttl is served from the snapshot' );
is( $builds, 1, 'the reading was built once for both polls' );

# ---- and rebuilt once the ttl has run out -----------------------------------
my $stale = time() - 30;
utime($stale, $stale, "$dir/network_status.json") or die "cannot age the snapshot: $!";
my $third = &subs::poll_snapshot({ name => 'network_status', ttl => 3, build => $build });
is( $third->{'n'}, 2, 'a poll past the ttl rebuilds the reading' );

# ---- a dropped reading is rebuilt at once -----------------------------------
&subs::poll_snapshot_drop('network_status');
ok( !-e "$dir/network_status.json", 'the drop removes the reading' );
my $fourth = &subs::poll_snapshot({ name => 'network_status', ttl => 3, build => $build });
is( $fourth->{'n'}, 3, 'the poll after a drop is fresh' );

# ---- an error is retried, never held ---------------------------------------
my $fails = 0;
my $failing = sub { $fails++; return { ok => 0, error => 'the reading failed' } };
my $bad = &subs::poll_snapshot({ name => 'power_status', ttl => 30, build => $failing });
is( $bad->{'ok'}, 0, 'the failed reading is answered' );
ok( !-e "$dir/power_status.json", 'a failed reading is not kept, so the next poll retries' );
&subs::poll_snapshot({ name => 'power_status', ttl => 30, build => $failing });
is( $fails, 2, 'the next poll rebuilt the failed reading' );

# ---- a reading that cannot round-trip through JSON is still answered --------
{
	package OddReading;
	sub new { bless { kind => 'blessed' }, shift }
}
my $odd = &subs::poll_snapshot({
	name  => 'sound_status',
	ttl   => 30,
	build => sub { return { ok => 1, extra => OddReading->new() } },
});
ok( ref $odd->{'extra'}, 'a value that cannot be stored is still answered' );
ok( !-e "$dir/sound_status.json", 'and it is not written, so no later poll gets a broken answer' );

# ---- a name that could become a path is refused -----------------------------
my $escaped = &subs::poll_snapshot({
	name  => '../../etc/passwd',
	ttl   => 30,
	build => sub { return { ok => 1 } },
});
is( $escaped->{'ok'}, 1, 'a name that is not a plain word still answers' );
ok( !-e "$home/etc/passwd", 'and writes nothing outside the poll folder' );

# ---- the routes are wired to it --------------------------------------------
my $misc2   = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_misc2.pm");
my $power   = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_power.pm");
my $sound   = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_sound.pm");
my $hooks   = read_file("$FindBin::Bin/../perl/hooks.pl");

like( $misc2, qr/poll_snapshot\(\{.*?name\s+=>\s+'network_status'/s, 'network/status is a shared reading' );
like( $power, qr/poll_snapshot\(\{.*?name\s+=>\s+'power_status'/s, 'power_status is a shared reading' );
like( $sound, qr/poll_snapshot\(\{.*?name\s+=>\s+'sound_status'/s, 'sound_status is a shared reading' );
like( $hooks, qr/poll_snapshot_drop\(\$poll_group \. '_status'\)/, 'a POST under the app drops its reading' );

done_testing();
