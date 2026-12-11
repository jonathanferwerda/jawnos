# tests-for: perl/gb/03_engines_and_tools.pl perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js lib/JawnOS/Domain/VoiceFunnel.pm
# covers:    The Guide window and its associate have the watch's answers: the app
#           tool is no longer voice-only, the full Guide prompt offers app,
#           weather, history, person, place, note, task and agenda, the
#           weather/history/person/place/note/task/agenda routes read the same
#           resolvers the wrist uses, and the Associate executes them in the browser.
#           A no-argument route call is an error, not a forecast fetch.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use Mojolicious;
use Mojo::Transaction::HTTP;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ the vocabulary
my $live = &help::live_verb_names();
ok($live->{'app'}, 'the full Guide may choose the app tool');
ok($live->{'weather'}, 'and the weather tool');
ok($live->{'history'}, 'and the history tool');
ok($live->{'person'}, 'and the person tool');
ok($live->{'place'}, 'and the place tool');
ok($live->{'note'}, 'and the note tool');
ok($live->{'task'}, 'and the task tool');
ok($live->{'agenda'}, 'and the agenda tool');
ok($live->{'measure'}, 'and the measure tool');

my $prompt = &help::actions_prompt(undef, 0, '');
like($prompt, qr/"action":"app"/, 'the Guide prompt offers app');
like($prompt, qr/"action":"weather"/, 'the Guide prompt offers weather');
like($prompt, qr/"action":"history"/, 'the Guide prompt offers history');
like($prompt, qr/"action":"person"/, 'the Guide prompt offers person');
like($prompt, qr/"action":"place"/, 'the Guide prompt offers place');
like($prompt, qr/"action":"note"/, 'the Guide prompt offers note');
like($prompt, qr/"action":"task"/, 'the Guide prompt offers task');
like($prompt, qr/"action":"agenda"/, 'the Guide prompt offers agenda');
like($prompt, qr/"action":"measure"/, 'the Guide prompt offers measure');
my ($measure_tool) = grep { ($_->{'name'} // '') eq 'measure' } @gb::guide_tools;
ok($measure_tool, 'the measure tool is declared');
ok($measure_tool && $measure_tool->{'args'}->{'when'}, 'the measure tool takes a when');
ok($measure_tool && $measure_tool->{'args'}->{'reading'}, 'the measure tool takes a reading');
like(($measure_tool->{'desc'} // ''), qr/steps/, 'the measure tool names steps');
like(&help::app_action_lines('market'), qr/"add_item"/,
	'a Market turn carries its declared app actions');

my $help_src = read_file('perl/help.pl');
unlike($help_src, qr/voice_only/, 'no voice-only gate remains in the Guide registry');
my $gb_src = read_file('perl/gb/03_engines_and_tools.pl');
unlike($gb_src, qr/voice_only/, 'and no tool is marked voice-only');

# ------------------------------------------------------------ the routes
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/weather'}, 'action_37703', 'the weather route names its action');
is($route{'get /manager/help/history'}, 'action_37704', 'the history route names its action');
is($route{'get /manager/help/person'}, 'action_37705', 'the person route names its action');
is($route{'get /manager/help/whereabout'}, 'action_37706', 'the place route names its action');
is($route{'get /manager/help/note'}, 'action_37707', 'the note route names its action');
is($route{'get /manager/help/task'}, 'action_37708', 'the task route names its action');
is($route{'get /manager/help/agenda'}, 'action_37709', 'the agenda route names its action');
is($route{'get /manager/help/measure'}, 'action_35508', 'the measure route names its action');
ok(defined &main::Manager::action_37703, 'the weather action exists');
ok(defined &main::Manager::action_37704, 'the history action exists');
ok(defined &main::Manager::action_37705, 'the person action exists');
ok(defined &main::Manager::action_37706, 'the place action exists');
ok(defined &main::Manager::action_37707, 'the note action exists');
ok(defined &main::Manager::action_37708, 'the task action exists');
ok(defined &main::Manager::action_37709, 'the agenda action exists');
ok(defined &main::Manager::action_35508, 'the measure action exists');

my $app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $app->build_controller($tx);
};

# ------------------------------------------------------------ weather
local *subs::voice_funnel_weather_answer = sub {
	my ($when, $what, $text) = @_;
	return { handled => 1, speech => 'It is 4 and cloudy' . (length($text) ? " $text" : '') . '.' };
};
my $c = $controller->('/manager/help/weather');
$c->req->url->query({ when => 'now', where => 'Demo City', what => 'now' });
&main::Manager::action_37703($c);
my $w = $c->res->json;
ok($w && $w->{'ok'}, 'the weather route answers');
is($w->{'speech'}, 'It is 4 and cloudy in Demo City.', 'the weather speech carries the place');

$c = $controller->('/manager/help/weather');
&main::Manager::action_37703($c);
my $bare = $c->res->json;
ok($bare && !$bare->{'ok'}, 'a no-argument weather call is an error');
like($bare->{'error'}, qr/weather/i, 'and says what to ask');

# ------------------------------------------------------------ history
local *Manager::media_unlock_device = sub { return 'device123' };
local *subs::voice_funnel_history_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'You last saw Alex Morgan on Wednesday (' . $text . ').' };
};
$c = $controller->('/manager/help/history');
$c->req->url->query({ query => 'Alex Morgan', which => 'last', kind => 'person' });
&main::Manager::action_37704($c);
my $h = $c->res->json;
ok($h && $h->{'ok'}, 'the history route answers');
like($h->{'speech'}, qr/Alex Morgan/, 'the history speech names the person');
like($h->{'speech'}, qr/when did i last see Alex Morgan/, 'the structured fields shape the resolver question');

$c = $controller->('/manager/help/history');
&main::Manager::action_37704($c);
my $bare_h = $c->res->json;
ok($bare_h && !$bare_h->{'ok'}, 'a no-argument history call is an error');

# ------------------------------------------------------------ person
local *subs::voice_funnel_person_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'Asked: ' . $text };
};
$c = $controller->('/manager/help/person');
$c->req->url->query({ query => 'Alex Morgan', field => 'phone' });
&main::Manager::action_37705($c);
my $p = $c->res->json;
ok($p && $p->{'ok'}, 'the person route answers');
like($p->{'speech'}, qr/what's Alex Morgan's phone number/, 'the field shapes the resolver question');

