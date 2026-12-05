# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm perl/help.pl perl/gb/03_engines_and_tools.pl
# covers:    A program is one request with ordered steps; each step keeps its
#            own gate; a program with a write is held once as a whole; a resume
#            runs the steps in order; a failed step stops the rest; a write step
#            is refused at the answers level; a nested program is refused; the
#            prompt offers the program verb and its rule.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

my @calls;
my @results;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, ($action->{'app'} // '') . '/' . ($action->{'do'} // '');
	my $r = shift @results;
	return $r || { ok => 1, speech => 'did ' . ($action->{'do'} // '') };
};
local *subs::setting_grabber = sub { 'on' };
my $stored;
local *Manager::app_action_pending_store = sub {
	my ($opts, $payload) = @_;
	$stored = $payload;
	return 'a' x 24;
};

my $c = bless {}, 'FakeController';
my $controls = { level => 'full', types => {} };

my $write_program = {
	action => 'program',
	steps => [
		{ action => 'app', app => 'market', do => 'add_item', params => { text => 'milk' } },
		{ action => 'app', app => 'market', do => 'remove_item', params => { text => 'milk' } },
	],
};

my $held = Manager::guide_verb_execute($c, $write_program, { voice => 1, voice_controls => $controls });
ok(ref $held eq 'HASH' && $held->{'confirm'} && $held->{'staged'}, 'a program with a write is held once');
is($stored->{'kind'}, 'program', 'the held payload is a program');
is(scalar @{ $stored->{'steps'} || [] }, 2, 'the whole program is held');
like($held->{'speech'}, qr/in order/, 'the proposal says the steps run in order');

@calls = ();
my $done = Manager::guide_verb_execute($c, $write_program, { voice => 1, resume => 1, voice_controls => $controls });
ok(ref $done eq 'HASH' && $done->{'ok'}, 'the program resumes');
is_deeply(\@calls, [ 'market/add_item', 'market/remove_item' ], 'the steps run in order');
like($done->{'speech'}, qr/did add_item.*did remove_item/, 'the observations are joined');

@calls = ();
@results = (
	{ ok => 1, speech => 'first' },
	{ ok => 0, error => 'no milk' },
	{ ok => 1, speech => 'third' },
);
my $failed = Manager::guide_verb_execute($c, $write_program, { voice => 1, resume => 1, voice_controls => $controls });
ok(ref $failed eq 'HASH' && !$failed->{'ok'}, 'a failed step is not success');
is($failed->{'failed_step'}, 2, 'the failing step is named');
is_deeply(\@calls, [ 'market/add_item', 'market/remove_item' ], 'the step after the failure does not run');
like($failed->{'error'}, qr/no milk/, 'the failure carries the step error');

# A read-only program runs at once, even at the answers level.
@calls = ();
@results = ();
my $read_program = {
	action => 'program',
	steps => [
		{ action => 'app', app => 'market', do => 'list' },
		{ action => 'app', app => 'power', do => 'status' },
	],
};
my $reads = Manager::guide_verb_execute($c, $read_program, { voice => 1, voice_controls => { level => 'answers', types => {} } });
ok(ref $reads eq 'HASH' && $reads->{'ok'}, 'a read-only program runs at answers');
is_deeply(\@calls, [ 'market/list', 'power/status' ], 'both reads ran');

# A write step is refused at answers before the program is proposed.
@calls = ();
my $refused = Manager::guide_verb_execute($c, $write_program, { voice => 1, voice_controls => { level => 'answers', types => {} } });
ok(ref $refused eq 'HASH' && !$refused->{'ok'}, 'a write step is refused at answers');
is($refused->{'failed_step'}, 1, 'the refusal names the step');
like($refused->{'error'}, qr/Step 1/, 'the refusal is spoken by step');

# A program cannot contain another program.
my $nested = Manager::guide_verb_execute($c, {
	action => 'program', steps => [ { action => 'program', steps => [] } ],
}, { resume => 1 });
ok(ref $nested eq 'HASH' && !$nested->{'ok'}, 'a nested program is refused');

# The prompt offers the verb and explains the steps.
my $prompt = help::actions_prompt({ program => 1, say => 1 }, 0, '', 0);
like($prompt, qr/"action":"program"/, 'the prompt offers a program');
like($prompt, qr/steps/, 'the prompt explains the steps');

done_testing();
