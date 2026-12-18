# tests-for: lib/JawnOS/Domain/EvaluationIndex.pm lib/JawnOS/Domain/EvaluationHistory.pm lib/JawnOS/Domain/Budget2.pm lib/JawnOS/Domain/Loader.pm scripts/evaluation_index.pl
# covers:    The machine-local Evaluation report index. Build embeds the sealed
#            reports into a vector-only SQLite file, reuses an unchanged row,
#            queries the nearest report and opens only the winner for its
#            excerpt, appends one report incrementally, re-embeds on a model
#            change, and keeps the index off until the setting is on. No report
#            text is stored in the index.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile tempdir);
use DBI;
use JawnOSTest;

require JawnOS::Domain::EvaluationIndex;
require JawnOS::Domain::EvaluationHistory;
require JawnOS::Domain::Semantic;

my @reports = (
	{ uuid => 'u-coffee', app => 'coffee', timestamp => 1_000, body_hash => 'h-coffee', headline => 'Coffee pace', text => "Coffee pace\n\nThe morning cups climbed \x{2011}." },
	{ uuid => 'u-sleep',  app => 'sleep',  timestamp => 2_000, body_hash => 'h-sleep',  headline => 'Sleep onset', text => "Sleep onset\n\nThe night moved later." },
	{ uuid => 'u-water',  app => 'water',  timestamp => 3_000, body_hash => 'h-water',  headline => 'Water intake', text => "Water intake\n\nThe daily amount rose." },
);

