# tests-for: lib/JawnOS/Domain/GuideAudit.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Name.pm scripts/guide_audit.pl docs/guide-learning.md
# covers:    The house audit marker (guide_audit_marker): the domain read/write
#           helpers, the house-wide setting list, the report's since/window and
#           marker fields, and the CLI's default window since the last audit with
#           --days/--since overrides and a saved marker after every report.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/scripts/guide_audit.pl";
require JawnOS::Domain::Loader;

# --------------------------------------------------------------- the domain
is_deeply([ grep { !subs::provides($_) } qw(guide_audit_marker guide_audit_marker_set) ], [],
	'both audit marker helpers are registered in the domain loader');

my $name = read_file("$root/lib/JawnOS/Domain/Name.pm");
like($name, qr/guide_audit_cadence guide_audit_enabled guide_audit_marker/,
	'the audit marker is in the house-wide audit setting list');

{
	no warnings 'redefine';
	my (%store, %saved);
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} }; };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$saved{ $h->{'setting'} } = { %{$h} };
		$store{ $h->{'setting'} } = $h->{'value'};
		return {};
	};
	local *subs::rightNow = sub { 1_700_000_000_000 };

	is(subs::guide_audit_marker(), 0, 'no marker reads as zero');
	ok(subs::guide_audit_marker_set(1234567), 'a marker can be saved');
	is($saved{'guide_audit_marker'}{'app'}, '__president', 'in the house settings app');
	is($saved{'guide_audit_marker'}{'setting'}, 'guide_audit_marker', 'under the marker setting');
	is($saved{'guide_audit_marker'}{'device'}, 'all', 'on the house row');
	is($saved{'guide_audit_marker'}{'value'}, '1234567', 'carrying the moment');
	is(subs::guide_audit_marker(), 1234567, 'and reads back the saved moment');
	$store{'guide_audit_marker'} = 'not-a-number';
	is(subs::guide_audit_marker(), 0, 'an unreadable marker reads as zero');
	ok(subs::guide_audit_marker_set(), 'a bare set uses now');
	is($saved{'guide_audit_marker'}{'value'}, '1700000000000', 'with rightNow');
}

# --------------------------------------------------------------- the report
my $now = 2_000_000_000_000;
my $at = sub { return $now - $_[0] * 1000 };
my @rows = (
	{ timestamp => $now - 10 * 86400000, uuid => 'old', surface => 'act', path => 'fast', question => 'old turn' },
	{ timestamp => $now - 3600 * 1000, uuid => 'new', surface => 'act', path => 'fast', question => 'new turn' },
);
{
	my $since = $now - 2 * 3600 * 1000;
	my $rep = guide_audit_report(\@rows, $now, days => 7, since => $since, since_source => 'marker', marker => 12345);
	is($rep->{'total'}, 1, 'the since boundary drops turns before it');
	is($rep->{'since'}, $since, 'the report carries the window start');
	is($rep->{'since_source'}, 'marker', 'and where the window came from');
	is($rep->{'marker_before'}, 12345, 'and the marker it started after');
}
is_deeply(_guide_audit_since_ms('2026-12-20'),
	Time::Local::timelocal(0, 0, 0, 20, 11, 2026) * 1000,
	'an ISO date parses to local midnight milliseconds');
is(_guide_audit_since_ms('1797700000000'), 1797700000000,
	'epoch milliseconds pass through');
ok(!defined _guide_audit_since_ms('yesterday'), 'an unreadable --since is refused');

