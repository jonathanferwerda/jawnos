# tests-for: lib/JawnOS/Manager/Part29.pm
# covers:    A compiled program's result bindings and wrappers run in the
#            executor. A `bind` step's result fills a later `{result=>...}` or
#            `{result=>...,field=>...}` argument; a fallback runs its alternate
#            only when the first branch fails; an optional swallows a failure and
#            the program continues; a retry runs up to N attempts and fails with
#            the last error; a wrapper containing a write is held once as a whole
#            and runs on resume; the definition lowering passes bind, result
#            references and wrapper shapes through to those same action objects.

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

my (@calls, @results);
my $stored;
# The executor's collaborators. An app step goes straight to the stubbed bridge;
# the bridge records what it was given so a resolved parameter can be checked.
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { %{ $action || {} } };
	my $r = shift @results;
	return $r if defined $r;
	return { ok => 1, speech => 'did ' . (($action && $action->{'do'}) // 'it') };
};
local *subs::setting_grabber = sub { return 'on' };
local *subs::guide_rule_confirmation_waived = sub { return 0 };
local *Manager::app_action_pending_store = sub {
	my ($opts, $payload) = @_;
	$stored = $payload;
	return 'a' x 24;
};
# A tiny action registry: `remember` is a write, everything else is a read. The
# executor asks this to decide whether a program (or a wrapper inside it) writes.
local *help::app_action_find = sub {
	my ($app, $do) = @_;
	return undef unless defined $app && length $app;
	my $kind = (($do // '') eq 'remember') ? 'write' : 'read';
	return { app => $app, do => $do, kind => $kind, desc => "$app $do" };
};

my $c = bless {}, 'FakeController';

sub run_program {
	my ($steps, %opts) = @_;
	@calls = ();
	return Manager::guide_verb_execute($c, { action => 'program', steps => $steps },
		{ %opts });
}

# ---- a let binding fills a later app action's parameter --------------------
@results = (
	{ ok => 1, speech => 'forty two', value => 'forty two', data => { count => 42 } },
	{ ok => 1, speech => 'echoed' },
);
my $let = run_program([
	{ action => 'app', app => 'test', do => 'count', params => {}, bind => 'n' },
	{ action => 'app', app => 'test', do => 'echo', params => { text => { result => 'n' } } },
], resume => 1);
ok(ref $let eq 'HASH' && $let->{'ok'}, 'a let-bound program runs');
is(scalar @calls, 2, 'both steps ran');
is($calls[1]{'params'}{'text'}, 'forty two', 'the bare result reference yields the earlier speech');

# ---- a result field reference reads the action's data payload --------------
@results = (
	{ ok => 1, speech => 'ok', data => { id => 'abc123' }, id => 'outer' },
	{ ok => 1, speech => 'echoed' },
);
my $field = run_program([
	{ action => 'app', app => 'test', do => 'lookup', params => {}, bind => 'hit' },
	{ action => 'app', app => 'test', do => 'echo', params => { ref => { result => 'hit', field => 'id' } } },
], resume => 1);
ok(ref $field eq 'HASH' && $field->{'ok'}, 'a field-reference program runs');
is($calls[1]{'params'}{'ref'}, 'abc123', 'the field form prefers the data payload');

# ---- a missing binding is refused by name, not a crash --------------------
@results = ();
my $missing = run_program([
	{ action => 'app', app => 'test', do => 'echo', params => { text => { result => 'ghost' } } },
], resume => 1);
ok(ref $missing eq 'HASH' && !$missing->{'ok'}, 'a missing binding fails the step');
like($missing->{'error'} // '', qr/ghost/, 'and the missing name is spoken');

# ---- fallback runs the alternate only when the first branch fails ----------
my @fallback_steps = ({
	action => 'fallback',
	steps => [
		{ action => 'app', app => 'test', do => 'primary' },
		{ action => 'app', app => 'test', do => 'alternate' },
	],
});
@results = ( { ok => 0, error => 'primary broke' }, { ok => 1, speech => 'alternate worked' } );
my $fb = run_program(\@fallback_steps, resume => 1);
ok(ref $fb eq 'HASH' && $fb->{'ok'}, 'a fallback whose primary fails still succeeds');
is_deeply([ map { $_->{'do'} } @calls ], [ 'primary', 'alternate' ],
	'both branches ran when the primary failed');
like($fb->{'speech'} // '', qr/alternate worked/, 'the alternate speech is kept');

@results = ( { ok => 1, speech => 'primary worked' } );
my $fb_ok = run_program(\@fallback_steps, resume => 1);
ok(ref $fb_ok eq 'HASH' && $fb_ok->{'ok'}, 'a fallback whose primary succeeds succeeds');
is_deeply([ map { $_->{'do'} } @calls ], [ 'primary' ],
	'the alternate does not run when the primary works');
like($fb_ok->{'speech'} // '', qr/primary worked/, 'the primary speech is kept');

# Both branches fail: the step fails with the primary error.
@results = ( { ok => 0, error => 'first error' }, { ok => 0, error => 'second error' } );
my $fb_bad = run_program(\@fallback_steps, resume => 1);
ok(ref $fb_bad eq 'HASH' && !$fb_bad->{'ok'}, 'a fallback whose branches both fail fails');
like($fb_bad->{'error'} // '', qr/first error/, 'and carries the primary error');

# ---- optional continues the program after a failure -----------------------
my $opt_steps = [
	{ action => 'optional', step => { action => 'app', app => 'test', do => 'maybe' } },
	{ action => 'app', app => 'test', do => 'after' },
];
@results = ( { ok => 0, error => 'not there' }, { ok => 1, speech => 'after ran' } );
my $opt = run_program($opt_steps, resume => 1);
ok(ref $opt eq 'HASH' && $opt->{'ok'}, 'an optional failure does not stop the program');
is_deeply([ map { $_->{'do'} } @calls ], [ 'maybe', 'after' ], 'the later step still runs');
unlike($opt->{'speech'} // '', qr/not there/, 'the optional failure adds no speech');
like($opt->{'speech'} // '', qr/after ran/, 'the later speech is kept');

# An optional that succeeds keeps its speech.
@results = ( { ok => 1, speech => 'maybe worked' }, { ok => 1, speech => 'after ran' } );
my $opt_ok = run_program($opt_steps, resume => 1);
ok(ref $opt_ok eq 'HASH' && $opt_ok->{'ok'}, 'an optional success succeeds');
like($opt_ok->{'speech'} // '', qr/maybe worked/, 'the optional speech is kept');

# ---- retry runs up to N attempts ------------------------------------------
my $retry_steps = [
	{ action => 'retry', attempts => 3, step => { action => 'app', app => 'test', do => 'flaky' } },
];
@results = ( { ok => 0, error => 'first try' }, { ok => 1, speech => 'second try worked' } );
my $rt = run_program($retry_steps, resume => 1);
ok(ref $rt eq 'HASH' && $rt->{'ok'}, 'a retry succeeds on the second attempt');
is(scalar @calls, 2, 'it ran exactly twice');
like($rt->{'speech'} // '', qr/second try worked/, 'the successful attempt’s speech is kept');

@results = (
	{ ok => 0, error => 'try one' },
	{ ok => 0, error => 'try two' },
	{ ok => 0, error => 'try three' },
	{ ok => 1, speech => 'never reached' },
);
my $rt_bad = run_program($retry_steps, resume => 1);
ok(ref $rt_bad eq 'HASH' && !$rt_bad->{'ok'}, 'a retry fails after N attempts');
is(scalar @calls, 3, 'it ran exactly N times');
like($rt_bad->{'error'} // '', qr/try three/, 'it carries the last error');

# ---- a wrapper containing a write is held once as a whole ------------------
$stored = undef;
@results = ();
@calls = ();
my $wrap_write = {
	action => 'program',
	steps => [
		{ action => 'optional', step => { action => 'app', app => 'test', do => 'remember', params => { x => 1 } } },
		{ action => 'app', app => 'test', do => 'after' },
	],
};
my $held = Manager::guide_verb_execute($c, $wrap_write, { hold => 1 });
ok(ref $held eq 'HASH' && $held->{'confirm'} && defined $held->{'staged'},
	'a program with a write inside a wrapper is proposed once');
ok($stored && ($stored->{'kind'} // '') eq 'program', 'the held payload is a program');
is(scalar @{ $stored->{'steps'} || [] }, 2, 'the whole program is held');
is($stored->{'steps'}[0]{'action'}, 'optional', 'the wrapper shape is held unchanged');
is($stored->{'steps'}[0]{'step'}{'app'}, 'test', 'and its inner step is intact');
is(scalar @calls, 0, 'nothing ran before the confirmation');

@results = ();
@calls = ();
my $resumed = Manager::guide_verb_execute($c, {
	action => 'program', steps => $stored->{'steps'},
}, { resume => 1 });
ok(ref $resumed eq 'HASH' && $resumed->{'ok'}, 'the held wrapper program resumes');
is_deeply([ map { $_->{'do'} } @calls ], [ 'remember', 'after' ],
	'the wrapper write runs on resume');

# ---- the definition lowering passes bind and wrappers through -------------
# A hand-built compiled bundle: one program over three supporting capabilities,
# with a let binding, an optional wrapper, and a result reference in a later step.
# The compiler half that emits these shapes is separate; this pins the executor's
# reading of them.
{
	local *subs::agent_tool_definition_validate = sub { return { ok => 1, hash => 'H' } };
	local *subs::capability_lang_hash = sub { return 'H' };
	my $cap_count = {
		name => 'count', slots => {}, surfaces => [ 'guide' ],
		body => [ { prim => 'app', app => 'test', do => 'count', params => {} } ],
	};
	my $cap_maybe = {
		name => 'maybe', slots => {}, surfaces => [ 'guide' ],
		body => [ { prim => 'say', text => 'maybe' } ],
	};
	my $cap_echo = {
		name => 'echo', slots => { text => { type => 'string' } }, surfaces => [ 'guide' ],
		body => [ { prim => 'app', app => 'test', do => 'echo',
			params => { text => { slot => 'text' } } } ],
	};
	my $compiled = {
		kind => 'program',
		program => {
			fingerprint => '',
			steps => [
				{ capability => 'count', args => {}, bind => 'n' },
				{ kind => 'optional', step => { capability => 'maybe', args => {} } },
				{ capability => 'echo', args => { text => { result => 'n' } } },
			],
		},
		capabilities => [ $cap_count, $cap_maybe, $cap_echo ],
	};
	my $definition = {
		name => 'demo', source => '(program demo ...)', compiled => $compiled, spec_hash => 'H',
	};
	@results = ( { ok => 1, speech => 'counted' }, { ok => 1, speech => 'echoed' } );
	@calls = ();
	my $low = Manager::_guide_definition_execute($c, $definition, {}, {});
	ok(ref $low eq 'HASH' && $low->{'ok'}, 'the hand-built program bundle runs');
	is_deeply([ map { $_->{'do'} } @calls ], [ 'count', 'echo' ],
		'the wrapper lowered and both app steps ran');
	is($calls[1]{'params'}{'text'}, 'counted',
		'the lowered result reference resolved from the bound step');
}

done_testing();
