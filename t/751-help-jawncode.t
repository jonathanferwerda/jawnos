# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm templates/apps/help.html.ep public/js/manager/help/04_lessons.js perl/help/topics_devices.pl docs/jawncode.md
# covers:    The Help window's "Learned abilities" list: the route keeps only
#            active merged definitions and gestures (never patches or plans),
#            carries a definition's jawncode source and a gesture's page action,
#            and the panel's loader, disclosure and Disable button are wired; the
#            topic explains the four kinds and points at Configure -> Plat -> QA.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

# The domain is lazy; load the real helpers the action calls before the stubs.
subs::preload('_agent_tool_definition_name');
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The controller shape: param reads the request, render keeps the JSON reply.
{
	package AbilitiesTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub respond {
	my (%params) = @_;
	my $c = AbilitiesTestController->new(param => \%params);
	return ($c, sub {
		my ($action) = @_;
		$action->($c);
		return $c->{'rendered'};
	});
}

# --- the abilities list keeps active merged definitions and gestures --------
{
	my %row = (
		'u-def' => {
			uuid => 'u-def', words => 'open my planner', desc => 'open the planner',
			spec => {
				source => 'DEF-SOURCE',
				compiled => {
					kind => 'capability',
					capability => {
						name => 'open_planner',
						body => [ { prim => 'app', app => 'configure', do => 'open' } ],
					},
				},
			},
		},
		'u-read' => {
			uuid => 'u-read', words => 'how much am I on pace', desc => 'read the pace',
			spec => {
				source => 'READ-SOURCE',
				compiled => {
					kind => 'capability',
					capability => {
						name => 'week_pace',
						body => [ { prim => 'page', do => 'read', target => 'time.pace.week' } ],
					},
				},
			},
		},
		'u-off' => {
			uuid => 'u-off', words => 'an old ability', desc => 'disabled',
			note => "disabled 1234567890",
			spec => {
				source => 'OFF-SOURCE',
				compiled => {
					kind => 'capability',
					capability => { name => 'old_ability', body => [ { prim => 'tool', do => 'x' } ] },
				},
			},
		},
		'u-gest' => {
			uuid => 'u-gest', words => 'open the planner for me', desc => 'press the planner button',
			spec => {
				name => 'open_the_planner',
				app => 'configure',
				action => { do => 'press', target => 'planner_open' },
				words => 'open the planner for me',
				desc => 'press the planner button',
			},
		},
		'u-gest-off' => {
			uuid => 'u-gest-off', words => 'an old gesture', desc => 'disabled',
			note => "disabled 1234567891",
			spec => { name => 'old_gesture', action => { do => 'press', target => 'gone' } },
		},
	);

	my @calls;
	no warnings 'redefine';
	local *subs::agent_tool_list = sub {
		my ($opts) = @_;
		my $kind = $opts->{'kind'} // '';
		push @calls, $kind;
		is($opts->{'status'}, 'merged', "the $kind list asks for merged rows only");
		return [] unless $kind eq 'definition' || $kind eq 'gesture';
		return $kind eq 'definition'
			? [ map { { uuid => $_ } } qw(u-def u-read u-off) ]
			: [ map { { uuid => $_ } } qw(u-gest u-gest-off) ];
	};
	local *subs::agent_tool_get = sub {
		my ($uuid) = @_;
		return $row{$uuid};
	};
	local *subs::agent_tool_active_definitions = sub {
		# u-off is disabled, so it is not in the active list.
		return [
			{
				name => 'open_planner', source => 'DEF-SOURCE',
				words => $row{'u-def'}{words}, desc => $row{'u-def'}{desc},
				compiled => $row{'u-def'}{spec}{compiled},
			},
			{
				name => 'week_pace', source => 'READ-SOURCE',
				words => $row{'u-read'}{words}, desc => $row{'u-read'}{desc},
				compiled => $row{'u-read'}{spec}{compiled},
			},
		];
	};
	local *subs::agent_tool_active_gestures = sub {
		return [ { name => 'open_the_planner' } ];
	};

	my ($c, $call) = respond();
	my $r = $call->(\&Manager::action_37722);
	is($r->{'ok'}, 1, 'the abilities route answers ok');
	my $abilities = $r->{'abilities'};
	is(ref $abilities, 'ARRAY', 'abilities is a list');

	# Only definitions and gestures are asked for: never a patch or a plan.
	is_deeply(\@calls, [ 'definition', 'gesture' ], 'the route asks for definitions and gestures only');
	my %by_uuid = map { ($_->{'uuid'} // '') => $_ } @{$abilities};
	ok(!grep({ ($_->{'kind'} // '') eq 'patch' || ($_->{'kind'} // '') eq 'plan' } @{$abilities}),
		'no patch or plan is listed');

	my $def = $by_uuid{'u-def'};
	ok($def, 'the active merged definition is listed');
	is($def->{'kind'}, 'definition', 'a definition keeps its kind');
	is($def->{'name'}, 'open_planner', 'a definition carries its compiled name');
	is($def->{'source'}, 'DEF-SOURCE', 'a definition carries its jawncode source');
	is($def->{'words'}, 'open my planner', 'its words are carried');
	is($def->{'desc'}, 'open the planner', 'its desc is carried');
	ok(!exists $def->{'page'}, 'a definition carries no page action');

	my $read = $by_uuid{'u-read'};
	ok($read, 'a definition whose body is one page read is part of the broader list');

	my $gest = $by_uuid{'u-gest'};
	ok($gest, 'the active merged gesture is listed');
	is($gest->{'kind'}, 'gesture', 'a gesture keeps its kind');
	is($gest->{'name'}, 'open_the_planner', 'a gesture carries its name');
	is($gest->{'words'}, 'open the planner for me', 'its words are carried');
	like($gest->{'page'}, qr/"do"\s*:\s*"press"/, 'a gesture carries its page action as JSON');
	like($gest->{'page'}, qr/"target"\s*:\s*"planner_open"/, 'with the target it presses');
	ok(!exists $gest->{'source'}, 'a gesture carries no jawncode source');

	ok(!$by_uuid{'u-off'}, 'a disabled definition is omitted');
	ok(!$by_uuid{'u-gest-off'}, 'a disabled gesture is omitted');
}

# --- the window and the panel carry the controls -----------------------------
{
	my $lessons = read_file(root() . '/public/js/manager/help/04_lessons.js');
	like($lessons, qr/function helpAbilitiesLoad\(\)/, 'the panel has an abilities loader');
	like($lessons, qr{/manager/help/abilities}, 'the loader reads the abilities route');
	like($lessons, qr/help_ability_disable/, 'each ability has a disable button');
	like($lessons, qr{/manager/agent_tools/disable}, 'disable posts to the disable route');
	like($lessons, qr/<pre class="' \+ \(isGesture/, 'the disclosure chooses source or page action');
	like($lessons, qr/help_ability_source/, 'a definition exposes its jawncode source');
	like($lessons, qr/help_ability_page/, 'a gesture exposes its page action');
	like($lessons, qr/Show its jawncode/, 'the definition disclosure says what it shows');
	like($lessons, qr/Show its action/, 'the gesture disclosure says what it shows');
	like($lessons, qr/\.replace\(\/_\/g, ' '\)/, 'the name has its underscores turned into spaces');
	like($lessons, qr/helpAbilitiesLoad\(\);/, 'opening the panel loads the abilities too');

	my $tpl = read_file(root() . '/templates/apps/help.html.ep');
	like($tpl, qr/help_abilities_body/, 'the template gives the abilities their own body');
	like($tpl, qr/help_abilities_section/, 'and a section beside the readings and the rules');
	like($tpl, qr/Configure.+Plat.+QA/, 'the panel points at the full review surface');
}

# --- the route row is registered --------------------------------------------
{
	my $routes = read_file(root() . '/lib/JawnOS/Routes/manager_help.pm');
	like($routes, qr/\[\s*37722,\s*'get',\s*'\/manager\/help\/abilities',\s*'action_37722'\s*\]/,
		'the abilities path is registered to action_37722');
}

# --- the topic explains the kinds, the source and the two switches ----------
{
	my $topic = read_file(root() . '/perl/help/topics_devices.pl');
	like($topic, qr/Learned abilities/, 'the topic names the abilities list');
	like($topic, qr/definition/, 'and explains what a definition is');
	like($topic, qr/gesture/, 'and a gesture');
	like($topic, qr/binding/, 'and a binding');
	like($topic, qr/plan/, 'and a plan');
	like($topic, qr/jawncode source/, 'the topic says the source is visible');
	like($topic, qr/Forget/, 'the topic names the Forget button');
	like($topic, qr/Disable/, 'and the Disable button');
	like($topic, qr/Configure.+Plat.+QA/, 'and points at the full QA review surface');
}

done_testing();
