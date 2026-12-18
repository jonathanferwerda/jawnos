# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm perl/help.pl perl/gb/03_engines_and_tools.pl
# covers:    A program is one request with ordered steps; each step keeps its
#            own gate; a program with a write is held once as a whole; a resume
#            runs the steps in order; a failed write stops the rest; a write step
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
require 'JawnOS/Manager/Part28.pm';

my @calls;
my @results;
my @window_calls;
# A narrow test loads the part files, not Manager.pm, so the voice executor's
# collaborators are stubbed here. open_app and close_app go through the real
# remote_command_execute and its browser console press; guide_resolve_action
# and unformat_name are the only two it reads on that path.
local *Manager::guide_resolve_action = sub { return $_[0] };
local *subs::unformat_name = sub { return defined $_[0] ? "$_[0]" : '' };
local *Manager::media_unlock_device = sub { return 'test-device' };
local *Manager::help_search = sub { return { ok => 1, files => [] } };
local *Manager::help_search_summary = sub { return 'found it' };
local *Websocket::console_command = sub {
	my ($command, @args) = @_;
	push @window_calls, [ $command, @args ];
	return 'console:' . ($command // '');
};
local *Websocket::send = sub { return 1 };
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

# A model-style window program: {action:'open_app'} has no top-level branch of
# its own unless guide_verb_execute maps it beside close_app, so this is the
# voice turn that answered "no such command: open_app".
@window_calls = ();
my $window_program = Manager::guide_verb_execute($c, {
	action => 'program',
	steps => [
		{ action => 'open_app', app => 'music' },
		{ action => 'close_app', app => 'music' },
	],
}, { voice => 1, voice_controls => $controls });
ok(ref $window_program eq 'HASH' && $window_program->{'ok'}, 'a program of open_app then close_app runs');
unlike($window_program->{'speech'} // '', qr/no such command/, 'neither window step says "no such command"');
is_deeply([ map { $_->[0] } @window_calls ], [ 'appWindowOpener', 'appWindowCloser' ],
	'each window step sent the browser its own press');

# Reachability: a program step may carry any of these server verbs, and the
# executor must not answer "no such command" for one it claims. A minimal action
# is enough; the point is that the name is routed, not what the route returns.
my %minimal = (
	open_app   => { action => 'open_app', app => 'music' },
	close_app  => { action => 'close_app', app => 'music' },
	play_music => { action => 'play_music', query => 'music' },
	say        => { action => 'say', text => 'ok' },
	find       => { action => 'find', query => 'test' },
	money      => { action => 'money', mode => 'available' },
);
foreach my $verb (sort keys %minimal) {
	my $r = Manager::guide_verb_execute($c, $minimal{$verb}, { voice => 1, voice_controls => $controls });
	my $speech = ref $r eq 'HASH' ? ($r->{'speech'} // $r->{'error'} // '') : (defined $r ? "$r" : '');
	unlike($speech, qr/^no such command: \Q$verb\E\z/, "$verb is reachable as a program step");
}

# The prompt offers the verb and explains the steps.
my $prompt = help::actions_prompt({ program => 1, say => 1 }, 0, '', 0);
like($prompt, qr/"action":"program"/, 'the prompt offers a program');
like($prompt, qr/steps/, 'the prompt explains the steps');

done_testing();
