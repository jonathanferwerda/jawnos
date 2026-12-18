# tests-for: qa/guide-replay/model_bench.pl qa/guide-replay/fixture.json qa/guide-replay/README.md
# covers:    the model-backed Guide replay: the fixture is valid and holds the
#           33 rows under the 34-row ceiling, a search expectation names no app
#           or do, the Music
#           volume/fullscreen plan and shopping-list reminder plan rows are
#           present, the create/update/delete/undo appointment rows, the stop
#           and generate house rows and the alias teaching row map to their
#           expected legacy actions, a
#           fixture over the ceiling is refused, --self-test exercises the prompt
#           builders and normalizer with no database and no model, and
#           model_bench.pl opens the live database only read-only and never
#           calls a write path.

use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;
use JSON::PP ();
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);

my $root = "$FindBin::Bin/..";
my $script = "$root/qa/guide-replay/model_bench.pl";
my $fixture = "$root/qa/guide-replay/fixture.json";

ok(-f $script, 'model_bench.pl is present');

my $raw = read_file($fixture);
my $data = eval { JSON::PP->new->utf8->decode($raw) };
ok(ref $data eq 'HASH' && ref $data->{'rows'} eq 'ARRAY',
	'the fixture is a JSON object with a rows array');
my @rows = @{ ref $data->{'rows'} eq 'ARRAY' ? $data->{'rows'} : [] };
ok(scalar(@rows) >= 20 && scalar(@rows) <= 34,
	'the fixture has 20-34 questions (saw ' . scalar(@rows) . ')');
is(scalar(@rows), 33, 'the fixture holds the 33 rows, one under the 34-row ceiling');

