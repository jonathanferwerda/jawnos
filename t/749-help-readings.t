# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm templates/apps/help.html.ep public/js/manager/help/04_lessons.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js perl/help/topics_devices.pl
# covers:    A learned page read comes back with its row id; the Help window lists
#            only active page reads with their source; and both the associate's
#            "got it" line and the readings list forget one through the same
#            disable route.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

# The domain is lazy; load the real definition before the local stubs.
subs::preload('help_model_list');
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The controller shape: param reads the request, render keeps the JSON reply.
{
	package ReadTestController;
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
	my $c = ReadTestController->new(param => \%params);
	return ($c, sub {
		my ($action) = @_;
		$action->($c);
		return $c->{'rendered'};
	});
}

# --- the learn answer names the row ----------------------------------------
{
	my ($c, $call) = respond(
		target => 'time.pace.week',
		app    => 'appointment',
		words  => 'how much programming am I on pace for',
		desc   => 'read the weekly pace',
		value  => '12 hours',
		name   => 'week_pace',
	);
	no warnings 'redefine';
	local *subs::agent_tool_reading_name = sub { return 'week_pace' };
	local *subs::agent_tool_reading_source = sub { return '(define-capability (week_pace))\n' };
	local *subs::agent_tool_definition_validate = sub {
		return { ok => 1, name => 'week_pace', effect => 'read' };
	};
	local *subs::agent_tool_create = sub {
		return { ok => 1, uuid => 'row-uuid-1' };
	};
	local *subs::agent_tool_transition = sub { return { ok => 1 } };
	local *subs::agent_tool_merge = sub { return { ok => 1 } };

	my $r = $call->(\&Manager::action_37720);
	is($r->{'ok'}, 1, 'the learn route merged the read');
	is($r->{'uuid'}, 'row-uuid-1', 'the answer carries the created row id');
	is($r->{'name'}, 'week_pace', 'and the reading name');
	is($r->{'value'}, '12 hours', 'and the value the browser read');
}

# --- the readings list is the active page reads -----------------------------
{
	my %row = (
		'u-page' => {
			uuid => 'u-page', words => 'how much am I on pace', desc => 'read the pace',
			spec => {
				source => 'PAGE-SOURCE',
				compiled => {
					kind => 'capability',
					capability => {
						name => 'week_pace',
						body => [ { prim => 'page', do => 'read', target => 'time.pace.week', app => 'appointment' } ],
					},
				},
			},
		},
		'u-app' => {
			uuid => 'u-app', words => 'open the planner', desc => 'open it',
			spec => {
				source => 'APP-SOURCE',
				compiled => {
					kind => 'capability',
					capability => {
						name => 'open_planner',
						body => [ { prim => 'app', app => 'configure', do => 'open' } ],
					},
				},
			},
		},
		'u-off' => {
			uuid => 'u-off', words => 'an old reading', desc => 'disabled',
			spec => {
				source => 'OFF-SOURCE',
				compiled => {
					kind => 'capability',
					capability => {
						name => 'old_read',
						body => [ { prim => 'page', do => 'read', target => 'old.target' } ],
					},
				},
			},
		},
	);

	my @listed = qw(u-page u-app u-off);
	no warnings 'redefine';
	local *subs::agent_tool_list = sub {
		my ($opts) = @_;
		is($opts->{'kind'}, 'definition', 'the list asks for definitions');
		is($opts->{'status'}, 'merged', 'and merged ones only');
		return [ map { { uuid => $_, words => $row{$_}{words}, desc => $row{$_}{desc} } } @listed ];
	};
	local *subs::agent_tool_get = sub {
		my ($uuid) = @_;
		return $row{$uuid};
	};
	local *subs::agent_tool_active_definitions = sub {
		# u-off is merged but disabled, so it is not in the active list.
		return [
			{
				name => 'week_pace', source => 'PAGE-SOURCE',
				words => $row{'u-page'}{words}, desc => $row{'u-page'}{desc},
				compiled => $row{'u-page'}{spec}{compiled},
			},
			{
				name => 'open_planner', source => 'APP-SOURCE',
				words => $row{'u-app'}{words}, desc => $row{'u-app'}{desc},
				compiled => $row{'u-app'}{spec}{compiled},
			},
		];
	};

	my ($c, $call) = respond();
	my $r = $call->(\&Manager::action_37721);
	is($r->{'ok'}, 1, 'the readings route answers ok');
	my $readings = $r->{'readings'};
	is(ref $readings, 'ARRAY', 'readings is a list');
	is(scalar @{$readings}, 1, 'only one active page read is listed');
	my $only = $readings->[0];
	is($only->{'uuid'}, 'u-page', 'the reading keeps its row id');
	is($only->{'name'}, 'week_pace', 'the reading name is the compiled name');
	is($only->{'words'}, 'how much am I on pace', 'its words are carried');
	is($only->{'desc'}, 'read the pace', 'its desc is carried');
	is($only->{'source'}, 'PAGE-SOURCE', 'its jawncode source is carried');
	is($only->{'target'}, 'time.pace.week', 'its page target is carried');
	is($only->{'app'}, 'appointment', 'its app is carried');

	my %by_name = map { $_->{'name'} => 1 } @{$readings};
	ok(!$by_name{'open_planner'}, 'a definition whose body is not a page read is omitted');
	ok(!$by_name{'old_read'}, 'a disabled reading is omitted');
}

# --- the window and the line carry the controls -----------------------------
{
	my $part = read_file(root() . '/public/js/chunks/assistant/01_conversation.js')
		. "\n" . read_file(root() . '/public/js/chunks/assistant.js');
	like($part, qr/associate_forget_reading/, 'the got-it line offers a forget control');
	like($part, qr/data-uuid/, 'the control carries the row uuid');
	like($part, qr{/manager/agent_tools/disable}, 'a press posts to the disable route');
	like($part, qr/Forgotten — I will not read that again\./, 'a success replaces the line');
	like($part, qr/\.attr\('role', 'button'\)/, 'the forget control is announced as a button');
	like($part, qr/\.attr\('tabindex', '0'\)/, 'the forget control can be focused from the keyboard');
	like($part, qr/on\(document, 'keydown', '\.associate_forget_reading'/, 'a key press activates the forget control');

	my $lessons = read_file(root() . '/public/js/manager/help/04_lessons.js');
	like($lessons, qr/function helpReadingsLoad\(\)/, 'the panel has a readings loader');
	like($lessons, qr{/manager/help/readings}, 'the loader reads the readings route');
	like($lessons, qr/help_reading_forget/, 'each reading has a forget button');
	like($lessons, qr{/manager/agent_tools/disable}, 'forget posts to the disable route');
	like($lessons, qr/<pre class="help_reading_source"/, 'the jawncode source is shown in a pre');
	like($lessons, qr/\.replace\(\/_\/g, ' '\)/, 'the name has its underscores turned into spaces');
	like($lessons, qr/helpReadingsLoad\(\);/, 'opening the panel loads the readings too');

	my $tpl = read_file(root() . '/templates/apps/help.html.ep');
	like($tpl, qr/help_readings_body/, 'the template gives the readings their own body');
	like($tpl, qr/help_readings_section/, 'and a section above the rules');
}

# --- the topic explains the list, the source and Forget ---------------------
{
	my $topic = read_file(root() . '/perl/help/topics_devices.pl');
	like($topic, qr/Learned readings|learned reading/i, 'the topic names the readings list');
	like($topic, qr/jawncode source/, 'the topic says the source is visible');
	like($topic, qr/Forget/, 'the topic names the Forget button');
}

done_testing();