# --------------------------------------------------------------- the CLI --db
SKIP: {
	eval { require DBI; require DBD::SQLite; 1 }
		or skip 'DBI/DBD::SQLite is not installed', 18;
	my $dir = tempdir('guide-audit-marker-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $db_path = "$dir/guide.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table guide_turn (
			uuid text, timestamp text, conversation text, question text, answer text,
			action text, action_args text, action_ok text, action_app text,
			outcome text, path text, device text, verify_miss text, surface text
		)
	});
	$dbh->do(q{
		create table settings (
			setting text, value text, timestamp text, id integer primary key autoincrement,
			app text, server_time text, device text
		)
	});
	my $now_ms = int(time() * 1000);
	$dbh->do('insert into guide_turn (uuid, timestamp, surface, question, action, action_ok, outcome, path) values (?, ?, ?, ?, ?, ?, ?, ?)',
		undef, 'old-turn', $now_ms - 2 * 86400000, 'act', 'old question', 'app', '1', 'ran', 'fast');
	$dbh->disconnect;

	my $run = sub {
		my (@args) = @_;
		my $out = '';
		open(my $fh, '-|', $^X, "$root/scripts/guide_audit.pl", @args, '--db', $db_path)
			or die "cannot run guide_audit.pl: $!";
		local $/;
		$out = <$fh> || '';
		close $fh;
		return ($? >> 8, $out);
	};
	my $marker_row = sub {
		my $h = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', { RaiseError => 1, PrintError => 0 });
		my $row = $h->selectrow_hashref(q{select * from settings where app = '__president' and setting = 'guide_audit_marker' and device = 'all'});
		$h->disconnect;
		return $row || {};
	};

	my ($code, $out) = $run->('--json');
	is($code, 0, 'the first report exits cleanly');
	my $first = eval { decode_json($out) } || {};
	is($first->{'total'}, 1, 'with no marker yet it keeps the seven-day default window');
	is($first->{'since_source'}, 'default', 'and names the default source');
	my $row = $marker_row->();
	like($row->{'value'} // '', qr/^\d+$/, 'the report saves the audit marker');
	my $marker1 = 0 + ($row->{'value'} // 0);
	cmp_ok($marker1, '>', 0, 'to a real epoch millisecond time');
	cmp_ok($marker1, '>', $now_ms - 60000, 'near the report read');
	cmp_ok(abs($marker1 - $now_ms), '<', 60000, 'within a minute of the test clock');

	# A turn at the marker is inside the next default audit; the 2-day-old row
	# before the marker is not reviewed again.
	$dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('insert into guide_turn (uuid, timestamp, surface, question, action, action_ok, outcome, path) values (?, ?, ?, ?, ?, ?, ?, ?)',
		undef, 'new-turn', "$marker1", 'act', 'new question', 'app', '1', 'ran', 'fast');
	$dbh->disconnect;

	($code, $out) = $run->('--json');
	is($code, 0, 'the second report exits cleanly');
	my $second = eval { decode_json($out) } || {};
	is($second->{'total'}, 1, 'the second report looks only from the marker');
	is($second->{'since_source'}, 'marker', 'saying the window came from the marker');
	is($second->{'marker_before'}, $marker1, 'and reporting the marker it started after');
	is($second->{'since'}, $marker1, 'with the marker as the window start');
	is($second->{'marker'}, $second->{'generated_at'}, 'and saving its own time as the new marker');

	($code, $out) = $run->('--json', '--days', '7');
	is($code, 0, 'an explicit --days report exits cleanly');
	my $by_days = eval { decode_json($out) } || {};
	is($by_days->{'total'}, 2, '--days ignores the marker and reads the whole window');
	is($by_days->{'since_source'}, 'days', 'and names the days source');

	($code, $out) = $run->('--json', '--since', $now_ms - 3 * 86400000);
	is($code, 0, 'an explicit --since report exits cleanly');
	my $by_since = eval { decode_json($out) } || {};
	is($by_since->{'total'}, 2, '--since reads from the requested moment');
	is($by_since->{'since_source'}, 'since', 'and names the since source');

	my $help = '';
	open(my $hf, '-|', $^X, "$root/scripts/guide_audit.pl", '--help') or die "cannot run --help: $!";
	local $/;
	$help = <$hf> || '';
	close $hf;
	like($help, qr/--since TIME/, 'the help names the explicit --since window');
	like($help, qr/guide_audit_marker/, 'and names the saved audit marker');
}

done_testing();
