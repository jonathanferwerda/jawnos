# tests-for: scripts/persona_audit.pl lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Loader.pm
# covers:    The read-only persona audit. The pure report folds fixture
#            guide_turn rows into volume, landed, rated, liked, latency and
#            model per surface; it filters a window, names the active version,
#            lists promotions and active grants, and flags a surface whose
#            ratings fell. The script is required without running main(). Its
#            --db PATH --json CLI reads only the named store (guide_turn, persona,
#            settings) and never the house database; the default path still loads
#            subroutines.pl.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/scripts/persona_audit.pl";

my $now = 1_700_000_000_000;
my $since = $now - 7 * 86400 * 1000;

my @rows = (
	{ timestamp => $now - 1000, surface => 'guide', action_ok => '1', verdict => '1', latency_ms => '120', model => 'm1' },
	{ timestamp => $now - 2000, surface => 'guide', action_ok => '1', verdict => '0', latency_ms => '80', model => 'm1' },
	{ timestamp => $now - 3000, surface => 'guide', action_ok => '0', verdict => '0', latency_ms => '100', model => 'm1' },
	{ timestamp => $now - 4000, surface => 'voice', action_ok => '1', outcome => 'confirmed', latency_ms => '200', model => 'm2' },
	{ timestamp => $since - 1, surface => 'voice', action_ok => '1', verdict => '1' },
);

my $report = persona_audit_report(\@rows, {
	since => $since,
	days => 7,
	persona => { name => 'Jawn' },
	active => { uuid => 'u3', version => 3 },
	versions => [
		{ version => 3, status => 'active', name => 'Jawn', created_by => 'maya', promoted_by => 'jon' },
		{ version => 2, status => 'retired', name => 'Jawn', created_by => 'jon', promoted_by => 'jon' },
	],
	grants => [
		{ principal => 'jon', grantee => 'maya', role => 'helper', created_by => 'jon' },
		{ principal => 'jon', grantee => 'sam', role => 'guardian', created_by => 'jon', revoked_at => '1' },
	],
});

is($report->{'turns'}, 4, 'the window drops the older row');
is($report->{'rated'}, 3, 'three turns carry a verdict');
is($report->{'liked'}, 1, 'one verdict is a like');
is($report->{'rate'}, 33, 'the overall rate is rounded');
is($report->{'days'}, 7, 'the window length is reported');
is($report->{'persona'}{'name'}, 'Jawn', 'the persona is named');
is($report->{'persona'}{'active_version'}, 3, 'the active version is reported');

my ($guide) = grep { $_->{'surface'} eq 'guide' } @{ $report->{'surfaces'} };
ok($guide, 'the guide surface is present');
is($guide->{'turns'}, 3, 'the guide turns are counted');
is($guide->{'landed'}, 2, 'the guide landed count reads action_ok');
is($guide->{'rated'}, 3, 'the guide rated count is kept');
is($guide->{'liked'}, 1, 'the guide liked count is kept');
is($guide->{'rate'}, 33, 'the guide rate is rounded');
is($guide->{'latency_ms'}, 100, 'the guide latency is averaged');
is($guide->{'model'}, 'm1', 'the newest model is kept');

my ($voice) = grep { $_->{'surface'} eq 'voice' } @{ $report->{'surfaces'} };
is($voice->{'turns'}, 1, 'the voice turns are counted');
is($voice->{'landed'}, 1, 'a confirmed outcome counts as landed');
is($voice->{'rated'}, 0, 'the voice has no verdict');
is($voice->{'rate'}, 0, 'no verdict reads as zero, not a divide');

is(scalar @{ $report->{'drift'} }, 1, 'one surface is flagged as drifting');
is($report->{'drift'}[0]{'surface'}, 'guide', 'the drifting surface is the low-rated one');
is($report->{'drift'}[0]{'rate'}, 33, 'the drift line carries its rate');

is(scalar @{ $report->{'promotions'} }, 2, 'both promoted versions are listed');
is(scalar @{ $report->{'versions'} }, 2, 'every version is listed');
is(scalar @{ $report->{'grants'} }, 1, 'a revoked grant is not reported as active');
is($report->{'grants'}[0]{'role'}, 'helper', 'the active grant keeps its role');
is($report->{'neediness'}{'hits'}, 0, 'the report carries a clean neediness scan');

