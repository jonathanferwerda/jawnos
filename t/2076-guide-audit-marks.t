# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/DataCatalog.pm database/schema.sql scripts/guide_audit.pl docs/guide-learning.md
# covers:    The Guide audit's marks: what was done about a bad turn. schema.sql
#           and Migrations carry fix_state (worked/corrected), fix_at and
#           fix_note on guide_turn; guide_turn_audit_mark writes and clears them
#           (bounded and redacted note); guide_audit_report surfaces each miss's
#           turn uuid and fix state, counts open/worked/corrected, sorts
#           unresolved ahead of corrected, and its semantic-pressure verdict
#           counts only unresolved misses; --mark is guide_audit.pl's one write
#           path and works against the house ledger or a --db store.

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

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(guide_turn_open guide_turn_audit_mark update_database);
require './perl/help.pl';
require(root() . '/scripts/guide_audit.pl');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-audit-marks-test' });
subs::update_database({});

my $root = root();
my $schema = read_file("$root/database/schema.sql");
like($schema, qr/fix_state VARCHAR\(25\)/, 'schema.sql carries the audit fix state');
like($schema, qr/fix_at VARCHAR\(25\)/, 'schema.sql carries the fix timestamp');
like($schema, qr/fix_note VARCHAR\(255\)/, 'schema.sql carries the fix note');

my $cols = subs::db_query('select name from pragma_table_info(?)', 'guide_turn')->hashes;
my %col = map { $_->{'name'} => 1 } @{$cols};
ok($col{'fix_state'} && $col{'fix_at'} && $col{'fix_note'},
	'the migrated guide_turn carries all three audit mark columns');

require JawnOS::Domain::Loader;
is_deeply([ grep { !subs::provides($_) } qw(guide_turn_audit_mark) ], [],
	'guide_turn_audit_mark is registered in the domain loader');

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

# --------------------------------------------------------------- the helper
my $turn = subs::guide_turn_open({
	surface => 'act', path => 'model', action => 'app', action_app => 'budget',
	action_ok => 0, outcome => 'failed', question => 'how much cash do I have?',
	answer => 'The balance is Cash at 0.00.',
});
ok(defined $turn && length $turn, 'a turn opens');
my $row = turn_by_uuid($turn);
ok(!defined $row->{'fix_state'} || $row->{'fix_state'} eq '',
	'a fresh turn has no audit mark');

is(subs::guide_turn_audit_mark($turn, 'worked', 'patched lib/JawnOS/Domain/Budget.pm:534'), 1,
	'worked marks the bad turn');
