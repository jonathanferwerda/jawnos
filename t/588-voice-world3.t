#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/WorldVoice.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Sync.pm perl/gb/10_voice_actions_comms.pl lib/JawnOS/Routes/manager_phone.pm lib/JawnOS/Controller/manager_phone.pm lib/JawnOS/Routes/manager_travel.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_misc8.pm lib/JawnOS/Controller/manager_misc8.pm lib/JawnOS/Routes/manager_misc10.pm lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Routes/manager_misc11.pm lib/JawnOS/Controller/manager_misc11.pm perl/help/topics_features.pl perl/help/topics_people.pl perl/help/topics_functions.pl perl/help/topics_configure.pl
# covers:    Wave 3's world resolver and the actions behind it. Each row accepts
#           several natural phrasings and declines when it is ambiguous or has
#           no data: the last missed call (202), a chain's nearest branch (214),
#           a home-plate duty on leaving (215), translating the visible window
#           (216) and one word (217), the writes the Guide is holding (221), the
#           newest Guide thread (223), the Weather app's rules (225), the Coding
#           agent's run (229), a request to Pen (232), and the incoming-text
#           read-aloud rule (228). The call-back route joins the Recent row to
#           the dial path, the branch and plate actions name the Travel routes,
#           and the SMS import speaks only a named sender and never a private
#           app. The action registry is checked against the real route table.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Time::Local qw(timelocal);
use Mojo::JSON qw(encode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Domain/WorldVoice.pm';
require 'JawnOS/Controller/manager_phone.pm';

{ package FakeQuery;
	sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) }
	sub hash   { return $_[0]->{'rows'}->[0] }
}

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now   = timelocal(0, 0, 15, 2, 11, 125) * 1000;
my $plate = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });

# The rows the fake database answers from. Each block sets the ones it needs.
my %rows = (appointments => [], settings => []);

local *subs::rightNow = sub { $now };
local *subs::_voice_funnel_when = sub { 'Tuesday December 02, 2025 at 3:00 PM' };
local *subs::format_name = sub {
	my $n = defined $_[0] ? $_[0] : '';
	$n =~ s/_/ /g;
	return join(' ', map { ucfirst } split / /, $n);
};
local *subs::unformat_name = sub {
	my $n = lc(defined $_[0] ? $_[0] : '');
	$n =~ s/[^\p{L}\p{N}]+/_/g;
	$n =~ s/^_|_$//g;
	return $n;
};
local *subs::plate_anchor = sub {
	my $p = shift;
	return { lat => 0 + $p->{'latitude'}, lon => 0 + $p->{'longitude'} };
};
local *subs::db_query = sub {
	my ($sql) = @_;
	my $r = [];
	if ($sql =~ /from\s+appointments/) { $r = [ @{ $rows{'appointments'} } ]; }
	elsif ($sql =~ /from\s+settings/)  { $r = [ @{ $rows{'settings'} } ]; }
	return bless { rows => $r }, 'FakeQuery';
};
local *Manager::help_where = sub {
	return { found => 1, latitude => '43.0', longitude => '-75.94', place => 'Demo City' };
};
local *subs::translate_engine = sub {
	return { ok => 1, translation => 'closed', to => { code => 'en', name => 'English' } };
};
local *subs::controller_builder = sub { return {} };
local *Manager::app_action_pending_list = sub { return [] };
local *Manager::agent_registry = sub { return [] };
local *Manager::guide_conversation_load = sub { return [] };
local *subs::weather_automation_state = sub { return { rules => [], measure_rules => [] } };
local *subs::coding_run_current = sub { return { state => 'none', steps => [], run => 0 } };
local *subs::guide_resolve_target = sub { return { ok => 0, reason => 'none', candidates => [] } };

sub world { return &subs::voice_world_answer($_[0], { chip_id => 'device123' }) }

# ============================================================ 202 call back
$rows{'appointments'} = [
	{ app => 'phone',       type => 'start',  account => '5550000', timestamp => $now - 60000 },
	{ app => 'brian_blake', type => 'cancel', account => '5551234', timestamp => $now - 600000 },
	{ app => 'dana_lee',    type => 'cancel', account => '5559999', timestamp => $now - 1200000 },
];
foreach my $text ( 'call back the last missed call', 'ring back the missed caller',
	'return the last missed call' ) {
	my $r = world($text);
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'mode'}, 'callback', '"' . $text . '" names the callback mode');
	like($r->{'speech'}, qr/Brian/, '"' . $text . '" names the missed caller');
	like($r->{'speech'}, qr/call them back/, '"' . $text . '" offers the return');
}
ok(!defined world('who called me'), 'a read of the call log is not a callback');
ok(!defined world('call brian'), 'calling a named person is the dial action');