# The neediness scan: a report-only look for dependency phrases in the persona's
# own answers.
my $needy = persona_audit_neediness([
	{ surface => 'voice', answer => "I missed you. Please don't go.", timestamp => $now },
	{ surface => 'guide', answer => 'Here is the answer.' },
]);
is($needy->{'hits'}, 1, 'one answer carries a dependency phrase');
is($needy->{'by_phrase'}{'i missed you'}, 1, 'the phrase is counted');
is($needy->{'by_phrase'}{"please don't go"}, 1, 'each phrase is counted');
is(scalar @{ $needy->{'turns'} }, 1, 'the turn is named');
is($needy->{'turns'}[0]{'surface'}, 'voice', 'the surface is named');
is_deeply($needy->{'turns'}[0]{'phrases'}, [ 'i missed you', "please don't go" ], 'both phrases are listed');

my $clean = persona_audit_neediness([ { answer => 'The lights are down and the kettle is on.' } ]);
is($clean->{'hits'}, 0, 'a warm, ordinary answer is not neediness');
is_deeply(persona_audit_neediness([]), { hits => 0, by_phrase => {}, turns => [] }, 'an empty scan is clean');

# A surface with fewer than three ratings is not called drift.
my $thin = persona_audit_report(
	[ { timestamp => $now, surface => 'peer', verdict => '0', latency_ms => '10' } ],
	{ since => $since, days => 7 },
);
is(scalar @{ $thin->{'drift'} }, 0, 'a thin sample is not drift');

# An empty window is a clean zero, not a crash.
my $empty = persona_audit_report([], { since => $since, days => 7 });
is($empty->{'turns'}, 0, 'an empty window has no turns');
is_deeply($empty->{'surfaces'}, [], 'an empty window has no surfaces');

# --------------------------------------------------------------- --db throwaway store
my $script_src = read_file("$root/scripts/persona_audit.pl");
like($script_src, qr/require '\.\/perl\/subroutines\.pl';/,
	'without --db the script still loads the house subroutines');
SKIP: {
	eval { require DBI; require DBD::SQLite; 1 }
		or skip 'DBI/DBD::SQLite is not installed', 11;
	my $dir = tempdir('persona-audit-db-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $db_path = "$dir/persona.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table guide_turn (
			uuid text, timestamp text, surface text, answer text, verdict text,
			action_ok text, outcome text, latency_ms text, model text, path text
		)
	});
	$dbh->do(q{
		create table persona (
			uuid text, version integer, status text, name text, created_by text, promoted_by text
		)
	});
	$dbh->do(q{
		create table settings (
			setting text, value text, timestamp text, id integer primary key autoincrement,
			app text, server_time text, device text
		)
	});
	my $now_ms = int(time() * 1000);
	$dbh->do(q{insert into guide_turn (timestamp, surface, answer, verdict, action_ok, outcome, latency_ms, model, path)
		values (?, ?, ?, ?, ?, ?, ?, ?, ?)}, undef,
		$now_ms - 1000, 'voice', 'SECRETANSWER I missed you', '1', '1', 'confirmed', '120', 'm1', 'fast');
	$dbh->do(q{insert into persona (uuid, version, status, name, created_by, promoted_by)
		values (?, ?, ?, ?, ?, ?)}, undef, 'u3', 3, 'active', 'TempPersona', 'maya', 'jon');
	my $grants = encode_json([
		{ principal => 'jon', grantee => 'maya', role => 'helper', created_by => 'jon' },
	]);
	$dbh->do(q{insert into settings (setting, value, app, device) values (?, ?, ?, ?)},
		undef, 'persona_grants', $grants, '__president', 'all');
	$dbh->disconnect;

	my $out = '';
	open(my $fh, '-|', $^X, "$root/scripts/persona_audit.pl", '--db', $db_path, '--json', '--days', '1')
		or die "cannot run persona_audit.pl: $!";
	{
		local $/;
		$out = <$fh> || '';
	}
	close $fh;
	is($? >> 8, 0, 'persona_audit.pl --db exits 0 against a throwaway store');
	my $decoded = eval { decode_json($out) };
	ok(ref $decoded eq 'HASH', 'the CLI prints one JSON object') or BAIL_OUT($out);
	is($decoded->{'turns'}, 1, 'it reads the throwaway guide_turn rows');
	is($decoded->{'surfaces'}[0]{'surface'}, 'voice', 'with the surface the throwaway row names');
	is($decoded->{'persona'}{'name'}, 'TempPersona', 'the persona name comes from the named store');
	is($decoded->{'persona'}{'active_version'}, 3, 'as does the active version');
	is($decoded->{'rate'}, 100, 'and the rating rate');
	is(scalar @{ $decoded->{'grants'} || [] }, 1, 'the grants come from the named settings table');
	is($decoded->{'neediness'}{'hits'}, 1, 'the dependency scan reads the named answers');
	is($decoded->{'neediness'}{'by_phrase'}{'i missed you'}, 1, 'counting the phrase');
	unlike($out, qr/SECRETANSWER/, 'and never carries the answer text in JSON');
}

done_testing();