$c = $controller->('/manager/help/person');
&main::Manager::action_37705($c);
my $bare_p = $c->res->json;
ok($bare_p && !$bare_p->{'ok'}, 'a no-argument person call is an error');

# ------------------------------------------------------------ place
local *subs::voice_funnel_place_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'Asked: ' . $text };
};
$c = $controller->('/manager/help/whereabout');
$c->req->url->query({ mode => 'day', period => 'yesterday' });
&main::Manager::action_37706($c);
my $pl = $c->res->json;
ok($pl && $pl->{'ok'}, 'the place route answers');
like($pl->{'speech'}, qr/where did i go yesterday/, 'the mode and period shape the resolver question');

$c = $controller->('/manager/help/whereabout');
&main::Manager::action_37706($c);
my $bare_pl = $c->res->json;
ok($bare_pl && !$bare_pl->{'ok'}, 'a no-argument place call is an error');
like($bare_pl->{'error'}, qr/where/i, 'and says what to ask');

# ------------------------------------------------------------ note
local *subs::voice_funnel_note_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'Asked: ' . $text };
};
$c = $controller->('/manager/help/note');
$c->req->url->query({ query => 'the roof' });
&main::Manager::action_37707($c);
my $n = $c->res->json;
ok($n && $n->{'ok'}, 'the note route answers');
like($n->{'speech'}, qr/what did i note about the roof/, 'the query shapes the resolver question');

$c = $controller->('/manager/help/note');
$c->req->url->query({ period => 'yesterday' });
&main::Manager::action_37707($c);
my $n_period = $c->res->json;
ok($n_period && $n_period->{'ok'}, 'the note route reads a period');
like($n_period->{'speech'}, qr/what did i write yesterday/, 'the period shapes the resolver question');