my $state = { mode => 'on', model => 'nomic-embed-text' };
{
	no warnings 'redefine';
	*subs::setting_grabber = sub {
		my ($p) = @_;
		return $state->{'mode'} if ($p->{'setting'} // '') eq 'evaluation_semantic';
		return $state->{'model'} if ($p->{'setting'} // '') eq 'evaluation_index_model';
		return $state->{'request'} if ($p->{'setting'} // '') eq 'evaluation_index_request';
		return undef;
	};
	*subs::semantic_index_path = sub { return '' };
	*subs::evaluation_history_reports = sub { return [ map { { %{$_} } } @reports ] };
	*subs::evaluation_history_report_by_uuid = sub {
		my ($uuid) = @_;
		my ($found) = grep { $_->{'uuid'} eq $uuid } @reports;
		return $found ? { %{$found} } : {};
	};
	*subs::_semantic_embed = sub {
		my ($texts, $model, $opts) = @_;
		my @out;
		foreach my $text ( @{$texts} ) {
			my @v = (0.01, 0.01, 0.01, 0.01);
			$v[0] += 1 if $text =~ /coffee/i;
			$v[1] += 1 if $text =~ /sleep/i;
			$v[2] += 1 if $text =~ /water/i;
			$v[3] += 1 if $text =~ /walk/i;
			push @out, \@v;
		}
		return { ok => 1, model => $model, dim => 4, embeddings => \@out };
	};
	*subs::clock_zone_house = sub { return 'UTC' };
	*subs::clock_zone_text = sub { my ($ts, $zone) = @_; return 'at-' . $ts };
}

my ($fh, $dbfile) = tempfile('jawnos-evaluation-index-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;

# --- build and query -------------------------------------------------------
my @wide;
my $built;
{
	local $SIG{__WARN__} = sub { push @wide, @_ };
	$built = &subs::evaluation_index_build({ path => $dbfile, model => 'nomic-embed-text', batch => 2 });
}
ok($built->{'ok'}, 'the index builds');
is(scalar(grep { /Wide character/ } @wide), 0, 'non-ASCII report text hashes without a wide-character warning');
is($built->{'count'}, 3, 'three reports are indexed');
is($built->{'embedded'}, 3, 'all three are embedded on the first build');
is($built->{'dim'}, 4, 'the vector width is recorded');
my $db = DBI->connect("dbi:SQLite:dbname=$dbfile", '', '', { RaiseError => 1, PrintError => 0 });
my $text_columns = $db->selectall_arrayref('pragma table_info(report)', { Slice => {} }) || [];
is(scalar(grep { ($_->{'name'} // '') =~ /^(?:text|body|excerpt)$/ } @{$text_columns}), 0, 'the index stores no report text column');
$db->disconnect;

my $found = &subs::evaluation_index_query('coffee', 'coffee morning drink pace', { path => $dbfile, limit => 1 });
ok($found->{'ok'}, 'a query answers');
is($found->{'matches'}->[0]->{'app'}, 'coffee', 'the coffee report wins its query');
like($found->{'matches'}->[0]->{'excerpt'}, qr/morning cups/, 'the winner is opened for an excerpt');
is($found->{'matches'}->[0]->{'at'}, 'at-1000', 'the report time is formatted');

my $global = &subs::evaluation_index_query('', 'water amount', { path => $dbfile, limit => 1 });
is($global->{'matches'}->[0]->{'app'}, 'water', 'a query with no scope searches every report');

# --- incremental build -----------------------------------------------------
my $reused = &subs::evaluation_index_build({ path => $dbfile, model => 'nomic-embed-text' });
ok($reused->{'ok'}, 'an unchanged build succeeds');
is($reused->{'embedded'}, 0, 'an unchanged report keeps its vector');

# --- one report appended ---------------------------------------------------
push @reports, { uuid => 'u-walk', app => 'walk', timestamp => 4_000, body_hash => 'h-walk', headline => 'Walk pace', text => "Walk pace\n\nThe walk got longer." };
my $added = &subs::evaluation_index_add('walk', $reports[-1], 'u-walk', { path => $dbfile });
ok($added->{'ok'}, 'a new report appends to the index');
my $status = &subs::evaluation_index_report({ path => $dbfile });
is($status->{'reports'}, 4, 'the index now holds four reports');
my $after_add = &subs::evaluation_index_build({ path => $dbfile, model => 'nomic-embed-text' });
is($after_add->{'embedded'}, 0, 'the appended report is reused by the next build');

# --- a model change re-embeds ---------------------------------------------
my $changed = &subs::evaluation_index_build({ path => $dbfile, model => 'another-model' });
ok($changed->{'ok'}, 'a model change rebuilds');
is($changed->{'embedded'}, 4, 'every report is embedded under the new model');
is($changed->{'model'}, 'another-model', 'the new model is recorded');

# --- the setting gate and model default ------------------------------------
$state->{'mode'} = 'off';
is(&subs::evaluation_index_enabled(), 0, 'the index is off when the mode is off');
$state->{'mode'} = 'on';
is(&subs::evaluation_index_enabled(), 1, 'the setting turns it on');
is(&subs::evaluation_index_mode(), 'on', 'the mode is on');
my $tick_dir = tempdir(CLEANUP => 1);
my $tick_db = "$tick_dir/evaluation_index.db";
my $tick_ok = &subs::evaluation_index_tick({ path => $tick_db });
ok($tick_ok, 'the slow-loop tick builds the missing index');
my $tick_status = &subs::evaluation_index_report({ path => $tick_db });
is($tick_status->{'reports'}, 4, 'the tick indexed the reports');
my $tick_again;
{
	local *subs::evaluation_index_due = sub { return 0 };
	$tick_again = &subs::evaluation_index_tick({ path => $tick_db });
}
ok(!$tick_again, 'a second tick with no request and no due work does nothing');
$state->{'request'} = 9_999_999_999_999;
{
	local *subs::evaluation_index_due = sub { return 0 };
	my $request_dir = tempdir(CLEANUP => 1);
	my $request_ok = &subs::evaluation_index_tick({ path => "$request_dir/evaluation_index.db" });
	ok($request_ok, 'a house request ticks even when the index is otherwise current');
}
my $requested_value;
{
	local *subs::setting_setter = sub { my ($p) = @_; $requested_value = $p->{'value'}; return 1 };
	&subs::evaluation_index_request('test reason');
}
like($requested_value, qr/^\d+\|test reason$/, 'the post-run request names its reason');
$state->{'request'} = '';
my $arm_now = 1_800_000_000_000;
my $arm_a = &subs::evaluation_index_arm('coffee', $arm_now);
my $arm_b = &subs::evaluation_index_arm('coffee', $arm_now);
is($arm_a, $arm_b, 'the A/B arm is deterministic for a scope and week');
ok($arm_a == 0 || $arm_a == 1, 'the A/B arm is yes or no');
$state->{'mode'} = 'ab';
is(&subs::evaluation_index_mode(), 'ab', 'the A/B mode is read');
is(&subs::evaluation_index_enabled(), 1, 'A/B keeps the index enabled');
$state->{'mode'} = 'off';
is(&subs::evaluation_index_arm('coffee', $arm_now), 0, 'an off mode never arms');
$state->{'mode'} = 'on';
is(&subs::evaluation_index_model(), 'nomic-embed-text', 'the model setting wins');
$state->{'model'} = '';
is(&subs::evaluation_index_model(), 'nomic-embed-text', 'without a setting the benchmark winner is the default');

# --- query text ------------------------------------------------------------
my $query = &subs::evaluation_index_query_text('coffee', { text => 'The cups climbed.' }, {});
like($query, qr/coffee/, 'the query text names the scope');
like($query, qr/cups climbed/, 'and carries the previous report');
	my $first = &subs::evaluation_index_query_text('coffee', undef, { constructs => [ 'action' ], tasks => [ { task => 'buy beans' } ] });
like($first, qr/buy beans/, 'with no previous report the current task is the query');

# --- the CLI's default argument shape -------------------------------------
{
	my $script = "$FindBin::Bin/../scripts/evaluation_index.pl";
	open(my $cli, '-|', $^X, $script, '--self-test') or die "self-test: $!";
	local $/;
	my $out = <$cli> // '';
	close $cli;
	is($? >> 8, 0, 'the index CLI self-test exits zero');
	like($out, qr/self-test OK/, 'the CLI reports the default argument shape');
}

# A long model build inside the evaluation loop renews the resident lease per batch.
like(read_file("$FindBin::Bin/../lib/JawnOS/Domain/EvaluationIndex.pm"),
	qr/for \(my \$i = 0;.*?subprocessor_keepalive\(\).*?&_semantic_embed.*?subprocessor_keepalive\(\)/s,
	'the report index keeps its resident lease alive per embedding batch');

done_testing();
