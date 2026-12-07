# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Memory.pm
# covers:    The Guide's memory keeps the turn's outcome, not just its ok, and a
#           staged write never reads back as a plain ok=1. The two memory
#           writers (a turn's note and a browser result) rendezvous on one
#           per-conversation lock, and a late result for an older step cannot
#           overwrite the newer turn's LAST ACTION. The conversation is
#           sanitized into that lock filename.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOSTest;

require './perl/help.pl';

# Load the real domain definitions before any local stub.
subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_prune
	guide_memory_load guide_memory_save guide_memory_note guide_memory_result
	memory_new memory_normalize memory_focus_update memory_prompt_block
	memory_storage_form
	db_query db_insert update_database
	setting_setter setting_grabber rightNow device_setter path_name
);

# Force one schema pass, then start from a clean ledger and no memory rows.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-memory-outcome-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'memory-outcome-test';

# The lock files live under ~/.president; keep them out of the real home.
my $HOME = tempdir(CLEANUP => 1);
local $ENV{HOME} = $HOME;

sub open_turn {
	my (%over) = @_;
	return subs::guide_turn_open({
		surface => 'act', path => 'model', device => $DEVICE,
		timestamp => $CLOCK,
		%over,
	});
}

# ---------------------------------------------------------------- H1: staged
{
	local $subs::device = $DEVICE;
	local *subs::device_setter = sub { $DEVICE };
	local *subs::rightNow = sub { $CLOCK };

	my $uuid = open_turn(
		conversation => 'out-staged', question => 'add milk to the schedule',
		window_app => 'schedule', action => 'create', action_app => 'schedule',
	);
	ok($uuid, 'the staged turn is in the ledger');

	$CLOCK += 1_000;
	ok(subs::guide_turn_result($uuid, 1, 'schedule', 'stage-9', 'staged'),
		'the executor reports a staged proposal');
	my $m = subs::guide_memory_load('out-staged');
	is($m->{'focus'}{'last_action'}{'outcome'}, 'staged',
		'LAST ACTION carries the staged outcome');
	is($m->{'focus'}{'last_action'}{'ok'}, 1,
		'and the proposal itself succeeded');
	my $block = subs::memory_prompt_block($m, [], [], { now => $CLOCK });
	like($block, qr/^LAST ACTION: .*outcome=staged/m,
		'the prompt names the staged outcome');
	unlike($block, qr/\bok=1\b/,
		'a staged write is not rendered as a plain ok=1');
}

# ---------------------------------------------------------------- H1: plain write
{
	local $subs::device = $DEVICE;
	local *subs::device_setter = sub { $DEVICE };
	local *subs::rightNow = sub { $CLOCK };

	my $uuid = open_turn(
		conversation => 'out-plain', question => 'add milk',
		window_app => 'market', action => 'create', action_app => 'market',
	);
	$CLOCK += 1_000;
	ok(subs::guide_turn_result($uuid, 1, 'market', 'appt-42', 'confirmed'),
		'the executor reports a confirmed write');
	my $m = subs::guide_memory_load('out-plain');
	is($m->{'focus'}{'last_action'}{'outcome'}, 'confirmed',
		'LAST ACTION carries the confirmed outcome');
	is($m->{'focus'}{'last_action'}{'ok'}, 1, 'and its success');
	my $block = subs::memory_prompt_block($m, [], [], { now => $CLOCK });
	like($block, qr/outcome=confirmed/, 'the prompt names the confirmed outcome');
	like($block, qr/\bok=1\b/, 'and a finished write still reads ok=1');
}

# ---------------------------------------------------------------- H2: interleaving
{
	local $subs::device = $DEVICE;
	local *subs::device_setter = sub { $DEVICE };
	local *subs::rightNow = sub { $CLOCK };

	my $a = open_turn(
		conversation => 'out-race', question => 'play voyager',
		window_app => 'music', action => 'play_music', action_app => 'music',
	);
	$CLOCK += 1_000;
	my $b = open_turn(
		conversation => 'out-race', question => 'add milk',
		window_app => 'market', action => 'app',
		action_args => { app => 'market', do => 'add' },
	);
	my $m = subs::guide_memory_load('out-race');
	is($m->{'focus'}{'id'}, 'market', 'the second step is the current focus');
	is($m->{'archive'}{'last_uuid'}, $b, 'and the archive head');

	# Step 1's result arrives after step 2's note. It still updates its own
	# ledger row, but not the memory's newer LAST ACTION.
	$CLOCK += 1_000;
	ok(subs::guide_turn_result($a, 1, 'music', 'ep-1', 'ran'),
		'the older step still records on its own ledger row');
	$m = subs::guide_memory_load('out-race');
	is($m->{'focus'}{'id'}, 'market',
		'a late result cannot rewrite the newer focus');
	is($m->{'archive'}{'last_uuid'}, $b,
		'the archive head stays the newer turn');
	ok(!defined $m->{'focus'}{'last_action'}{'uuid'},
		'and the older result uuid never joins the newer LAST ACTION');
	isnt($m->{'focus'}{'last_action'}{'outcome'}, 'ran',
		'nor its outcome');

	# The current step's own result still lands.
	$CLOCK += 1_000;
	ok(subs::guide_turn_result($b, 1, 'market', 'appt-9', 'confirmed'),
		'the current step reports its result');
	$m = subs::guide_memory_load('out-race');
	is($m->{'focus'}{'last_action'}{'uuid'}, 'appt-9',
		'and it refines the current LAST ACTION');
	is($m->{'focus'}{'last_action'}{'outcome'}, 'confirmed',
		'with its outcome');
}

# ---------------------------------------------------------------- the lock
{
	local $subs::device = $DEVICE;
	local *subs::device_setter = sub { $DEVICE };
	local *subs::rightNow = sub { $CLOCK };

	subs::guide_memory_note('lock/uuid', {
		conversation => 'lock/with a slash', surface => 'act', device => $DEVICE,
		timestamp => $CLOCK, question => 'add milk', window_app => 'market',
		action => 'app', action_args => { app => 'market', do => 'add' },
	});

	my $dir = "$ENV{HOME}/.president";
	opendir(my $dh, $dir) or die "opendir $dir: $!";
	my @locks = grep { /^guide_memory_.*\.lock\z/ } readdir($dh);
	closedir($dh);
	ok(scalar @locks, 'the writers create a per-conversation lock file');
	ok(!grep({ m{/} } @locks), 'the conversation is sanitized into one filename');
}

done_testing();
