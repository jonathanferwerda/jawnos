# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/EvaluationHistory.pm lib/JawnOS/Domain/Budget2.pm lib/JawnOS/Domain/Accounting.pm scripts/evaluation_correlation_audit.pl
# covers:    The persistence half of Evaluation's correlations. A pair seen in
#            one report is a watch item; the model's Link is refused, autolink
#            files nothing, and a linked pair is not pruned until the history
#            keeps naming it. The evidence window defaults to 180 days and is
#            clamped to 30..365.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require JawnOS::Domain::Evaluation;
require JawnOS::Domain::EvaluationHistory;
require JawnOS::Domain::Name;
require JawnOS::Domain::File;

my ($fh, $dbfile) = tempfile('jawnos-evaluation-correlations-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, '
	. 'subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table evaluation_history (uuid text unique, app text, kind text, timestamp text, '
	. 'server_time text, ost text, device text, model text, depth text, run text, tokens_in text, '
	. 'tokens_out text, body text, body_hash text, schema_version text)');
$db->query('create table appointments (app text, app_uuid text, timestamp text, duration text, stop_timestamp text, quantity text, unit text, server_time text, ost text, uuid text unique)');

my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

our $TEST_KEY = 'evaluation-correlation-test-key';
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $TEST_KEY };
}

my $now = &subs::rightNow();
my $seq = 0;
sub store_evidence {
	my ($app, $age_days, $evidence) = @_;
	my $report = {
		text => "Evidence for $app\n\nbody",
		mentions => [ $app ],
		machine => 'test',
		model => 'test-model',
		run => 'eval:correlation:' . $app . ':' . $age_days . ':' . $seq++,
		timestamp => $now - $age_days * 86400000,
		depth => 'full',
		evidence => $evidence,
	};
	my $stored = &subs::evaluation_report_store($app, $report);
	die 'store failed: ' . ($stored->{'error'} // '?') unless $stored->{'ok'};
	return $stored;
}

# --- the evidence window ---------------------------------------------------
{
	&subs::setting_setter({ app => '__president', setting => 'evaluation_evidence_days', device => 'all', value => '500' });
	is(&subs::evaluation_evidence_days(), 365, 'a window above a year is clamped to 365');
	&subs::setting_setter({ app => '__president', setting => 'evaluation_evidence_days', device => 'all', value => '5' });
	is(&subs::evaluation_evidence_days(), 30, 'a window below 30 days is clamped to 30');
	&subs::setting_setter({ app => '__president', setting => 'evaluation_evidence_days', device => 'all', value => '120' });
	is(&subs::evaluation_evidence_days(), 120, 'a valid window is used as written');
}

my @related;
{
	no warnings 'redefine';
	*subs::evaluation_relate = sub {
		my ($app, $other) = @_;
		push @related, [ $app, $other ];
		return { app => $other, construct => 'thing', their_construct => 'thing' };
	};
}

# --- the model may not link a one-report pair ------------------------------
{
	my $briefing = { related => [ { app => 'b', correlation => { r => 0.85 } } ] };
	my $once = &subs::evaluation_linker('a', 'b', $briefing);
	ok($once && $once->{'skipped'}, 'a pair seen only now is not linked');
	like($once->{'skipped'}, qr/persisted/, 'the refusal says the pair has not persisted');
	is(scalar @related, 0, 'nothing was filed');

	&store_evidence('a', 20, {
		related => [ { app => 'b', correlation => { r => 0.85 } } ],
		around => [ { app => 'b', hits => 8, of => 12, lift => 3.2 } ],
	});
	&store_evidence('a', 10, {
		related => [ { app => 'b', correlation => { r => 0.84 } } ],
		around => [ { app => 'b', hits => 7, of => 12, lift => 3.1 } ],
	});
	my $twice = &subs::evaluation_linker('a', 'b', $briefing);
	ok($twice && !$twice->{'skipped'}, 'a pair that persisted is linked');
	is($twice->{'app'}, 'b', 'the linked app is named');
	is(scalar @related, 1, 'one pair was filed');
}

# --- autolink waits for the history ----------------------------------------
{
	my @filed;
	{
		no warnings 'redefine';
		*subs::evaluation_relate = sub {
			my ($app, $other) = @_;
			push @filed, $other;
			return { app => $other, construct => 'thing' };
		};
	}
	# a is already known to co-occur with b from the two reports above
	my $out = &subs::evaluation_autolink('a', undef, 8, [
		{ app => 'b', lift => 3.5, hits => 6 },
		{ app => 'c', lift => 4.0, hits => 9 },
	]);
	is_deeply([ map { $_->{'app'} } @{$out} ], [ 'b' ], 'only the persisted neighbour is filed');
	is_deeply(\@filed, [ 'b' ], 'the one-report neighbour is not filed');
}

# --- prune keeps a persisted pair and drops a quiet one --------------------
{
	my %standing_evidence = (
		around => [ { app => 'b', hits => 8, of => 12, lift => 3.2 } ],
	);
	&store_evidence('prune', 20, \%standing_evidence);
	&store_evidence('prune', 10, \%standing_evidence);
	&store_evidence('prune', 1, \%standing_evidence);

	for my $i ( 1 .. 10 ) {
		&subs::db_insert('appointments', {
			app => 'prune', timestamp => $now - $i * 1000, duration => 1000,
			uuid => 'prune-appointment-' . $i,
		});
	}

	my %removed;
	{
		no warnings 'redefine';
		*subs::settings_grabber = sub {
			my ($p) = @_;
			if ($p->{'uuid'}) {
				my ($other) = $p->{'uuid'} =~ /^uuid-(.+)$/;
				return $other ? { app => $other, uuid => $p->{'uuid'}, pos => 'thing' } : {};
			}
			my $app = $p->{'app'} // '';
			return {
				app => $app, uuid => 'uuid-' . $app, pos => 'thing',
				sc_thing => encode_json([ 'uuid-b', 'uuid-c' ]),
			} if $app eq 'prune';
			return { app => $app, uuid => 'uuid-' . $app, pos => 'thing' };
		};
		*subs::evaluation_context_scan = sub { return [] };
		*subs::evaluation_conditions = sub { return [] };
		*subs::evaluation_unrelate = sub {
			my ($app, $other) = @_;
			$removed{$other} = 1;
			return { app => $other, removed => 1 };
		};
		my $pruned = &subs::evaluation_prune('prune', undef, 4);
		is_deeply([ sort @{$pruned} ], [ 'c' ], 'the quiet pair is removed');
		ok(!$removed{'b'}, 'the persisted pair is kept');
		ok($removed{'c'}, 'the pair with no history is removed');
	}
}

# --- the read-only audit ---------------------------------------------------
{
	my $script = "$FindBin::Bin/../scripts/evaluation_correlation_audit.pl";
	require $script;
	my $decision = main::evaluation_correlation_audit_decision('around',
		{ lift => 3.5, hits => 6 },
		{ seen => 2, first_seen => $now - 8 * 86400000, last_seen => $now },
		$now);
	ok($decision->{'would_link'}, 'the audit marks a persisted strong pair as a link');
	my $one = main::evaluation_correlation_audit_decision('around',
		{ lift => 3.5, hits => 6 }, undef, $now);
	ok(!$one->{'would_link'}, 'the audit does not link a one-report pair');

	open(my $fh, '-|', $^X, $script, '--help') or die "audit help: $!";
	local $/;
	my $help = <$fh> // '';
	close $fh;
	is($? >> 8, 0, 'the audit --help exits zero');
	like($help, qr/read-only/, 'the audit says it writes nothing');
}

done_testing();