my %verbs = map { $_ => 1 } qw(answer ask search read act plan create update delete undo promote discard stop generate alias unalias);
my @bad_verb = grep { ref $_ eq 'HASH' && !$verbs{ $_->{'expect'}{'verb'} // '' } } @rows;
is(scalar(@bad_verb), 0, 'every expected verb is one of the sixteen');

my %seen;
my @bad_q = grep {
	ref $_ eq 'HASH' && $seen{ $_->{'q'} // '' }++
} @rows;
is(scalar(@bad_q), 0, 'every fixture question is unique');

my @bad_plan = grep {
	ref $_ eq 'HASH' && ($_->{'expect'}{'verb'} // '') eq 'plan'
		&& (ref $_->{'expect'}{'steps'} ne 'ARRAY' || @{ $_->{'expect'}{'steps'} } < 2)
} @rows;
is(scalar(@bad_plan), 0, 'every plan row has at least two steps');

# The normalizer's search branch carries no app or do, so the fixture must not
# name them on a search expectation; an app's own read action is read.
my @bad_search = grep {
	ref $_ eq 'HASH' && ($_->{'expect'}{'verb'} // '') eq 'search'
		&& (length($_->{'expect'}{'app'} // '') || length($_->{'expect'}{'do'} // ''))
} @rows;
is(scalar(@bad_search), 0, 'no search expectation names an app or do');
my ($letter) = grep {
	ref $_ eq 'HASH' && ($_->{'q'} // '') eq 'find the letter about the test lamp'
} @rows;
ok($letter, 'the fixture has the letter-search row');
is($letter->{'expect'}{'verb'} // '', 'read', 'that row is an app read action');
is($letter->{'expect'}{'app'} // '', 'email', 'email holds the letters');
is($letter->{'expect'}{'do'} // '', 'search', 'and email/search reads one by its words');

my ($music) = grep {
	ref $_ eq 'HASH' && ($_->{'q'} // '') eq 'Play music at 30% volume in fullscreen'
} @rows;
ok($music, 'the fixture has the Music volume/fullscreen sentence');
is($music->{'expect'}{'verb'} // '', 'plan', 'that row expects a plan');
my $steps = ref $music->{'expect'}{'steps'} eq 'ARRAY' ? $music->{'expect'}{'steps'} : [];
is(scalar(@{$steps}), 3, 'the Music plan has three steps');
is($steps->[0]{'app'} // '', 'music', 'the first step is Music');
is($steps->[0]{'do'} // '', 'transport', 'the first step is a transport act');
is($steps->[-1]{'do'} // '', 'fullscreen', 'the last step fills the screen');

# The reminder plan uses the general act shape, not a Clock action: one act
# adds to the market, the next asks for the purpose-built legacy reminder.
my ($reminder) = grep {
	ref $_ eq 'HASH'
		&& ($_->{'q'} // '') eq 'add milk to the shopping list and then remind me to buy it tomorrow at nine'
} @rows;
ok($reminder, 'the fixture has the shopping-list reminder sentence');
is($reminder->{'expect'}{'verb'} // '', 'plan', 'that row expects a plan');
my $remind_steps = ref $reminder->{'expect'}{'steps'} eq 'ARRAY'
	? $reminder->{'expect'}{'steps'} : [];
is(scalar(@{$remind_steps}), 2, 'the reminder plan has two steps');
is($remind_steps->[0]{'app'} // '', 'market', 'the first step adds to the market');
is($remind_steps->[0]{'do'} // '', 'add_item', 'the first step is add_item');
is($remind_steps->[1]{'verb'} // '', 'act', 'the second step is an act');
is($remind_steps->[1]{'do'} // '', 'remind', 'the second step is the remind shape');
ok(!exists $remind_steps->[1]{'app'}, 'a reminder needs no app');
like($remind_steps->[1]{'when'} // '', qr/tomorrow at nine/,
	'the when keeps the person\'s words');
unlike(($remind_steps->[1]{'app'} // '') . '/' . ($remind_steps->[1]{'do'} // ''),
	qr/^clock\//, 'the reminder is not a Clock timer, alarm or repeat');

# The four appointment rows. promote and discard cannot be replayed without a
# staged proposal; model_bench --self-test covers their shapes.
my %by_q = map { ($_->{'q'} // '') => $_ } @rows;
my $create = $by_q{'schedule a twenty minute meditation session at seven tonight'};
ok($create, 'the fixture has a create row');
is($create->{'expect'}{'verb'} // '', 'create', 'that row expects create');
is($create->{'expect'}{'app'} // '', 'meditate', 'named by app');
like($create->{'why'} // '', qr/\S/, 'and says why');

my $update = $by_q{'push the email test appointment back by five minutes'};
ok($update, 'the fixture has an update row');
is($update->{'expect'}{'verb'} // '', 'update', 'that row expects update');
is($update->{'expect'}{'app'} // '', 'email test', 'named by app');
is($update->{'expect'}{'delay'} // '', '5 minutes', 'with a delay');

my $delete = $by_q{'delete the next email test appointment'};
ok($delete, 'the fixture has a delete row');
is($delete->{'expect'}{'verb'} // '', 'delete', 'that row expects delete');
is($delete->{'expect'}{'app'} // '', 'email test', 'named by app');
is($delete->{'expect'}{'which'} // '', 'upcoming', 'with which');

my $undo = $by_q{'put back the last appointment change'};
ok($undo, 'the fixture has an undo row');
is($undo->{'expect'}{'verb'} // '', 'undo', 'that row expects undo');
like($undo->{'why'} // '', qr/\S/, 'and says why');

# The two house rows. stop names the app it ends; generate names its kind and
# prompt and, because app is optional, may leave the appointment out.
my $stop = $by_q{'stop the email test in 10 minutes'};
ok($stop, 'the fixture has a stop row');
is($stop->{'expect'}{'verb'} // '', 'stop', 'that row expects stop');
is($stop->{'expect'}{'app'} // '', 'email test', 'named by app');
is($stop->{'expect'}{'when'} // '', 'in 10 minutes', 'with an optional when');
my $generate = $by_q{'make me an image of a red barn at dawn'};
ok($generate, 'the fixture has a generate row');
is($generate->{'expect'}{'verb'} // '', 'generate', 'that row expects generate');
is($generate->{'expect'}{'kind'} // '', 'image', 'with its kind');
like($generate->{'expect'}{'prompt'} // '', qr/red barn at dawn/, 'and a self-contained prompt');
ok(!exists $generate->{'expect'}{'app'}, 'app is optional and this row leaves it out');

# The alias row. unalias cannot be replayed without a taught word existing; the
# self-test and the contract unit tests cover its shape.
my $alias = $by_q{'call the test lamp zzz'};
ok($alias, 'the fixture has an alias row');
is($alias->{'expect'}{'verb'} // '', 'alias', 'that row expects alias');
is($alias->{'expect'}{'alias'} // '', 'zzz', 'with the word to remember');
is($alias->{'expect'}{'target'} // '', 'test lamp', 'and the thing it names');

# The source must open the live database read-only and must never call a write
# helper. The stub assignments (`*subs::db_insert = sub`) are not calls.
my $src = read_file($script);
like($src, qr/if \(\$verb eq 'create' \|\| \$verb eq 'update' \|\| \$verb eq 'delete'\) \{\s*return \{ action => \$verb, app => _trim\(\$expect->\{'app'\}\) \};/,
	'expected_action maps create/update/delete to their app-named legacy action');
like($src, qr/if \(\$verb eq 'undo' \|\| \$verb eq 'promote' \|\| \$verb eq 'discard'\) \{\s*return \{ action => \$verb \};/,
	'expected_action maps undo/promote/discard to their legacy action');
like($src, qr/if \(\$verb eq 'stop'\) \{\s*return \{ action => 'stop', app => _trim\(\$expect->\{'app'\}\) \};/,
	'expected_action maps stop to the app-named legacy action');
like($src, qr/if \(\$verb eq 'generate'\) \{\s*my %want = \(action => 'generate', kind =>/,
	'expected_action maps generate to its kind');
like($src, qr/if \(\$verb eq 'alias'\) \{/,
	'expected_action maps alias to the legacy alias action');
like($src, qr/if \(\$verb eq 'unalias'\) \{\s*return \{ action => 'unalias', alias => _trim\(\$expect->\{'alias'\}\) \};/,
	'expected_action maps unalias to the legacy unalias action');
like($src, qr/\$v eq 'create' \|\| \$v eq 'update' \|\| \$v eq 'delete' \|\| \$v eq 'stop'/,
	'validate_fixture requires an app for the record and stop verbs');
like($src, qr/\$v eq 'generate'\s*&& \(!length\(_trim\(\$expect->\{'kind'\}\)\)/,
	'validate_fixture requires a kind for generate');
like($src, qr/is an alias without an alias and a target/,
	'validate_fixture requires a word and a target for alias');
like($src, qr/is an unalias without an alias/,
	'validate_fixture requires a word for unalias');
like($src, qr/\bmode=ro\b/, 'the live database is opened with mode=ro');
like($src, qr/PRAGMA query_only=ON/, 'the live database sets query_only');
like($src, qr/my \$code_root = Cwd::abs_path\("\$FindBin::Bin\/\.\.\/\.\."\)/,
	'the runtime names the script tree as the code root');
like($src, qr/chdir \$code_root/, 'the code loads from the script tree');
like($src, qr/unshift \@INC, "\$code_root\/lib"/,
	'and --root is used for the live rows, not the code');
like($src, qr/is a search with an app or do/, 'the fixture guard refuses a search with an app or do');
for my $write (qw(db_insert db_update db_delete setting_setter setting_deleter ai_spend_note vault_seed)) {
	unlike($src, qr/\b\Q$write\E\s*\(/,
		"model_bench.pl never calls $write()");
}
like($src, qr/load_runtime\(\$opt\{'root'\}, 0, ''\)/,
	'the self-test loads the runtime in offline mode');
like($src, qr/\*subs::setting_grabber = sub \{ return undef \} unless \$live/,
	'the offline runtime stubs the settings reader');
like($src, qr/--surface SURFACE/, 'the replay can compare the voice surface');
like($src, qr/setting_grabber\(\{ app => 'mail', setting => 'voice_assistant' \}\)/,
	'and picks the spoken fast model first for voice');
like($src, qr/This is a spoken conversation/, 'the voice replay prompt carries the spoken suffix');

# Run the self-test under a DBI guard: if any code path opens a database, the
# child dies instead of reaching the live file. No model is called.
my $guard_dir = tempdir(CLEANUP => 1);
write_file("$guard_dir/NoDB.pm", <<'MODULE');
package NoDB;
use strict;
use warnings;
BEGIN {
	require DBI;
	no warnings 'redefine';
	*DBI::connect = sub {
		die "NoDB: model_bench opened a database during --self-test\n";
	};
}
1;
MODULE

my $out;
my $rc;
{
	local $ENV{PERL5OPT} = "-I$guard_dir -MNoDB";
	$out = qx{$^X -I$root/lib $script --self-test 2>&1};
	$rc = $? >> 8;
}
is($rc, 0, 'model_bench --self-test exits 0');
like($out, qr/self-test ok/, 'and reports self-test ok');
unlike($out, qr/NoDB:/, 'and never opens a database');
diag($out) unless $rc == 0;

# A search expectation with an app or do cannot match, so the self-test refuses
# it before any prompt or model call.
{
	my @copy = @rows;
	$copy[0] = { %{ $copy[0] }, expect => { verb => 'search', app => 'email', do => 'search' } };
	my $dir = tempdir(CLEANUP => 1);
	my $bad = "$dir/fixture.json";
	write_file($bad, JSON::PP->new->utf8->encode({ %{$data}, rows => \@copy }));
	my ($bad_out, $bad_rc);
	{
		local $ENV{PERL5OPT} = "-I$guard_dir -MNoDB";
		$bad_out = qx{$^X -I$root/lib $script --self-test --fixture $bad 2>&1};
		$bad_rc = $? >> 8;
	}
	isnt($bad_rc, 0, 'the self-test refuses a search expectation with an app or do');
	like($bad_out, qr/is a search with an app or do/, 'and names the contradictory shape');
}

# A fixture over the 34-row ceiling is refused before any prompt or model call.
{
	my @copy = @rows;
	push @copy,
		{ q => 'a thirty-fourth question', group => 'direct',
			expect => { verb => 'answer' }, why => 'under the ceiling' },
		{ q => 'a thirty-fifth question', group => 'direct',
			expect => { verb => 'answer' }, why => 'over the ceiling' };
	my $dir = tempdir(CLEANUP => 1);
	my $bad = "$dir/fixture.json";
	write_file($bad, JSON::PP->new->utf8->encode({ %{$data}, rows => \@copy }));
	my ($bad_out, $bad_rc);
	{
		local $ENV{PERL5OPT} = "-I$guard_dir -MNoDB";
		$bad_out = qx{$^X -I$root/lib $script --self-test --fixture $bad 2>&1};
		$bad_rc = $? >> 8;
	}
	isnt($bad_rc, 0, 'the self-test refuses a fixture over the 34-row ceiling');
	like($bad_out, qr/20-34 rows/, 'and names the ceiling');
}

# The live database may exist beside a primary checkout, not in this worktree.
# If it does, a self-test run pointed at that root still must not open it.
my $live_db = '/home/jawn/jawnos/database/jawnos.db';
SKIP: {
	skip 'no live checkout database on this machine', 3 unless -e $live_db;
	my $live_root = '/home/jawn/jawnos';
	my ($live_out, $live_rc);
	{
		local $ENV{PERL5OPT} = "-I$guard_dir -MNoDB";
		$live_out = qx{$^X -I$root/lib $script --self-test --root $live_root --fixture $fixture 2>&1};
		$live_rc = $? >> 8;
	}
	is($live_rc, 0, 'self-test with the live root exits 0');
	like($live_out, qr/self-test ok/, 'and reports self-test ok');
	unlike($live_out, qr/NoDB:/,
		'and the live-root self-test never opens the live database');
	diag($live_out) unless $live_rc == 0;
}

done_testing();