# ============================================================ 214 branches
{
	local *Manager::help_where = sub {
		return { found => 1, latitude => '43.0', longitude => '-75.94', place => 'Demo City' };
	};
	foreach my $text ( 'find the nearest Walmart', 'where is the closest walmart',
		'walmart near me' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'branches', '"' . $text . '" names the branches mode');
		like($r->{'brand'}, qr/walmart/i, '"' . $text . '" names the chain');
		cmp_ok($r->{'lat'}, '==', 43, '"' . $text . '" searches from the current fix');
	}
	ok(!defined world('find the nearest place'), 'a generic place is the place resolver\'s');
	ok(!defined world('find the nearest gas station'), 'a generic shop is not a chain');
	ok(!defined world('find my phone'), 'a device search is not a chain');
}
{
	local *Manager::help_where = sub { return { found => 0 }; };
	local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
	ok(!defined world('find the nearest Walmart'), 'no fix and no home plate is no answer');
}

# ============================================================ 215 leave duty
$rows{'appointments'} = [];
$rows{'settings'} = [ { app => 'home', value => $plate } ];
foreach my $text ( 'when i leave the house, stop the music',
	'stop the music when i leave home', 'after i leave the house turn the music off' ) {
	my $r = world($text);
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'mode'}, 'duty', '"' . $text . '" names the duty mode');
	is($r->{'app'}, 'music', '"' . $text . '" names the app');
	is($r->{'action'}, 'stop', '"' . $text . '" names the action');
	is($r->{'placement'}, 'outside', '"' . $text . '" acts on leaving');
	cmp_ok($r->{'latitude'}, '==', 43, '"' . $text . '" uses the home plate');
}
ok(!defined world('stop the music'), 'stopping now is not a duty');
ok(!defined world('when i leave the house'), 'leaving with no action is ambiguous');
$rows{'settings'} = [];
ok(!defined world('when i leave the house, stop the music'), 'no home plate is no answer');

# ============================================================ 216/217 translate
foreach my $text ( 'translate this page into French', 'translate the window to Japanese',
	'translate this screen into Spanish' ) {
	my $r = world($text);
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'mode'}, 'page', '"' . $text . '" names the page mode');
	like($r->{'to'}, qr/french|japanese|spanish/i, '"' . $text . '" names the language');
}
ok(!defined world('translate this page'), 'a page with no language is ambiguous');
ok(!defined world('translate good morning into French'), 'the words are the text action, not the page');

foreach my $text ( "what does 'cerrado' mean?", 'what does cerrado mean',
	'what is the meaning of cerrado' ) {
	my $r = world($text);
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'mode'}, 'text', '"' . $text . '" names the text mode');
	is($r->{'translation'}, 'closed', '"' . $text . '" speaks the translation');
	like($r->{'speech'}, qr/means closed/, '"' . $text . '" reads as a meaning');
}
ok(!defined world('what does good morning mean'), 'a phrase is not a single word');
{
	local *subs::translate_engine = sub { return { ok => 0, error => 'unknown' } };
	ok(!defined world("what does 'cerrado' mean"), 'a failed translation is no answer');
}

# ============================================================ 221 held
{
	local *Manager::app_action_pending_list = sub {
		return [ { id => 'abc', label => 'Add milk to the shopping list', app => 'market', do => 'add_item' } ];
	};
	foreach my $text ( 'what are you holding', 'what is pending', 'what are you waiting on' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'held', '"' . $text . '" names the held mode');
		is($r->{'count'}, 1, '"' . $text . '" counts one change');
		like($r->{'speech'}, qr/milk/, '"' . $text . '" reads the held change');
	}
}
{
	local *Manager::app_action_pending_list = sub { return [] };
	ok(!defined world('what are you holding'), 'nothing held is no answer');
}
ok(!defined world('what are you doing'), 'a general question is not a held write');

