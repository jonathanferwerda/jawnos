# tests-for: lib/JawnOS/Controller/manager_health_app.pm
# covers:    A description that says an ailment has eased is the end of a
#            record, not a new feeling. The deterministic resolver removes the
#            matching body-map experiences, stops their sessions, keeps the
#            others, writes the improvement as a gentle "better" feel row, and
#            runs before the model. A sentence that is not a resolution still
#            goes through the normal parse. No model, no live database.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";

package FakeQuery;
sub hashes { return [] }
package main;

package ResolveController;
sub new {
	my ($class, %params) = @_;
	return bless { params => { %params }, json => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %arg) = @_;
	$self->{'json'} = $arg{'json'} if exists $arg{'json'};
	return $self;
}
sub rendered_json { return $_[0]{'json'} }
package main;

my (@experiences, @settings, @writes, @stops, @calls, $parsed);
$parsed = {};
local *subs::format_name = sub {
	my ($w) = @_;
	$w = '' unless defined $w;
	$w =~ s/_/ /g;
	$w =~ s/\b(\w)/\U$1/g;
	return $w;
};
local *subs::db_query = sub { return bless {}, 'FakeQuery' };
local *subs::db_raw = sub { return [ { uuid => 'existing' } ] };
local *Manager::media_unlock_open = sub { return 1 };
local *Manager::_health_appointment_zones = sub { return {} };
local *Manager::_health_appointment_sessions = sub { return {} };
local *Manager::_health_experiences = sub { return [ map { { %{$_} } } @experiences ] };
local *Manager::_health_stop_session = sub { push @stops, [ @_ ]; return };
local *Manager::_health_feel_write = sub {
	my ($c, $p) = @_;
	push @writes, { %{ $p || {} } };
	return { ok => 1, appointment => { feeling => $p->{'feeling'}, uuid => 'feel-' . scalar @writes } };
};
local *Manager::_health_feel_parse = sub {
	my ($text, $context) = @_;
	push @calls, { text => $text, context => $context };
	return [ { feeling => 'excited', subtype => 'emotional' } ];
};
local *subs::private_reachable_now = sub { return 0 };
local *subs::private_revealed = sub { return 0 };
local *subs::setting_setter = sub {
	my ($opts) = @_;
	push @settings, { %{ $opts || {} } };
	return 1;
};
# The resolver reads the promoted-symptom shelf; this test has none, and the
# stub keeps that read from loading the real settings module over the local
# setter above.
local *subs::setting_grabber = sub { return '' };

sub clear_state {
	@settings = ();
	@writes = ();
	@stops = ();
	@calls = ();
}

sub resolve {
	my ($text) = @_;
	clear_state();
	return Manager::_health_feel_resolve(ResolveController->new(), $text, 'jon');
}

# ---------------------------------------------------------------- the resolver
@experiences = (
	{ uuid => 'e1', kind => 'headache', zone => 'head', severity => 0.6, ts => 1000 },
	{ uuid => 'e2', kind => 'pain', zone => 'lower_back', severity => 0.7, ts => 2000 },
);
{
	my $r = resolve('my headache went away');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a headache that went away resolves');
	is_deeply($r->{'resolved'}, [ { kind => 'headache', zone => 'head' } ], 'the headache is the one removed');
	is(scalar @{ $r->{'experiences'} || [] }, 1, 'the back pain is kept');
	is($r->{'experiences'}[0]{'zone'}, 'lower_back', 'the kept entry is the back');
	is(scalar @writes, 1, 'the improvement is written as one feeling');
	is($writes[0]{'feeling'}, 'better', 'as a gentle better');
	is($writes[0]{'polarity'}, 72, 'pleasant');
	is($writes[0]{'notes'}, 'my headache went away', 'with the words the person used');
	is(scalar @calls, 0, 'the model is not asked');

	my ($exp_setting) = grep { ($_->{'setting'} || '') eq 'experiences' } @settings;
	ok($exp_setting, 'the experience list is saved');
	my $saved = eval { decode_json($exp_setting->{'value'}) } || [];
	is(scalar @{$saved}, 1, 'one experience remains after the save');
	is($saved->[0]{'zone'}, 'lower_back', 'and it is the back');
}

@experiences = (
	{ uuid => 'e1', kind => 'pain', zone => 'lower_back', severity => 0.8, ts => 1000 },
	{ uuid => 'e2', kind => 'headache', zone => 'head', severity => 0.5, ts => 2000 },
);
{
	my $r = resolve('my back feels a lot better now');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a back that feels better is read');
	is_deeply($r->{'resolved'}, [], '"a lot better" is not "gone": nothing is removed');
	is(scalar @{ $r->{'improved'} || [] }, 1, 'the back is improved');
	is($r->{'improved'}[0]{'zone'}, 'lower_back', 'and it is the back');
	cmp_ok($r->{'improved'}[0]{'severity'}, '<', 0.8, 'its severity falls');
	is(scalar @{ $r->{'experiences'} || [] }, 2, 'both records are kept');
	my ($head) = grep { ($_->{'kind'} || '') eq 'headache' } @{ $r->{'experiences'} || [] };
	ok($head, 'the headache is kept');
}

