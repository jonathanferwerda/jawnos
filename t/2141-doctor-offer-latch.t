# tests-for: lib/JawnOS/Domain/Records2.pm
# covers:    sqlite corruption log lines latch a one-click doctor repair offer (deduped + snoozed); lock contention is not corruption.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Records2.pm";

# ---- pure matcher -------------------------------------------------------
is( subs::doctor_corruption_match('DBD::SQLite: database disk image is malformed at ./perl/x.pl'), 'malformed', 'malformed page matches' );
is( subs::doctor_corruption_match('*** in database main ***; malformed database schema (idx1)'), 'malformed', 'malformed schema matches' );
is( subs::doctor_corruption_match('file is not a database (SQLITE_NOTADB)'), 'notadb', 'not-a-database matches' );
is( subs::doctor_corruption_match('SQLITE_CORRUPT: btreeInitPage failed'), 'corrupt', 'corrupt btree matches' );
is( subs::doctor_corruption_match('database is locked'), '', 'lock contention is not corruption' );
is( subs::doctor_corruption_match('database table is locked: appointments'), '', 'table lock is not corruption' );
is( subs::doctor_corruption_match('Use of uninitialized value in concatenation'), '', 'an ordinary error is not a corruption offer' );

# ---- latch + offer orchestration, side effects mocked -------------------
my $stored;
my $notify = 0;
my @set;

no warnings 'redefine';
local *subs::setting_grabber = sub { return $stored; };
local *subs::setting_setter  = sub { my ($h) = @_; $stored = $h->{value}; push @set, $h; return 1; };
local *subs::notification_sender = sub { $notify++; return 1; };

my $malformed = 'DBD::SQLite::db prepare failed: database disk image is malformed';

# first sighting: offer + persist latch + notify
my $r1 = eval { subs::doctor_corruption_offer($malformed); 1 };
ok($r1, 'offer does not die') or diag($@);
is($notify, 1, 'one notification for a new corruption incident');
like($stored, qr/^offered\|malformed:/, 'latch persisted as offered with a fingerprint');
my ($state, $fp, $snooze, $at) = split /\|/, $stored;
is($state, 'offered', 'latch state is offered');
ok($snooze > subs::rightNow(), 'snooze is in the future');

# repeated identical line: deduped, no second notify or latch write
subs::doctor_corruption_offer($malformed);
is($notify, 1, 'identical repeated corruption line does not re-notify');
my $sets_after_first = scalar @set;

# varying wording inside the same snooze also stays quiet (one incident)
subs::doctor_corruption_offer('database disk image is malformed (a different log wording)');
is($notify, 1, 'varying wording inside the snooze stays quiet');
is(scalar @set, $sets_after_first, 'no latch rewrite while snoozed');

# snooze expiry re-arms: an old snooze lets a later corruption offer again
$stored = join('|', 'offered', $fp, 1, $at);   # snooze_until far in the past
subs::doctor_corruption_offer($malformed);
is($notify, 2, 'after the snooze lapses, persistent corruption offers again');
like($stored, qr/^offered\|malformed:/, 'latch re-armed with a fresh snooze');

done_testing();
