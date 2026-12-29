# tests-for: lib/JawnOS/Domain/Hang.pm lib/JawnOS/Domain/Appointment.pm perl/utility_jobs.pl perl/gb/01_state_and_defaults.pl
# covers:    the clothesline utility no longer rebuilds its learned head on
#            every idle wake: a background hang reuses the stored head while
#            the person's last step and house day are unchanged and the head
#            is within its cadence, a new day or an expired cadence rebuilds,
#            and a press or a settings/default hang still recomputes. The
#            freshness marker records the house day and refreshes its hang
#            stamp when the head is rebuilt, the utility wakes on its own
#            thirty-minute beat and leaves the Fast pool (old untouched rows
#            migrate), and the last-step read uses the timestamp index with
#            the old expression query as fallback. The banked predictor is
#            reused while fresh.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(decode_json encode_json);
use RepoSource;
use JawnOSTest;

my $root = repo_root();

# ---------------------------------------------------------------- a fresh database
my $schema = read_file("$root/database/schema.sql");
my @statements = grep { /\S/ } split /;[ \t]*\n/, $schema;
my ($fh, $file) = tempfile('jawnos-cadence-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $file);
my $db = $sql->db;
my @failed;
for my $i (0 .. $#statements) {
	my $ok = eval { $db->query($statements[$i]); 1 };
	push @failed, 'statement ' . ($i + 1) . ': ' . ($@ || 'failed') unless $ok;
}
is_deeply(\@failed, [], 'every schema statement executes') or diag(join("\n", @failed));
my @stat = stat($file);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database => $file,
	db => $db,
	dbh => $db->dbh,
	sql => $sql,
	pid => $$,
	dev => $stat[0],
	ino => $stat[1],
};

my $t0 = JawnOSTest::ts(2026, 12, 15, 12, 0, 0);
my $now = $t0;
local *subs::rightNow = sub { return $now };
subs::preload($_) for qw(rightNow subprocessor clothesline_last_step clothesline_daily_hours
	clothesline_head_build hang_to_dry clothesline_house_setting clothesline_predictor_refresh
	clothesline_predictor_build cache_get);
local *subs::subprocessor = sub { return 1 };

# One real step so hang_to_dry has a local last_step to compare the marker to.
$db->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'coffee', 'cadence-step-1', 'stop', $now - 60000, 'press', '', '');

# Count the expensive rebuilds without running the real scan.
my ($daily_calls, $head_calls) = (0, 0);
my $day_start = $now - 3600000;
local *subs::clothesline_daily_hours = sub {
	$daily_calls++;
	return {
		apps => {}, sessions => [], done => {}, done_ms => {},
		current => { start => $day_start }, day => { start => $day_start },
		running => {}, pause => 3600000,
	};
};
local *subs::clothesline_head_build = sub {
	$head_calls++;
	return { head => [ { app => 'coffee', wave => 0 } ], wave => 0, list => [] };
};

# ---------------------------------------------------------------- the cadence guard
&subs::hang_to_dry(reuse_fresh => 1);
is($daily_calls, 1, 'the first background hang builds the learned day');
is($head_calls, 1, 'and builds the head');
my $meta1 = decode_json(&subs::clothesline_house_setting('__president', 'clothesline_meta') || '{}');
is($meta1->{'last_step'}, $now - 60000, 'the marker records the step it was built from');
is($meta1->{'at'}, $t0, 'and when it was built');
ok(defined $meta1->{'day'} && length $meta1->{'day'}, 'and the house day it belongs to');

$now = $t0 + 30 * 60 * 1000;
&subs::hang_to_dry(reuse_fresh => 1);
is($daily_calls, 1, 'a background hang on the same step and day reuses the stored head');
is($head_calls, 1, 'without rebuilding it');
my $meta2 = decode_json(&subs::clothesline_house_setting('__president', 'clothesline_meta') || '{}');
is($meta2->{'at'}, $t0, 'and does not move the hang stamp');

$now = $t0 + 60 * 60 * 1000;
&subs::hang_to_dry(reuse_fresh => 1);
is($daily_calls, 2, 'a head past its cadence window is rebuilt even with the same step');
is($head_calls, 2, 'and its head is built too');
my $meta3 = decode_json(&subs::clothesline_house_setting('__president', 'clothesline_meta') || '{}');
is($meta3->{'at'}, $now, 'the rebuild refreshes the hang stamp');