@experiences = (
	{ uuid => 'e1', kind => 'pain', zone => 'knee_right', severity => 0.6, ts => 1000 },
	{ uuid => 'e2', kind => 'pain', zone => 'knee_left', severity => 0.6, ts => 2000 },
);
{
	my $r = resolve('my right knee is not sore anymore');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a side word picks one knee');
	is_deeply($r->{'resolved'}, [ { kind => 'pain', zone => 'knee_right' } ], 'only the right knee is removed');
	is($r->{'experiences'}[0]{'zone'}, 'knee_left', 'and the left knee stays');
}

@experiences = ( { uuid => 'e1', kind => 'headache', zone => 'head', ts => 1000 } );
{
	@experiences = ( { uuid => 'e1', kind => 'headache', zone => 'head', ts => 1000 } );
	my $r = resolve("I'm feeling excited");
	ok(!defined $r, 'an ordinary feeling is not a resolution');
	is(scalar @writes, 0, 'and nothing is written by the resolver');
}

# The resolver reads the one vocabulary now, with no default zone.
{
	is(Manager::_health_resolve_kind('my sore throat is awful'), 'sore_throat', 'the specific kind wins');
	is(Manager::_health_resolve_kind('my lower back hurts'), 'pain', 'a body word is pain');
	is_deeply([ Manager::_health_resolve_zones('my right knee') ], ['knee_right'], 'a side word narrows the zone');
	is_deeply([ Manager::_health_resolve_zones('my lower back') ], ['lower_back'], 'the lower back is the lower back');
	is_deeply([ Manager::_health_resolve_zones('my headache') ], [], 'a resolution does not invent a default zone');
}

{
	@experiences = ( { uuid => 'e1', kind => 'pain', zone => 'lower_back', ts => 1000 } );
	my $r = resolve('my headache went away');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a named resolution with no matching record still records relief');
	is_deeply($r->{'resolved'}, [], 'nothing is removed');
	is(scalar @writes, 1, 'but a better feeling is kept');
	is($r->{'experiences'}[0]{'zone'}, 'lower_back', 'the existing record is untouched');
}

# A resolved experience takes its session with it.
{
	@experiences = ( { uuid => 'e1', kind => 'headache', zone => 'head', appt_uuid => 'a1', ts => 1000 } );
	clear_state();
	local *Manager::_health_appointment_sessions = sub {
		return { e1 => { uuid => 's1', app => 'health', timestamp => 1000 } };
	};
	my $r = Manager::_health_feel_resolve(ResolveController->new(), 'my headache is gone', 'jon');
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'a placed experience resolves too');
	is(scalar @stops, 2, 'both its appointment and its session are stopped');
	my %stopped = map { $_->[1] => 1 } @stops;
	ok($stopped{'a1'} && $stopped{'s1'}, 'the appointment and the session were named');
}

# ---------------------------------------------------------------- the route
sub run_feel {
	my (%params) = @_;
	clear_state();
	my $c = ResolveController->new(%params);
	Manager::action_92331($c);
	return $c->rendered_json;
}

{
	@experiences = (
		{ uuid => 'e1', kind => 'headache', zone => 'head', ts => 1000 },
		{ uuid => 'e2', kind => 'pain', zone => 'lower_back', ts => 2000 },
	);
	my $r = run_feel(op => '', feeling => 'my headache went away', source => 'self');
	is($r->{'ok'}, 1, 'the route records the resolution');
	is(scalar @{ $r->{'resolved'} || [] }, 1, 'and says what was resolved');
	is($r->{'experiences'}[0]{'zone'}, 'lower_back', 'the response carries the kept experience');
	is($writes[0]{'feeling'}, 'better', 'the route writes the improvement');
	is(scalar @calls, 0, 'and never reaches the model');
}

{
	@experiences = (
		{ uuid => 'e1', kind => 'headache', zone => 'head', ts => 1000, historical => 1 },
		{ uuid => 'e2', kind => 'pain', zone => 'lower_back', ts => 2000 },
	);
	my $r = run_feel(op => '', feeling => 'my headache went away', source => 'self');
	is($r->{'ok'}, 1, 'a resolution with a historical row still answers');
	is(scalar @{ $r->{'resolved'} || [] }, 0, 'and does not resolve the historical row again');
	is(scalar @{ $r->{'experiences'} || [] }, 2, 'the historical row is kept in the list');
	is($r->{'experiences'}[0]{'uuid'}, 'e1', 'by its own uuid');
	ok($r->{'experiences'}[0]{'historical'}, 'and its historical mark');
}

{
	@experiences = ( { uuid => 'e1', kind => 'headache', zone => 'head', ts => 1000 } );
	my $r = run_feel(op => '', feeling => "I'm feeling excited", source => 'self');
	is($r->{'ok'}, 1, 'an ordinary feeling records normally');
	is($writes[0]{'feeling'}, 'excited', 'through the parse path');
	is(scalar @calls, 1, 'the parse ran once');
}

# ---------------------------------------------------------------- the order
my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my ($action) = $controller =~ /(sub action_92331 \{.*?)(?=^sub |\z)/ms;
my $resolve_at = index($action // '', '_health_feel_resolve($c');
my $parse_at = index($action // '', '_health_feel_parse($text');
ok($resolve_at >= 0, 'the action calls the resolver');
ok($parse_at >= 0 && $resolve_at < $parse_at, 'and does so before the model parse');
like($controller, qr/^sub _health_feel_resolve\b/m, 'the resolver is defined');
like($controller, qr/^my \$health_resolve_re\b/m, 'with a resolution phrase list');
like($controller, qr/^sub _health_resolve_zones\b/m, 'and a body-place reader');

done_testing();
