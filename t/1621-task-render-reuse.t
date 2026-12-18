# tests-for: lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Controller/manager_misc6.pm
# covers:    task_checker returns and records the render it built for a named
#            app; the tasks route answers with that render instead of calling
#            task_grabber a second time; with no recorded render the route still
#            renders; and a task write empties the stash before it begins.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp ();
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Domain/Warehouse.pm";
require "$FindBin::Bin/../lib/JawnOS/Controller/manager_misc6.pm";

{ package RouteReq; sub new { bless {}, $_[0] } }
{ package RouteCtx;
	sub new {
		my ($class, %param) = @_;
		return bless { param => { %param }, rendered => undef }, $class;
	}
	sub param {
		my ($self, $key, $value) = @_;
		$self->{'param'}{$key} = $value if @_ > 2;
		return $self->{'param'}{$key};
	}
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
	sub req { return RouteReq->new }
}

# ------------------------- task_checker returns and records the one-app render
{
	my (@sent, $grab_calls);
	no warnings 'redefine';
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::rightNow = sub { return 1 };
	local *subs::task_grabber = sub {
		$grab_calls++;
		return { html => 'rendered:' . $_[0], tasks => [], totals => {} };
	};
	local *Websocket::send = sub { push @sent, { %{ $_[1] } }; return 1 };

	%subs::task_render_last = ();
	$grab_calls = 0;
	my $result = &subs::task_checker('shower', 'tab-1');
	is($grab_calls, 1, 'task_checker renders the named app once');
	is(ref $result, 'HASH', 'and returns the render');
	is($result->{'html'}, 'rendered:shower', 'with that app\'s html');
	is($subs::task_render_last{'shower'}, $result, 'and records it for the route');
	is(scalar @sent, 1, 'the render is still broadcast');
	is($sent[0]{'selector'}, '.re_tasks[app="shower"]', 'to that app\'s panel');
	is($sent[0]{'browser_tab_id'}, 'tab-1', 'the push names the tab that asked');
	is($sent[0]{'not_me'}, 1, 'and asks the sender to skip it');
}

# ------------------------------- the route reuses a render from this request
{
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $grab_calls = 0;
	my $received_tab = '';
	no warnings 'redefine';
	no warnings 'once';
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	local *subs::home = sub { return "$dir/task.lock" };
	local *subs::shorthand_name = sub { return 'app' };
	local *subs::subprocessor = sub { return 1 };
	local *subs::task_writer = sub { %subs::task_render_last = (); return [] };
	local *subs::setting_setter = sub {
		my ($want) = @_;
		$received_tab = $want->{'browser_tab_id'};
		$subs::task_render_last{ $want->{'app'} } = {
			html => 'cached:' . $want->{'app'}, tasks => [], totals => {},
		};
		return 1;
	};
	local *subs::task_grabber = sub {
		$grab_calls++;
		return { html => 'fresh:' . $_[0] };
	};

	my $c = RouteCtx->new(app => 'shower', papp => 'shower', browser_tab_id => 'tab-1');
	&Manager::action_25364($c);
	is($grab_calls, 0, 'the route reuses the render setting_setter recorded');
	is($c->{'rendered'}{'html'}, 'cached:shower', 'and answers with it');
	is($received_tab, 'tab-1', 'the route hands the requesting tab to the settings write');

	{
		local *subs::setting_setter = sub { return 1 };
		%subs::task_render_last = ();
		$grab_calls = 0;
		my $second = RouteCtx->new(app => 'shower', papp => 'shower');
		&Manager::action_25364($second);
		is($grab_calls, 1, 'with no recorded render the route renders the list');
		is($second->{'rendered'}{'html'}, 'fresh:shower', 'and answers with that');
	}
}

# ------------------------------- a task write begins from an empty stash
{
	my @stale;
	no warnings 'redefine';
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::rightNow = sub { return 1 };
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::settings_grabber = sub { return {} };

	$subs::task_render_last{'stale'} = { html => 'old' };
	my $ctx = RouteCtx->new();
	my $tasks = &subs::task_writer($ctx, {
		papp => 'shower', app => 'shower', uuid => 'gone',
		name => 'completed', value => 'off',
	});
	is_deeply([ keys %subs::task_render_last ], [],
		'a task write empties the render stash before it begins');
	ok(ref $tasks eq 'ARRAY', 'and still returns the checklist');
}

done_testing();
