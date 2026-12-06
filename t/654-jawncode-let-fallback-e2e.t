# tests-for: lib/JawnOS/Domain/CapabilityLang.pm lib/JawnOS/Manager/Part29.pm
# covers:    The compiler and the executor agree end to end: a source program
#            with a top-level let, a result reference, an optional and a
#            fallback compiles to the documented IR and then runs through the
#            definition executor. The let speech fills a later app action's
#            parameter; the optional failure is swallowed; the fallback runs its
#            alternate only when the primary fails. This is the integration the
#            compiler and executor tests pin separately (t/652, t/653).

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
require JawnOS::Domain::Loader;

my (@calls, @results);
# The app bridge records the action it was given; each queued result is the next
# step's answer. Everything is a read, so the program runs without a hold.
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { %{ $action || {} } };
	my $r = shift @results;
	return $r if defined $r;
	return { ok => 1, speech => 'did ' . (($action && $action->{'do'}) // 'it') };
};
local *subs::setting_grabber = sub { return 'on' };
local *subs::guide_rule_confirmation_waived = sub { return 0 };
local *help::app_action_find = sub {
	my ($app, $do) = @_;
	return undef unless defined $app && length $app;
	return { app => $app, do => $do, kind => 'read', desc => "$app $do" };
};

# ---- the source compiles to the documented program IR ----------------------
my $source = <<'LANG';
(define-capability (count-things)
  (words "count things")
  (surfaces :guide)
  (does (app "test" "count")))

(define-capability (echo-text)
  (words "echo text")
  (slots (text string required))
  (surfaces :guide)
  (does (app "test" "echo" (text $text))))

(define-capability (maybe-step)
  (words "maybe")
  (surfaces :guide)
  (does (app "test" "maybe")))

(program demo
  (let n (call "count-things"))
  (call "echo-text" (text $n))
  (optional (call "maybe-step"))
  (fallback (call "echo-text" (text "primary"))
            (call "echo-text" (text "alternate"))))
LANG

my $compiled = subs::capability_lang_compile($source,
	action_kind => sub { 'read' }, tool_kind => sub { 'read' });
ok($compiled->{ok}, 'the let/fallback source compiles') or diag explain $compiled->{errors};
is(scalar @{ $compiled->{programs} }, 1, 'one program compiled');
my $prog = $compiled->{programs}[0];
is($prog->{steps}[0]{'bind'}, 'n', 'the first step binds n');
is_deeply($prog->{steps}[1]{'args'}{'text'}, { result => 'n' },
	'the later step carries a result reference, not a literal');
is($prog->{steps}[2]{'kind'}, 'optional', 'the optional is a wrapper');
is($prog->{steps}[3]{'kind'}, 'fallback', 'the fallback is a wrapper');
is(scalar @{ $prog->{steps}[3]{'steps'} }, 2, 'the fallback carries both branches');

my $hash = subs::capability_lang_hash({
	kind => 'program', program => $prog,
	capabilities => $compiled->{capabilities},
});

# ---- the compiled bundle runs through the definition executor --------------
local *subs::agent_tool_definition_validate = sub { return { ok => 1, hash => $hash } };
my $definition = {
	name     => 'demo',
	source   => $source,
	spec_hash => $hash,
	compiled => {
		kind         => 'program',
		program      => $prog,
		capabilities => $compiled->{capabilities},
	},
};

@calls = ();
@results = (
	{ ok => 1, speech => 'forty two', data => { count => 42 } },
	{ ok => 1, speech => 'echoed forty two' },
	{ ok => 0, error => 'nothing there' },
	{ ok => 0, error => 'primary broke' },
	{ ok => 1, speech => 'alternate worked' },
);
my $c = bless {}, 'FakeController';
my $run = Manager::_guide_definition_execute($c, $definition, {}, {});
ok(ref $run eq 'HASH' && $run->{'ok'}, 'the compiled let/fallback program runs')
	or diag explain $run;
is_deeply([ map { $_->{'do'} } @calls ], [qw(count echo maybe echo echo)],
	'the order is the source order, with both fallback branches attempted');
is($calls[1]{'params'}{'text'}, 'forty two',
	'the let speech filled the later app action argument');
is($calls[4]{'params'}{'text'}, 'alternate',
	'the fallback alternate kept its own literal argument');
like($run->{'speech'} // '', qr/alternate worked/, 'the alternate speech is the answer');

done_testing();