$c = $controller->('/manager/help/note');
&main::Manager::action_37707($c);
my $bare_n = $c->res->json;
ok($bare_n && !$bare_n->{'ok'}, 'a no-argument note call is an error');

# ------------------------------------------------------------ task
local *subs::voice_funnel_task_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'Asked: ' . $text };
};
$c = $controller->('/manager/help/task');
$c->req->url->query({ mode => 'open' });
&main::Manager::action_37708($c);
my $t = $c->res->json;
ok($t && $t->{'ok'}, 'the task route answers');
like($t->{'speech'}, qr/what are my open tasks/, 'the mode shapes the resolver question');

$c = $controller->('/manager/help/task');
$c->req->url->query({ mode => 'due', app => 'email test' });
&main::Manager::action_37708($c);
my $t_due = $c->res->json;
ok($t_due && $t_due->{'ok'}, 'the task route answers due today');
like($t_due->{'speech'}, qr/what's due today for email test/, 'the app scopes the due question');

$c = $controller->('/manager/help/task');
&main::Manager::action_37708($c);
my $bare_t = $c->res->json;
ok($bare_t && !$bare_t->{'ok'}, 'a no-argument task call is an error');

# ------------------------------------------------------------ agenda
local *subs::voice_funnel_agenda_answer = sub {
	my ($text, $meta) = @_;
	return { handled => 1, speech => 'Asked: ' . $text };
};
$c = $controller->('/manager/help/agenda');
$c->req->url->query({ period => 'tomorrow' });
&main::Manager::action_37709($c);
my $ag = $c->res->json;
ok($ag && $ag->{'ok'}, 'the agenda route answers');
like($ag->{'speech'}, qr/what's on tomorrow/, 'the period shapes the resolver question');

$c = $controller->('/manager/help/agenda');
$c->req->url->query({ which => 'next' });
&main::Manager::action_37709($c);
my $ag_next = $c->res->json;
ok($ag_next && $ag_next->{'ok'}, 'the agenda route answers the next shape');
like($ag_next->{'speech'}, qr/what is my next appointment/, 'the which field shapes the resolver question');

$c = $controller->('/manager/help/agenda');
&main::Manager::action_37709($c);
my $bare_ag = $c->res->json;
ok($bare_ag && !$bare_ag->{'ok'}, 'a no-argument agenda call is an error');
like($bare_ag->{'error'}, qr/on/i, 'and says what to ask');

# ------------------------------------------------------------ measure
{
	local *Manager::help_measure = sub {
		my @args = @_;
		return { measure => 'weight', text => 'Measure ' . join('|', map { defined $_ ? $_ : '' } @args) };
	};
	$c = $controller->('/manager/help/measure');
	$c->req->url->query({ measure => 'weight', period => 'month', target => '180', when => 'last', reading => 'weight' });
	&main::Manager::action_35508($c);
	my $m = $c->res->json;
	ok($m && $m->{'text'}, 'the measure route answers');
	like($m->{'text'}, qr/last/, 'when reaches help_measure');
	like($m->{'text'}, qr/last\|weight$/, 'reading reaches help_measure');
}

# ------------------------------------------------------------ the screen's executor
my $js = read_file('public/js/manager/help.js');
like($js, qr{/manager/help/weather}, 'the Associate asks for the weather');
like($js, qr{/manager/help/history}, 'the Associate asks for history');
like($js, qr{/manager/help/person}, 'the Associate asks for a person');
like($js, qr{/manager/help/whereabout}, 'the Associate asks for a place');
like($js, qr{/manager/help/note}, 'the Associate asks for a note answer');
like($js, qr{/manager/help/task}, 'the Associate asks for a task answer');
like($js, qr{/manager/help/agenda}, 'the Associate asks for the agenda');
like($js, qr{/manager/help/measure}, 'the Associate asks for a measure');
like($js, qr/when:\s*a\.when/, 'the Associate passes when');
like($js, qr/reading:\s*a\.reading/, 'the Associate passes the reading');
like($js, qr/could not read the forecast/i, 'and has a failure line for weather');
like($js, qr/could not look that person up/i, 'and has a failure line for a person');
like($js, qr/a\.action === 'place'/, 'and has a place branch');
like($js, qr/a\.action === 'note'/, 'and has a note branch');
like($js, qr/a\.action === 'task'/, 'and has a task branch');
like($js, qr/a\.action === 'agenda'/, 'and has an agenda branch');
like($js, qr/could not read your calendar/i, 'and has a failure line for the agenda');

my $ctl = read_file('lib/JawnOS/Controller/manager_help.pm');
my $help_pl = read_file('perl/help.pl');
like($ctl, qr/action_apps_for/, 'the Guide prompt uses the shared app-action selection');
like($ctl, qr/append_action_lines/, 'and the shared app-action block');
like($help_pl, qr/app_action_lines/, 'the shared block carries the app action list');
like($help_pl, qr/confirmed.*1/, 'and tells the model to confirm a write');
like($ctl, qr/voice_funnel_resolve/, 'a general Guide turn uses the shared funnel resolver');
like($help_pl, qr/capability_lines/, 'and carries the same tier-3 contract the voice funnel appends');
like($ctl, qr/\$c->param\('when'\)/, 'the measure route reads when');
like($ctl, qr/\$c->param\('reading'\)/, 'the measure route reads reading');


# ------------------------------------------------------------ lookup
# The appointments table has no phone/email columns; the old query selected
# them, so its eval failed and the appointment half of lookup returned nothing.
# The fix reads notes from appointments and the person's contact lines from the
# house's own reader.
sub FakeQuery::hashes { return $_[0]->{'rows'} }

my @lookup_sql;
my $lookup_appt = { app => 'email_test', notes => 'roof quote', timestamp => '1766000000000' };
my $lookup_hidden = { app => 'hidden_app', notes => 'roof secret', timestamp => '1766000000000' };
my $lookup_mail = {
	app => 'email_test', subject => 'Roof quote', phone => '', email => '', body => 'the roof',
	timestamp => '1766000000000',
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	push @lookup_sql, $sql;
	my $rows = $sql =~ /from appointments/ ? [ $lookup_appt, $lookup_hidden ]
		: $sql =~ /from notes/ ? []
		: $sql =~ /from mailbox/ ? [ $lookup_mail ]
		: [];
	return bless { rows => $rows }, 'FakeQuery';
};
local *Manager::help_app_visible = sub { return ($_[0] // '') ne 'hidden_app' };
local *subs::appointment_private_now = sub { return 0 };
local *subs::notes_delete_marker = sub { return 'DELETED' };
local *subs::contact_lines = sub {
	my ($kind) = @_;
	return $kind eq 'phone'
		? { email_test => [ { value => '555-0100', primary => 1 } ], hidden_app => [ { value => '555-0199' } ] }
		: { email_test => [ { value => 'test@example.test', primary => 1 } ], hidden_app => [ { value => 'hidden@example.test' } ] };
};

$c = $controller->('/manager/help/lookup');
$c->req->url->query({ q => 'roof' });
&main::Manager::action_35025($c);
my $lr = $c->res->json;
ok($lr && $lr->{'ok'}, 'the lookup route answers');
my @lookup_rows = @{ $lr->{'rows'} || [] };
my ($appt_row) = grep { ($_->{'source'} // '') eq 'appointment' } @lookup_rows;
my ($contact_row) = grep { ($_->{'source'} // '') eq 'contact' } @lookup_rows;
ok($appt_row, 'an appointment note is returned');
like($appt_row->{'text'} // '', qr/roof quote/, 'the note carries the matched words');
ok($contact_row, 'the person contact lines are returned');
like($contact_row->{'text'} // '', qr/555-0100/, 'the contact row carries the phone');
like($contact_row->{'text'} // '', qr/test\@example\.test/, 'and the email');
ok(!scalar(grep { ($_->{'app'} // '') eq 'hidden_app' } @lookup_rows), 'a hidden app is not returned');
my ($appt_sql) = grep { /from appointments/ } @lookup_sql;
unlike($appt_sql // '', qr/\bphone\b|\bemail\b/, 'the appointment query no longer selects missing columns');

done_testing();
