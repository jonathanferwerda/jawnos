# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js lib/JawnOS/Domain/DataQuery.pm
# covers:    The Guide's general `data` action for counted, grouped and
#           time-ranged questions. An analytical question earns the action in
#           prompt_tool_set; a music question does not; the guide prompt carries
#           the plan line and the "catalog is the authority" rule while a voice
#           prompt never offers it. POST /manager/help/verb runs a data plan
#           through subs::data_query_run and answers with a terminal observation
#           naming the table and row count; a failed plan is ok=0 with the named
#           error and no terminal marker, so the model can correct it. The typed
#           engine is stubbed here - it is not in this tree yet.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);

use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The device is not what this test exercises; keep it off the database.
*subs::device_setter = sub { 'data-action-test' };

# A minimal controller: the route reads params and renders JSON, nothing more.
{
	package DataActionTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# Run one data plan through the route with the typed engine stubbed.
sub run_data {
	my ($action, $reply) = @_;
	my $c = DataActionTestController->new(param => {
		action => encode_json($action),
		turn   => '',
		app    => '',
	});
	local *subs::data_query_run = sub { return $reply };
	Manager::action_36856($c);
	return $c->{'rendered'} || {};
}

# ---- a succeeded data read is the terminal answer --------------------------
{
	my $out = run_data(
		{
			action => 'data',
			table  => 'appointments',
			metric => 'count',
			group  => ['app'],
			range  => { column => 'timestamp', from => '2026-11-01', to => '2026-12-01' },
		},
		{ ok => 1, columns => ['app', 'n'], rows => [['music', 3]], row_count => 1 },
	);
	is($out->{'ok'}, 1, 'the data read succeeds');
	is($out->{'terminal'}, 1, 'a succeeded data read is terminal');
	is($out->{'outcome'}, 'ran', 'the outcome is ran');
	like($out->{'observation'}, qr/appointments/, 'the observation names the table');
	like($out->{'observation'}, qr/\b1 row\b/, 'and the row count');
	like($out->{'observation'}, qr/music/, 'and shows a returned row');
	like($out->{'observation'}, qr/2026-11-01.*2026-12-01/, 'and the time range');
}

# ---- a failed plan is not terminal, so the model can correct it ------------
{
	my $out = run_data(
		{ action => 'data', table => 'appointments', metric => 'count' },
		{ ok => 0, error => 'unknown_column:x' },
	);
	is($out->{'ok'}, 0, 'a failed data read fails');
	like($out->{'error'}, qr/unknown_column:x/, 'the failure carries the named error');
	ok(!exists $out->{'terminal'}, 'a failed data read carries no terminal marker');
}

# ---- prompt_tool_set: analytical earns data, music does not ----------------
{
	my $analytical = help::prompt_tool_set('how many appointments did i have this month', 'guide', '');
	ok($analytical, 'an analytical question narrows the tool list');
	ok($analytical && $analytical->{'data'}, 'and offers data');

	my $music = help::prompt_tool_set('play music', 'guide', '');
	ok($music, 'a music question narrows the tool list');
	ok(!$music->{'data'}, 'and does not offer data');

	# The model path hands this set to actions_prompt as $only.
	like(help::actions_prompt($analytical, 0, '', undef, 'guide'), qr/"action":"data"/,
		'an analytical set keeps the data plan line in the narrowed prompt');
	unlike(help::actions_prompt($music, 0, '', undef, 'guide'), qr/"action":"data"/,
		'a music set does not carry the data plan line');
}

# ---- the prompt line and rule are on guide, not voice ----------------------
{
	my $guide = help::actions_prompt(undef, 0, '', undef, 'guide');
	like($guide, qr/"action":"data"/, 'the guide prompt carries the data plan line');
	like($guide, qr/never invent a table or column/i, 'and says the catalog is the authority');

	my $voice = help::actions_prompt(undef, 0, '', undef, 'voice');
	unlike($voice, qr/"action":"data"/, 'the voice prompt does not offer data');
}

# ---- the client labels a data read ----------------------------------------
{
	my $js = read_file(root() . '/public/js/manager/help.js');
	like($js, qr/a\.action === 'data'[\s\S]*?Reading your records/, 'the client labels a data read');
}

done_testing();
