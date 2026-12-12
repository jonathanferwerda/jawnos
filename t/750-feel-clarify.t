# tests-for: lib/JawnOS/Controller/manager_health_app.pm public/js/manager/health.js templates/apps/health.html.ep perl/help/topics_apps.pl
# covers:    The free-text feeling entry may ask one short follow-up. A vague
#            description returns an ask and writes nothing; the answer is read
#            with the earlier words and recorded with both; the window keeps the
#            words, posts the context and shows the question; the help topic
#            says the window may ask. The model is stubbed, so this test makes
#            no live call and touches no database.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";

# ---------------------------------------------------------------- fixtures
package FeelClarifyController;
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

my (@writes, @calls, $parsed);
$parsed = {};

sub run_feel {
	my (%params) = @_;
	@writes = ();
	@calls = ();
	my $c = FeelClarifyController->new(%params);
	Manager::action_92331($c);
	return $c->rendered_json;
}

{
	no warnings 'redefine';
	local *Manager::media_unlock_open = sub { return 1 };
	local *Manager::_health_appointment_zones = sub { return {} };
	local *Manager::_health_appointment_sessions = sub { return [] };
	local *subs::db_raw = sub { return [ { uuid => 'existing' } ] };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::json_from_model = sub { return $parsed };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user) = @_;
		push @calls, { role => $role, system => $system, user => $user };
		return ('stubbed', undef);
	};
	local *Manager::_health_feel_write = sub {
		my ($c, $p) = @_;
		push @writes, { %{$p} };
		return { ok => 1, appointment => { feeling => $p->{'feeling'} } };
	};

	# ------------------------------------------------ a vague phrase asks
	$parsed = { ask => 'Where do you feel it?', feelings => [] };
	my $r = run_feel(op => '', feeling => 'I feel off', source => 'self');
	is($r->{'ok'}, 0, 'a vague phrase does not record');
	is($r->{'ask'}, 'Where do you feel it?', 'the model asks one short question');
	is($r->{'context'}, 'I feel off', 'the earlier words come back for the follow-up');
	is(scalar @writes, 0, 'nothing is written while the window asks');
	is(scalar @calls, 1, 'the model was asked once');
	like($calls[0]{'system'}, qr/"ask":\[\{"text":"one short question"/,
		'the system prompt carries the ask form');
	like($calls[0]{'system'}, qr/Never invent/,
		'and keeps the no-invention rule');
	unlike($calls[0]{'user'}, qr/EARLIER:/,
		'a first turn has no earlier description');

	# The parse itself returns a hash for an ask, not an array.
	my $ask = Manager::_health_feel_parse('I feel off');
	is(ref $ask, 'HASH', 'the parse returns an ask hash');
	is($ask->{'ask'}, 'Where do you feel it?', 'the ask text is the model question');

	# ---------------------------------------- the answer uses the context
	$parsed = {
		feelings => [ {
			feeling => 'ache', subtype => 'physical', kind => 'pain',
			zone => 'lower_back', intensity => 70, polarity => 20,
		} ],
	};
	my $r2 = run_feel(
		op => '', feeling => 'My lower back', context => 'I feel off',
		source => 'self',
	);
	is($r2->{'ok'}, 1, 'the follow-up records');
	is(scalar @calls, 1, 'the follow-up is read once');
	like($calls[0]{'user'}, qr/EARLIER: I feel off/,
		'the prior description is sent to the model');
	like($calls[0]{'user'}, qr/USER: My lower back/,
		'and the answer is the new words');
	is(scalar @writes, 1, 'one feeling is written');
	is($writes[0]{'feeling'}, 'ache', 'the model feeling is written');
	is($writes[0]{'kind'}, 'pain', 'the kind passes the closed vocabulary');
	is($writes[0]{'zone'}, 'lower_back', 'the body part is kept');
	is($writes[0]{'notes'}, 'I feel off My lower back',
		'the notes carry what the person actually said');

	# An answer already inside the earlier words is not repeated.
	$parsed = { feelings => [ { feeling => 'ache' } ] };
	my $r3 = run_feel(op => '', feeling => 'off', context => 'I feel off');
	is($r3->{'ok'}, 1, 'a repeated answer still records');
	is($writes[0]{'notes'}, 'I feel off', 'the answer is not duplicated');

	# The one-call path still writes a description that names its feelings.
	$parsed = { feelings => [ { feeling => 'tired', subtype => 'physical' } ] };
	my $r4 = run_feel(op => '', feeling => 'tired and a bit anxious', source => 'self');
	is($r4->{'ok'}, 1, 'a clear description records without an ask');
	is($writes[0]{'notes'}, 'tired and a bit anxious',
		'the one-call path keeps the words');
	is(scalar @calls, 1, 'and still asks the model once');
}

# ---------------------------------------------------------------- privacy
{
	no warnings 'redefine';
	my @privacy;
	local *Manager::media_unlock_open = sub { return 1 };
	local *Manager::_health_appointment_zones = sub { return {} };
	local *Manager::_health_appointment_sessions = sub { return [] };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::json_from_model = sub { return $parsed };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user) = @_;
		push @calls, { role => $role, system => $system, user => $user };
		return ('stubbed', undef);
	};
	local *Manager::_health_feel_write = sub {
		my ($c, $p) = @_;
		push @writes, { %{$p} };
		return { ok => 1, appointment => { feeling => $p->{'feeling'} } };
	};
	local *subs::db_raw = sub { return [] };
	local *subs::setting_setter = sub {
		my ($s) = @_;
		push @privacy, { %{ $s || {} } };
		return 1;
	};
	$parsed = { feelings => [ {
		feeling => 'digestive_issues', subtype => 'physical', kind => 'sick',
		zone => 'abdomen', quote => 'digestive issues since this morning',
	} ] };
	my $r = run_feel(op => '', feeling => 'digestive issues since this morning', source => 'self');
	is($r->{'privacy'}, 1, 'a new condition asks about privacy');
	like($r->{'ask'}, qr/private/i, 'and the question names it');
	is(scalar @writes, 0, 'nothing is written before the answer');
	is($r->{'context'}, 'digestive issues since this morning',
		'the description comes back for the answer');

	my $r2 = run_feel(
		op => '', feeling => 'digestive issues since this morning',
		context => $r->{'context'}, privacy => 'private', source => 'self',
	);
	is($r2->{'ok'}, 1, 'the answered condition records');
	is(scalar @writes, 1, 'one feeling is written');
	is(scalar @privacy, 1, 'one visibility is set');
	is($privacy[0]{'app'}, 'digestive_issues', 'on the feeling app');
	is($privacy[0]{'value'}, 'private', 'to private');
	is($privacy[0]{'device'}, 'all', 'for the whole house');
}

# ---------------------------------------------------------------- the window
my $js = read_file("$root/public/js/manager/health.js");
like($js, qr/var healthFeelContext = '';/, 'the window remembers the earlier words');
like($js, qr/data\.context = st\.healthFeelContext/, 'the follow-up posts the context');
like($js, qr/if \(r && r\.ask\)/, 'an ask is handled before a success clears the box');
like($js, qr/#health_feel_note/, 'the window has a note area for the question');
like($js, qr/note\.text\(r\.ask\)/, 'the question is shown in that note');
like($js, qr/if \(r && r\.ok\) \{[\s\S]*?healthFeelContext = '';[\s\S]*?note\.text\(''\);[\s\S]*?box\.val\(''\)/,
	'a recorded feeling clears the context, the note and the box');

my $template = read_file("$root/templates/apps/health.html.ep");
like($template, qr/id="health_feel_note"/, 'the Health page carries the follow-up note');

# ---------------------------------------------------------------- the help
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/too vague to name a feeling or a body part/,
	'the help says when the window asks');
like($help, qr/one short follow-up question/,
	'and names the one follow-up');

done_testing();