# A same-step hang inside the old ten-minute marker adopts the stored head,
# as it always did; once that marker is stale a settings/default hang still
# recomputes, since only the utility asks for the longer background window.
$now = $t0 + 65 * 60 * 1000;
&subs::hang_to_dry();
is($daily_calls, 2, 'a same-step hang inside the cross-machine marker reuses it');
is($head_calls, 2, 'without rebuilding the head');
$now = $t0 + 75 * 60 * 1000;
&subs::hang_to_dry();
is($daily_calls, 3, 'a settings/default hang past the marker recomputes the day');
is($head_calls, 3, 'and recomputes the head');

# A press told to reuse keeps the hung head; the press path is unchanged.
&subs::hang_to_dry(reuse_head => 1);
is($daily_calls, 3, 'a press with reuse_head keeps the stored head');
is($head_calls, 3, 'without rebuilding it');

# The hung assembly carries the occurrence due minute onto the line items,
# so the reach trim can keep a due pill in the next wave (sleep at 1am).
{
	local *subs::clothesline_head_build = sub {
		return { head => [
			{ app => 'programming', wave => 3 },
			{ app => 'bed', wave => 3, delta_min => -90, elapsed_min => 100 },
			{ app => 'sleep', wave => 4, delta_min => 60, elapsed_min => 170, hour => 3 },
			{ app => 'far_future', wave => 5, delta_min => 400, elapsed_min => 900 },
		], wave => 3, subwave => 3, list => [] };
	};
	$db->query(q{delete from settings where app = '__president' and setting = 'clothesline_meta'});
	&subs::hang_to_dry();
	my $hung = decode_json(&subs::clothesline_house_setting('__president', 'clothesline') || '[]');
	my @hung_head = map { $_->{'app'} } grep { $_->{'head'} } @{$hung};
	is_deeply(\@hung_head, [qw(programming bed sleep)],
		'a due sleep in the next wave survives assembly and the reach trim');
}

# ---------------------------------------------------------------- the last step
$db->query(q{delete from appointments where uuid like 'cadence-%'});
$db->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'tea', 'cadence-old', 'stop', '999999999999', 'press', '', '');
is(&subs::clothesline_last_step($now), 999999999999,
	'an older-shorter timestamp still answers through the expression fallback');
$db->query(q{delete from appointments where uuid like 'cadence-%'});
$db->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'coffee', 'cadence-step-1', 'stop', $t0 - 60000, 'press', '', '');
$db->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'coffee', 'cadence-nav', 'stop', $t0 - 30000, '', '', 'navigation');
is(&subs::clothesline_last_step($t0), $t0 - 60000,
	'the indexed read finds the newest own step and still skips a newer navigation row');

# ---------------------------------------------------------------- the predictor cache
$db->query(q{delete from cache where context = 'clothesline_predictor'});
$db->query(q{insert into appointments (app, uuid, type, timestamp, source, source_uuid, subtype) values (?,?,?,?,?,?,?)},
	'water', 'cadence-step-2', 'stop', $t0 - 3600000, 'press', '', '');
$now = $t0;
my $build_calls = 0;
my $real_build = \&subs::clothesline_predictor_build;
local *subs::clothesline_predictor_build = sub {
	$build_calls++;
	return $real_build->(@_);
};
my $built = &subs::clothesline_predictor_refresh();
is($built, 1, 'the first refresh builds and banks the predictor');
is($build_calls, 1, 'through the model builder once');
my $banked1 = &subs::cache_get({ app => '__president', context => 'clothesline_predictor' });
ok(ref $banked1 eq 'HASH' && ($banked1->{'gtotal'} || 0) > 0, 'with a banked model');
$now = $t0 + 30 * 60 * 1000;
my $again = &subs::clothesline_predictor_refresh();
is($again, 0, 'a fresh predictor cache is reused on the next wake');
is($build_calls, 1, 'without calling the builder again');
my $banked2 = &subs::cache_get({ app => '__president', context => 'clothesline_predictor' });
is($banked2->{'built_at'}, $banked1->{'built_at'}, 'and the built stamp does not move');

# ---------------------------------------------------------------- the wiring
my $defaults = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($defaults, qr/'clothesline' => \{ interval => 30 \* 60, toggle => 'off', timeout => 180 \}/,
	'the clothesline keeps its own thirty-minute beat');
unlike($defaults, qr/'clothesline' => \{[^}]*group => 'fast'/,
	'and no longer rides the Fast pool');

my $jobs = read_file("$root/perl/utility_jobs.pl");
like($jobs, qr/hang_to_dry\(reuse_fresh => 1\)/,
	'the utility hang asks for the background head reuse');
like($jobs, qr/->\{'clothesline'\}->\{'group'\} \/\/ ''\) eq 'fast'.*?== 300/s,
	'an untouched old clothesline row leaves the Fast pool');
like($jobs, qr/->\{'clothesline'\}->\{'interval'\} = 30 \* 60/,
	'and takes the new thirty-minute pace');

done_testing();
