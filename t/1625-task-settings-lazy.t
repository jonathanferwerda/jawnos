# tests-for: lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Controller/manager_misc6.pm templates/apps/tasks.html.ep templates/apps/tasks/settings.html.ep public/js/manager/tasks.js
# covers:    the task list renders an empty settings span and the gear fetches
#            one panel on demand; the partial normalises duration, renewal and
#            the child app's colour exactly like the full render; the tasks GET
#            route answers a settings_uuid with that partial; and the task POSTs
#            carry the requesting tab id.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Domain/Warehouse.pm";
require "$FindBin::Bin/../lib/JawnOS/Controller/manager_misc6.pm";

my $root = "$FindBin::Bin/..";
my $tasks = [ {
	uuid          => 'a',
	task          => 'child',
	timestamp     => 1000,
	last_completed => 2000,
	colour        => '#111',
	priority      => 3,
	appt          => 'on',
	duration      => 60_000,
	occurences    => 2,
	renew_freq    => 3_600_000,
} ];

{
	package LazyView;
	sub render_to_string {
		my ($self, %args) = @_;
		$LazyView::seen = \%args;
		return 'lazy-html';
	}
}

{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::setting_grabber = sub {
		my ($request) = @_;
		return encode_json($tasks)
			if ($request->{'app'} // '') eq 'shopping_list'
			&& ($request->{'setting'} // '') eq 'tasks';
		return undef;
	};
	local *subs::settings_grabber = sub { return { colour => '#222' } };
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::duration_sayer = sub { return 'D(' . ($_[0] // '') . ')' };
	local *subs::time_abbrev_translator = sub { return $_[0] // 0 };
	local *subs::controller_builder = sub { return bless {}, 'LazyView' };
	local $gb::budget_modes = { duration => 1, occurences => 1 };

	$LazyView::seen = undef;
	my $html = &subs::task_settings_html('shopping_list', 'a');
	is($html, 'lazy-html', 'the one task settings panel renders');
	is($LazyView::seen->{'template'}, 'apps/tasks/settings', 'from the settings partial');
	is($LazyView::seen->{'task'}{'colour'}, '#222', 'with the child app colour');
	is($LazyView::seen->{'task'}{'duration'}, 'D(60)', 'and the duration the list showed');
	is($LazyView::seen->{'task'}{'renew_freq'}, 'D(3600)', 'and the renewal');
	is($LazyView::seen->{'task'}{'occurences'}, 2, 'the count stays raw');
	is(&subs::task_settings_html('shopping_list', 'missing'), '', 'an unknown uuid has no panel');
	is(&subs::task_settings_html('', 'a'), '', 'no app has no panel');
}

# ------------------------------- the GET route asks for one settings panel
{
	package LazyCtx;
	sub new { my ($class, %param) = @_; return bless { param => { %param }, rendered => undef }, $class }
	sub param { my ($self, $key) = @_; return $self->{'param'}{$key} }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
}

{
	no warnings 'redefine';
	local *subs::task_settings_html = sub { return 'partial' };
	local *subs::task_grabber = sub { return { html => 'full' } };

	my $one = LazyCtx->new(app => 'shopping_list', settings_uuid => 'a');
	&Manager::action_25356($one);
	is($one->{'rendered'}{'ok'}, 1, 'the settings request is answered');
	is($one->{'rendered'}{'html'}, 'partial', 'with the one panel');

	my $all = LazyCtx->new(app => 'shopping_list');
	&Manager::action_25356($all);
	is($all->{'rendered'}{'html'}, 'full', 'a plain tasks read still renders the list');
}

# ------------------------------------------------ the list and the lazy client
my $main = read_file("$root/templates/apps/tasks.html.ep");
like($main, qr/class="task_settings".*?display:none;.*?><\/span>/,
	'the list carries an empty settings span');
unlike($main, qr/task_settings_table/, 'and no hidden settings table per row');

my $partial = read_file("$root/templates/apps/tasks/settings.html.ep");
like($partial, qr/task_settings_table/, 'the partial carries the settings table');
like($partial, qr/name="renew_freq"/, 'and the renewal field');

my $js = read_file("$root/public/js/manager/tasks.js");
like($js, qr/settings_uuid/, 'the gear fetches one settings panel');
like($js, qr/browser_tab_id/, 'the task POSTs name the requesting tab');

done_testing();