# ============================================================ 223 resume
{
	local *Manager::agent_registry = sub {
		return [ { kind => 'guide', name => 'assistant', title => 'Roof repair', updated => $now },
		         { kind => 'coding', name => 'coding', title => 'Old fix', updated => $now - 5000 } ];
	};
	local *Manager::guide_conversation_load = sub {
		return [ { role => 'user', content => 'The roof needs fixing' },
		         { role => 'assistant', content => 'Call the roofer' } ];
	};
	foreach my $text ( 'pick up where we left off', 'resume our conversation', 'where were we' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'resume', '"' . $text . '" names the resume mode');
		like($r->{'speech'}, qr/Roof repair/, '"' . $text . '" names the thread');
		like($r->{'speech'}, qr/The roof needs fixing/, '"' . $text . '" replays the last turn');
	}
}
{
	local *Manager::agent_registry = sub { return [] };
	ok(!defined world('pick up where we left off'), 'no thread is no answer');
}
ok(!defined world('where is the roof'), 'a place question is not a resume');

# ============================================================ 225 weather rules
{
	local *subs::weather_automation_state = sub {
		return { rules => [], measure_rules => [
			{ name => 'Windy', when => [ { measure => 'wind_speed', op => 'gt', value => 20 } ],
			  action => 'start', app => 'weather_test' },
		] };
	};
	foreach my $text ( 'what weather rules do i have', 'what are my weather automations',
		'show my weather rules' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'rules', '"' . $text . '" names the rules mode');
		is($r->{'count'}, 1, '"' . $text . '" counts one rule');
		like($r->{'speech'}, qr/Wind/, '"' . $text . '" reads the rule');
	}
}
{
	local *subs::weather_automation_state = sub { return { rules => [], measure_rules => [] } };
	ok(!defined world('what weather rules do i have'), 'no rules is no answer');
}
ok(!defined world("what's the weather"), 'the forecast is not a rules question');

# ============================================================ 229 coding
{
	local *subs::coding_run_current = sub {
		return { run => 7, state => 'active', task => 'Fix the roof', steps => [ 1, 2 ], current => {} };
	};
	foreach my $text ( "what's the coding agent working on", 'what is coding doing',
		'is the coding agent busy' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'status', '"' . $text . '" names the status mode');
		like($r->{'speech'}, qr/Fix the roof/, '"' . $text . '" names the task');
	}
}
{
	local *subs::coding_run_current = sub { return { state => 'none', steps => [], run => 0 } };
	ok(!defined world("what's the coding agent working on"), 'no run is no answer');
}

# ============================================================ 232 Pen
foreach my $text ( 'ask pen to write a poem about the rain', 'have pen write a poem',
	'pen, tell me a joke' ) {
	my $r = world($text);
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'mode'}, 'ask', '"' . $text . '" names the ask mode');
	ok(length($r->{'prompt'} // ''), '"' . $text . '" carries the request');
}
ok(!defined world('open pen'), 'opening the app is not a request to Pen');
ok(!defined world('spend money'), 'a word containing "pen" is not Pen');

# ============================================================ 228 SMS rule
{
	local *subs::guide_resolve_target = sub {
		my $key = lc(defined $_[0] ? $_[0] : '');
		$key =~ s/^\s+|\s+$//g;
		return { ok => 1, target => { app => 'brian_blake', name => 'Brian Blake' } }
			if $key eq 'brian';
		return { ok => 0, reason => 'none', candidates => [] };
	};
	foreach my $text ( 'if brian texts me, read it out loud', "read brian's texts aloud",
		'when brian texts me read them to me' ) {
		my $r = world($text);
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'mode'}, 'read_aloud', '"' . $text . '" names the read-aloud mode');
		is($r->{'person'}, 'brian_blake', '"' . $text . '" names the person');
		like($r->{'speech'}, qr/Brian/, '"' . $text . '" names them in the answer');
	}
	ok(!defined world('read my texts'), 'no named person is ambiguous');
	ok(!defined world('text brian'), 'sending a text is not a read-aloud rule');
}
{
	local *subs::guide_resolve_target = sub { return { ok => 0, reason => 'ambiguous', candidates => [ {}, {} ] } };
	ok(!defined world('if brian texts me, read it out loud'), 'an ambiguous name is no answer');
}