$row = turn_by_uuid($turn);
is($row->{'fix_state'}, 'worked', 'and stores the worked state');
is($row->{'fix_note'}, 'patched lib/JawnOS/Domain/Budget.pm:534', 'with its pointer note');
like($row->{'fix_at'} // '', qr/^\d+$/, 'and the mark timestamp');

is(subs::guide_turn_audit_mark($turn, 'corrected'), 1,
	'corrected marks the call fixed without repeating the note');
$row = turn_by_uuid($turn);
is($row->{'fix_state'}, 'corrected', 'and stores the corrected state');
is($row->{'fix_note'}, 'patched lib/JawnOS/Domain/Budget.pm:534',
	'while keeping the earlier note');

is(subs::guide_turn_audit_mark($turn, 'corrected', 'token=supersecret ' . ('x' x 400)), 1,
	'a new note is accepted');
$row = turn_by_uuid($turn);
unlike($row->{'fix_note'}, qr/supersecret/, 'a credential-shaped assignment is redacted');
like($row->{'fix_note'}, qr/token=\[redacted\]/, 'and named as redacted');
cmp_ok(length($row->{'fix_note'}), '<=', 255, 'the note is bounded');

is(subs::guide_turn_audit_mark($turn, 'open'), 1, 'open clears the mark');
$row = turn_by_uuid($turn);
is($row->{'fix_state'} // '', '', 'fix_state is blank again');
is($row->{'fix_note'} // '', '', 'fix_note is cleared');
is($row->{'fix_at'} // '', '', 'fix_at is cleared');

is(subs::guide_turn_audit_mark($turn, 'nonsense'), 0, 'an unknown state is refused');
is(subs::guide_turn_audit_mark('no-such-turn', 'worked'), 0, 'an unknown turn is refused');
is(subs::guide_turn_audit_mark($turn, 'fixed'), 1, 'fixed is an alias for corrected');
is(turn_by_uuid($turn)->{'fix_state'}, 'corrected', 'and stores corrected');

# --------------------------------------------------------------- the report
my $now = 2_000_000_000_000;
my $at = sub { return $now - $_[0] * 1000 };
my @rows = (
	{ timestamp => $at->(1), uuid => 'turn-open', surface => 'act', path => 'fast',
	  question => 'open miss', outcome => 'failed', action_ok => '0' },
	{ timestamp => $at->(2), uuid => 'turn-worked', surface => 'act', path => 'fast',
	  question => 'worked miss', outcome => 'failed', action_ok => '0',
	  fix_state => 'worked', fix_at => $at->(2) + 50, fix_note => 'code touched' },
	{ timestamp => $at->(3), uuid => 'turn-corrected', surface => 'act', path => 'fast',
	  question => 'corrected miss', outcome => 'failed', action_ok => '0',
	  fix_state => 'corrected', fix_at => $at->(3) + 50, fix_note => 'fixed at file:1' },
	{ timestamp => $at->(4), uuid => 'turn-good', surface => 'act', path => 'fast',
	  question => 'good turn', outcome => 'verified', action_ok => '1' },
);
my $report = guide_audit_report(\@rows, $now, days => 7, limit => 10);
my $misses = $report->{'misses'};
is($misses->{'total'}, 3, 'three misses are counted');
is($misses->{'unresolved'}, 2, 'two are unresolved');
is($misses->{'corrected'}, 1, 'one is corrected');
is($misses->{'worked'}, 1, 'one has code worked on');
is_deeply($misses->{'fix'}, { open => 1, worked => 1, corrected => 1 },
	'the fix counts name each state');
is_deeply([ map { $_->{'uuid'} } @{ $misses->{'items'} } ],
	[ 'turn-open', 'turn-worked', 'turn-corrected' ],
	'open and worked misses sort ahead of corrected ones');
is($misses->{'items'}[0]{'fix_state'}, '', 'the open item carries a blank state');
is($misses->{'items'}[1]{'fix_state'}, 'worked', 'the worked item carries its state');
is($misses->{'items'}[2]{'fix_state'}, 'corrected', 'the corrected item carries its state');
is($misses->{'items'}[2]{'fix_note'}, 'fixed at file:1', 'and its note');
is($misses->{'items'}[2]{'fix_at'}, $at->(3) + 50, 'and its timestamp');
is($misses->{'semantic_pressure'}{'misses'}, 2,
	'pressure counts only unresolved misses');
like($misses->{'semantic_pressure'}{'text'}, qr/2 miss\(es\)/,
	'and the text names the unresolved count');

my $print_text = '';
{
	local *STDOUT;
	open(STDOUT, '>', \$print_text) or die "capture stdout: $!";
	guide_audit_print($report);
}
like($print_text, qr/^fix marks: 1 worked, 1 corrected, 1 open$/m,
	'the human report counts the fix marks');
like($print_text, qr/^    turn: turn-corrected$/m, 'each miss names its turn uuid');
like($print_text, qr/^    fix: corrected - fixed at file:1$/m,
	'and prints its fix state and note');

my @all_fixed = (
	{ timestamp => $at->(1), uuid => 'turn-ready', surface => 'act', path => 'fast',
	  question => 'corrected miss', outcome => 'failed', action_ok => '0',
	  fix_state => 'corrected', fix_note => 'fixed' },
);
my $fixed_report = guide_audit_report(\@all_fixed, $now, days => 7, limit => 10);
is($fixed_report->{'misses'}{'unresolved'}, 0, 'a corrected miss leaves nothing unresolved');
is($fixed_report->{'misses'}{'semantic_pressure'}{'sufficient'}, 1,
	'and the lexical/fast path reads sufficient again');
like($fixed_report->{'misses'}{'semantic_pressure'}{'text'}, qr/1 corrected/,
	'with the corrected count named');

# --------------------------------------------------------------- --mark CLI
SKIP: {
	eval { require DBI; require DBD::SQLite; 1 }
		or skip 'DBI/DBD::SQLite is not installed', 16;
	my $dir = tempdir('guide-audit-mark-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $db_path = "$dir/guide.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do(q{
		create table guide_turn (
			uuid text, timestamp text, conversation text, question text, answer text,
			action text, action_args text, action_ok text, action_app text,
			outcome text, path text, device text, verify_miss text,
			fix_state text, fix_at text, fix_note text
		)
	});
	$dbh->do(q{
		create table settings (
			setting text, value text, timestamp text, id integer primary key autoincrement,
			app text, server_time text, device text
		)
	});
	my $now_ms = int(time() * 1000);
	$dbh->do(q{insert into guide_turn (uuid, timestamp, question, action, action_ok, action_app, outcome, path)
		values (?, ?, ?, ?, ?, ?, ?, ?)},
		undef, 'bad-turn', $now_ms - 1000, 'how much cash?', 'app', '0', 'budget', 'failed', 'model');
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
	my ($code, $out) = $run->('--mark', 'bad-turn=worked', '--note', 'touched file:1', '--json');
	is($code, 0, '--mark worked exits 0');
	my $decoded = eval { decode_json($out) } || {};
	is($decoded->{'ok'}, 1, 'and prints ok JSON');
	is($decoded->{'state'}, 'worked', 'with the state');
	my $check = sub {
		my $h = DBI->connect("dbi:SQLite:dbname=$db_path", '', '', { RaiseError => 1, PrintError => 0 });
		my $row = $h->selectrow_hashref('select * from guide_turn where uuid = ?', undef, 'bad-turn');
		$h->disconnect;
		return $row || {};
	};
	my $row = $check->();
	is($row->{'fix_state'}, 'worked', 'the row stores worked');
	is($row->{'fix_note'}, 'touched file:1', 'and the note');

	($code, $out) = $run->('--mark', 'bad-turn=corrected', '--json');
	is($code, 0, '--mark corrected exits 0');
	$row = $check->();
	is($row->{'fix_state'}, 'corrected', 'the row stores corrected');
	is($row->{'fix_note'}, 'touched file:1', 'and keeps the earlier note');

	($code, $out) = $run->('--json', '--days', '1');
	is($code, 0, 'the report reads the marked ledger');
	$decoded = eval { decode_json($out) } || {};
	is($decoded->{'misses'}{'corrected'}, 1, 'and reports the corrected miss');
	is($decoded->{'misses'}{'unresolved'}, 0, 'with nothing unresolved');

	($code, $out) = $run->('--mark', 'bad-turn=open', '--json');
	is($code, 0, '--mark open exits 0');
	$row = $check->();
	is($row->{'fix_state'} // '', '', 'and clears the row mark');

	($code, $out) = $run->('--mark', 'bad-turn=sideways', '--json');
	is($code, 2, 'an unknown state is refused with exit 2');
}

done_testing();