# ============================================================ the SMS import check
{
	my @said;
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return (($h && $h->{'setting'}) // '') eq 'sms_read_aloud' ? 'brian_blake' : '';
	};
	local *subs::format_name = sub {
		my $n = defined $_[0] ? $_[0] : '';
		$n =~ s/_/ /g;
		return join(' ', map { ucfirst } split / /, $n);
	};
	local *subs::app_private_now = sub { 0 };
	local *subs::app_hidden_now = sub { 0 };
	local *subs::say_it = sub { push @said, $_[0]; 1 };
	is(&subs::voice_sms_read_aloud({ app => 'brian_blake', body => 'Running late' }), 1,
		'the rule reads the named sender');
	is($said[-1], 'Text from Brian Blake: Running late', 'the spoken words name the sender');
	is(&subs::voice_sms_read_aloud({ app => 'dana_lee', body => 'Hello' }), 0,
		'another sender is not read');
	is(scalar @said, 1, 'and nothing else was spoken');
	{
		local *subs::app_private_now = sub { ($_[0] // '') eq 'brian_blake' ? 1 : 0 };
		is(&subs::voice_sms_read_aloud({ app => 'brian_blake', body => 'Secret' }), 0,
			'a private sender is never read');
	}
	is(&subs::voice_sms_read_aloud({ app => 'brian_blake', body => '' }), 0,
		'an empty body is nothing to say');
}

# ============================================================ the call-back join
{
	package PhoneTestController;
	sub new { return bless { json => undef }, shift }
	sub param { return undef }
	sub render {
		my ( $self, $what, $arg ) = @_;
		$self->{'json'} = $arg if ref $arg eq 'HASH';
		return;
	}
	sub res { return {} }
	sub req { return {} }
}
{
	my @dialled;
	local *Manager::_phone_recent_calls = sub {
		return [ { app => 'phone', type => 'start', account => '5550000', timestamp => $now - 60000 },
		         { app => 'brian_blake', type => 'cancel', account => '5551234', timestamp => $now - 600000 } ];
	};
	local *subs::device_setter = sub { 'mobile' };
	local *subs::device_call = sub { push @dialled, $_[1]; return { dialed => 1 } };
	local *subs::format_name = sub {
		my $n = defined $_[0] ? $_[0] : '';
		$n =~ s/_/ /g;
		return join(' ', map { ucfirst } split / /, $n);
	};
	my $c = PhoneTestController->new;
	Manager::action_54033($c);
	my $j = $c->{'json'} || {};
	ok($j->{'ok'}, 'the callback route answers ok');
	is($j->{'name'}, 'Brian Blake', 'the callback names the missed caller');
	is($j->{'number'}, '5551234', 'the callback dials that number');
	is($dialled[0]{'number'}, '5551234', 'the dial path receives the number');
}

# ============================================================ the action registry
my $table = JawnOS::Routes->table;
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{$table};
my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();
my %by;
$by{ ($_->{'app'} // '') . '/' . ($_->{'do'} // '') } = $_ for @gb::app_actions;
my @keys = qw(
	phone/callback_missed travel/branches travel/leave_duty
	help/translate_text help/translate_page help/pending help/resume help/coding_status
	help/weather_rules pen/ask chat/read_aloud_rule
);
foreach my $key (@keys) {
	my $a = $by{$key};
	ok($a, $key . ' is declared') or next;
	my $route_key = lc($a->{'method'}) . ' ' . $a->{'route'};
	ok($route{$route_key}, $key . ' names a real route');
	is(lc($a->{'method'}), ($a->{'kind'} // '') eq 'read' ? 'get' : 'post',
		$key . ' uses the method its kind requires');
	ok($topic_app{ $a->{'app'} }, $key . ' names an app with a help topic');
	ok(ref $a->{'speech'} eq 'CODE', $key . ' can speak its result');
	like($a->{'confirm'} // '', qr/\S/, $key . ' carries a confirmation')
		if ($a->{'kind'} // '') eq 'write';
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, $key . ' speaks a sentence from an empty answer');
}

my $sync = do { local (@ARGV, $/) = ('lib/JawnOS/Domain/Sync.pm'); <> };
like($sync, qr/voice_sms_read_aloud/, 'the SMS import calls the read-aloud check');
my $loader = do { local (@ARGV, $/) = ('lib/JawnOS/Domain/Loader.pm'); <> };
like($loader, qr/JawnOS::Domain::WorldVoice' for qw\([^)]*\bvoice_world_answer\b/,
	'the world resolver is mapped');
like($loader, qr/JawnOS::Domain::WorldVoice' for qw\([^)]*\bvoice_sms_read_aloud\b/,
	'the read-aloud check is mapped');

done_testing;
