# tests-for: lib/JawnOS/Domain/ErrandVoice.pm lib/JawnOS/Domain/Loader.pm perl/gb/12_voice_actions_errand.pl lib/JawnOS/Controller/manager_market.pm lib/JawnOS/Controller/manager_sco.pm lib/JawnOS/Controller/manager_misc12.pm lib/JawnOS/Controller/manager_house.pm lib/JawnOS/Routes/manager_market.pm lib/JawnOS/Routes/manager_sco.pm lib/JawnOS/Routes/manager_misc12.pm lib/JawnOS/Routes/manager_house.pm lib/JawnOS/Routes.pm perl/help/topics_business.pl perl/help/topics_web.pl
# covers:    Wave 3's errand resolver. Several phrasings reach each row: the
#           store needs and the wish list, moving one item between them, arming
#           the receptionist, reading the caller's live words, connecting to the
#           screened call, and the clothesline's next step. A write is proposed
#           and only runs after a yes; an item that does not match exactly one
#           row, a room with no reading, an out-of-shape question and a bare
#           "what's next" all return undef so the Guide keeps the turn.
#           The three gaps are filled honestly by a small house setting store:
#           laundry, a room's temperature and a door's lock are written through
#           /manager/home/* by a sensor or a person and read by voice. With no
#           reading the laundry says there is no state yet and the door says it
#           does not know; the room declines. The security padlock reports the
#           screen's lock, not the front door, so the door is its own store.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw(decode_json encode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/help.pl';
require 'JawnOS/Domain/ErrandVoice.pm';
require 'JawnOS/Domain/Loader.pm';

&subs::preload($_) for qw(rightNow format_name unformat_name controller_builder
	setting_grabber setting_setter);

{ package FakeController;
	sub new {
		my ($class, %p) = @_;
		return bless { params => $p{'params'} || {} }, $class;
	}
	sub param { my ($s, $k) = @_; return $s->{'params'}{$k}; }
	sub render { my ($s, %o) = @_; $s->{'answer'} = $o{'json'}; return $s; }
}
{ package FakeScoClient;
	sub call {
		my ($s, $req) = @_;
		push @main::sco_calls, $req;
		return { ok => 1, state => 'starting' };
	}
}

# A fixed house clock, and the two name helpers the house uses.
my $now = 1_800_000_000_000;
local *subs::rightNow = sub { return $now };
local *subs::format_name = sub {
	my $n = $_[0] // '';
	$n =~ s/_/ /g;
	return join(' ', map { ucfirst } split / /, $n);
};
local *subs::unformat_name = sub {
	my $n = lc($_[0] // '');
	$n =~ s/[^a-z0-9]+/ /g;
	$n =~ s/^\s+|\s+$//g;
	return $n;
};
local *subs::controller_builder = sub { return bless {}, 'FakeController' };

# The house settings row is the state store; this keeps every test in memory.
my %store;
local *subs::setting_grabber = sub {
	my ($p) = @_;
	my $key = ($p->{'app'} // '') . '/' . ($p->{'setting'} // '') . '/' . ($p->{'device'} // '');
	return $store{$key};
};
local *subs::setting_setter = sub {
	my ($p) = @_;
	my $key = ($p->{'app'} // '') . '/' . ($p->{'setting'} // '') . '/' . ($p->{'device'} // '');
	$store{$key} = $p->{'value'};
	return { %{$p} };
};

# The action bridge: the funnel calls the same executor the Guide does. The
# stub records the action and answers with whatever the current test set.
my @calls;
my %reply_for;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { action => $action, opts => $opts };
	my $key = ($action->{'app'} // '') . '/' . ($action->{'do'} // '');
	my $r = $reply_for{$key};
	return $r->($action, $opts) if ref $r eq 'CODE';
	return $r if ref $r eq 'HASH';
	return { ok => 0, error => 'no stub for ' . $key };
};
sub last_call { return $calls[-1] }

# The Market list the move intent checks before it stages a write.
my @market_rows;
local *Manager::market_list = sub { return [ map { { %{$_} } } @market_rows ] };

sub answer { return &subs::voice_errand_answer($_[0], $_[1] || { chip_id => 'device123' }); }

# The matrix runner: [phrase, expected kind|undef, speech regexp, check].
sub matrix {
	my ($label, $cases) = @_;
	foreach my $case ( @{$cases} ) {
		my ($text, $expect, $speech_re, $check) = @{$case};
		my $r = answer($text);
		if (!defined $expect) {
			ok(!defined $r, $label . ' declines: "' . $text . '"');
			next;
		}
		ok($r && $r->{'handled'}, $label . ' answers: "' . $text . '"');
		is($r->{'kind'} // '', $expect, $label . ' names ' . $expect . ': "' . $text . '"');
		like($r->{'speech'} // '', $speech_re, $label . ' speech: "' . $text . '"') if defined $speech_re;
		$check->($r) if $check;
	}
}

# ------------------------------------------------------------ the registry
my %by;
foreach my $a ( @gb::app_actions ) {
	$by{ ($a->{'app'} // '') . '/' . ($a->{'do'} // '') } = $a;
}

my @mine = qw(
	market/needs market/wants market/set_kind
	phone/screen_calls phone/caller_words phone/talk
	clothesline/next
	house/laundry house/set_laundry
	house/room_climate house/set_room_climate
	house/door house/set_door
);
foreach my $key ( @mine ) {
	my $a = $by{$key};
	ok($a, "$key is declared") or next;
	ok(defined $a->{'desc'} && length $a->{'desc'}, "$key has a description");
	like($a->{'kind'} // '', qr/^(?:read|write)$/, "$key has a known kind");
	is(lc($a->{'method'} // ''), ($a->{'kind'} // '') eq 'read' ? 'get' : 'post',
		"$key uses the method its kind requires");
	ok(ref $a->{'speech'} eq 'CODE', "$key can speak its answer");
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, "$key speaks a sentence from an empty answer");
}

require 'JawnOS/Routes.pm';
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
foreach my $key ( @mine ) {
	my $a = $by{$key} or next;
	ok($route{ lc($a->{'method'} // '') . ' ' . ($a->{'route'} // '') },
		"$key names a real route");
}

is($route{'post /manager/market/item_kind'}, 'action_3451', 'the kind write is the market route');
is($route{'post /manager/sco/arm'}, 'action_52002', 'screening arms the SCO gateway');
is($route{'get /manager/sco/status'}, 'action_52001', 'the caller is read from the SCO status');
is($route{'post /manager/sco/talk'}, 'action_99723', 'talking uses the new SCO talk route');
is($route{'get /manager/clothesline/next'}, 'action_99725', 'the clothesline next step has its read');
is($route{'get /manager/home/laundry'}, 'action_99730', 'the laundry read is the house route');
is($route{'post /manager/home/laundry'}, 'action_99731', 'the laundry write is the house route');
is($route{'get /manager/home/room_climate'}, 'action_99732', 'the room climate read is the house route');
is($route{'post /manager/home/room_climate'}, 'action_99733', 'the room climate write is the house route');
is($route{'get /manager/home/door'}, 'action_99734', 'the door read is the house route');
is($route{'post /manager/home/door'}, 'action_99735', 'the door write is the house route');

ok(&subs::provides('voice_errand_answer'), 'the errand resolver is in the domain loader');
ok(&subs::provides('_errand_state_read'), 'the house state read is in the loader');
ok(&subs::provides('_errand_state_write'), 'the house state write is in the loader');
ok(&subs::provides('_errand_door_key'), 'the door key helper is in the loader');

# ------------------------------------------------------------ the help topics
my $market_topic = help::get('market');
like(join(' ', @{ $market_topic->{'body'} || [] }), qr/what do I need from the store/,
	'the Market topic names the spoken needs question');
like(join(' ', @{ $market_topic->{'body'} || [] }), qr/wish list/,
	'the Market topic names the wish list');
my $phone_topic = help::get('phone');
like(join(' ', @{ $phone_topic->{'body'} || [] }), qr/screen my calls/,
	'the Phone topic names the spoken screening phrase');
like(join(' ', @{ $phone_topic->{'body'} || [] }), qr/caller saying/,
	'the Phone topic names the spoken transcript question');

# ============================================================ 151 needs
$reply_for{'market/needs'} = { ok => 1, speech => 'You need 2 things from the store: Milk and Eggs.',
	data => { count => 2 } };
matrix('market/needs', [
	[ 'what do i need from the store', 'market_needs', qr/2 things from the store.*Milk and Eggs/ ],
	[ 'what do we need to buy at the store', 'market_needs', qr/Milk and Eggs/ ],
	[ 'what should i buy at the store', 'market_needs', qr/Milk and Eggs/ ],
	[ 'what do i need', undef ],
	[ q{what's on my list}, undef ],
]);

# ============================================================ 152 wishes
$reply_for{'market/wants'} = { ok => 1, speech => 'Your wish list has 1 thing: Batteries.',
	data => { count => 1 } };
matrix('market/wants', [
	[ q{what's on my wish list}, 'market_wants', qr/1 thing: Batteries/ ],
	[ 'show me my wishlist', 'market_wants', qr/Batteries/ ],
	[ 'what do i want to buy', 'market_wants', qr/Batteries/ ],
	[ q{what's on my list}, undef ],
]);

# ============================================================ 153 move to wish list
@market_rows = ( { uuid => 'u1', text => 'Batteries', kind => 'need' } );
$reply_for{'market/set_kind'} = { ok => 0, confirm => 1, staged => 'pending-kind',
	speech => 'I can move Batteries to your wish list. Say yes to confirm.' };
matrix('market/move', [
	[ 'move batteries to my wish list', 'market_move', qr/move Batteries/,
		sub {
			my $call = last_call();
			is($call->{'action'}{'do'}, 'set_kind', 'the move calls the kind action');
			is($call->{'action'}{'params'}{'kind'}, 'want', 'the move names the wish list');
			is($call->{'action'}{'params'}{'text'}, 'Batteries', 'the move names the item');
			is($call->{'opts'}{'voice'}, 1, 'the move is a voice turn');
			is($_[0]->{'staged'}, 'pending-kind', 'the staged write is carried');
		} ],
	[ 'put the batteries on my wish list', 'market_move', qr/move Batteries/ ],
	[ 'add batteries to my wishlist', 'market_move', qr/move Batteries/ ],
	[ 'move batteries', undef ],
	[ 'move to my wish list', undef ],
	[ 'move widgets to my wish list', undef ],
]);
{
	@market_rows = ( { uuid => 'u1', text => 'Batteries', kind => 'want' } );
	my $before = scalar @calls;
	my $r = answer('move batteries to my wish list');
	ok($r && $r->{'handled'}, 'an item already on the wish list is answered');
	like($r->{'speech'}, qr/already on your wish list/, 'and says it is already there');
	is(scalar @calls, $before, 'and stages no write');
}
{
	@market_rows = ( { text => 'Batteries', kind => 'need' }, { text => 'batteries', kind => 'need' } );
	ok(!defined answer('move batteries to my wish list'), 'two matching items decline');
}
{
	@market_rows = ( { text => 'Batteries', kind => 'need' } );
	ok(!defined answer('move widgets to my wish list'), 'an item not on the list declines');
}

# ============================================================ 156 screen my calls
$reply_for{'phone/screen_calls'} = { ok => 0, confirm => 1, staged => 'pending-screen',
	speech => 'I can arm the receptionist to screen the next call. Say yes to confirm.' };
matrix('phone/screen', [
	[ 'screen my calls', 'screen_calls', qr/arm the receptionist/ ],
	[ 'screen my phone calls', 'screen_calls', qr/arm the receptionist/ ],
	[ 'arm the receptionist', 'screen_calls', qr/arm the receptionist/ ],
	[ 'call my mother', undef ],
	[ 'screen my movie', undef ],
]);
{
	my $r = answer('screen my calls');
	is(last_call()->{'action'}{'app'}, 'phone', 'screening is the phone app');
	is(last_call()->{'action'}{'do'}, 'screen_calls', 'screening names its action');
	is($r->{'staged'}, 'pending-screen', 'screening carries the staged write');
}

# ============================================================ 157 what's the caller saying
$reply_for{'phone/caller_words'} = { ok => 1, speech => 'The caller is saying: may i ask whose calling.',
	data => { state => 'in_call' } };
matrix('phone/caller', [
	[ q{what's the caller saying}, 'caller_words', qr/may i ask whose calling/ ],
	[ 'what is the caller saying now', 'caller_words', qr/may i ask/ ],
	[ 'what is being said on the call', 'caller_words', qr/may i ask/ ],
	[ q{what's the caller's name}, undef ],
	[ 'who is calling', undef ],
]);

# ============================================================ 158 let me talk to them
$reply_for{'phone/talk'} = { ok => 0, confirm => 1, staged => 'pending-talk',
	speech => 'I can connect you to the call being screened. Say yes to confirm.' };
matrix('phone/talk', [
	[ 'let me talk to them', 'talk', qr/connect you to the call/ ],
	[ 'connect me to the caller', 'talk', qr/connect you to the call/ ],
	[ 'put me on the phone with them', 'talk', qr/connect you to the call/ ],
	[ 'talk to my mom', undef ],
	[ 'hang up the call', undef ],
]);

# ============================================================ 159 next on the clothesline
$reply_for{'clothesline/next'} = { ok => 1, speech => 'Next on the clothesline is Make coffee.',
	data => { count => 2, next => 'Make coffee' } };
matrix('clothesline/next', [
	[ q{what's next on the clothesline}, 'clothesline_next', qr/Make coffee/ ],
	[ 'what is next on the clothesline', 'clothesline_next', qr/Make coffee/ ],
	[ q{what's coming up on the line}, 'clothesline_next', qr/Make coffee/ ],
	[ q{what's next}, undef ],
	[ q{what's next on my calendar}, undef ],
]);

# ============================================================ 131 is the laundry dry
$store{'house/laundry/all'} = encode_json({ state => 'dry', updated => $now });
matrix('laundry/dry', [
	[ 'is the laundry dry', 'laundry', qr/Yes, the laundry is dry/ ],
	[ 'has the laundry dried', 'laundry', qr/Yes, the laundry is dry/ ],
	[ 'are the clothes dry', 'laundry', qr/Yes, the laundry is dry/ ],
	[ 'is the laundry clean', undef ],
	[ 'is the dishwasher done', undef ],
]);
$store{'house/laundry/all'} = encode_json({ state => 'wet', updated => $now });
matrix('laundry/wet', [
	[ 'is the laundry dry', 'laundry', qr/No, the laundry is still wet/ ],
	[ 'is the washing dry', 'laundry', qr/still wet/ ],
]);
{
	delete $store{'house/laundry/all'};
	my $r = answer('is the laundry dry');
	ok($r && $r->{'handled'}, 'no laundry reading is still answered');
	ok($r->{'no_state'}, 'and is marked as no state');
	like($r->{'speech'}, qr/no laundry state yet/, 'and says there is no laundry state yet');
}

# ============================================================ 142 the living room temperature
$store{'house/room_climate/all'} = encode_json({
	rooms => { living_room => { temperature => 21.5, unit => 'C', updated => $now } },
});
matrix('climate/living', [
	[ q{what's the temperature in the living room}, 'room_climate', qr/living room is 21\.5 degrees Celsius/ ],
	[ 'how warm is it in the living room', 'room_climate', qr/21\.5 degrees Celsius/ ],
	[ 'what is the living room temperature', 'room_climate', qr/21\.5 degrees Celsius/ ],
	[ 'how cold is the kitchen', undef ],
	[ q{what's the temperature outside}, undef ],
]);
{
	$store{'house/room_climate/all'} = encode_json({ rooms => {
		living_room => { temperature => 21.5, unit => 'C' },
		kitchen     => { temperature => 18, unit => 'C' },
	} });
	ok(!defined answer(q{what's the temperature}), 'two rooms and no room named declines');
	my $k = answer('how cold is the kitchen');
	ok($k && $k->{'handled'}, 'a named room answers when it has a reading');
	like($k->{'speech'}, qr/kitchen is 18 degrees Celsius/, 'the kitchen is spoken');
}
{
	delete $store{'house/room_climate/all'};
	ok(!defined answer(q{what's the temperature in the living room}), 'an unset room declines');
}

# ============================================================ 149 is the front door locked
$store{'house/door/all'} = encode_json({ doors => { front => { locked => 1, updated => $now } } });
matrix('door/locked', [
	[ 'is the front door locked', 'door', qr/The front door is locked/ ],
	[ 'did i lock the front door', 'door', qr/The front door is locked/ ],
	[ 'is the front door locked right now', 'door', qr/The front door is locked/ ],
	[ 'lock the front door', undef ],
	[ 'is the front door open', undef ],
]);
$store{'house/door/all'} = encode_json({ doors => { front => { locked => 0, updated => $now } } });
matrix('door/unlocked', [
	[ 'is the front door locked', 'door', qr/The front door is unlocked/ ],
]);
{
	delete $store{'house/door/all'};
	my $r = answer('is the front door locked');
	ok($r && $r->{'handled'}, 'an unknown door is still answered');
	is($r->{'known'}, 0, 'and is marked not known');
	like($r->{'speech'}, qr/do not know whether the front door is locked/, 'and says it does not know');
}
{
	$store{'house/door/all'} = encode_json({ doors => {
		front => { locked => 1 }, back => { locked => 1 },
	} });
	my $r = answer('are the doors locked');
	ok($r && $r->{'handled'}, 'several doors that agree are answered');
	like($r->{'speech'}, qr/All the doors are locked/, 'and speak together');
	$store{'house/door/all'} = encode_json({ doors => {
		front => { locked => 1 }, back => { locked => 0 },
	} });
	ok(!defined answer('are the doors locked'), 'several doors that disagree decline');
}

# ------------------------------------------------------------ the state store
{
	delete @store{ grep { /^house\// } keys %store };
	my $saved = &subs::_errand_state_write('laundry', { state => 'dry' });
	is(&subs::_errand_state_read('laundry')->{'state'}, 'dry', 'the state write round-trips');
	is($saved->{'updated'}, $now, 'the write stamps the house clock');
	&subs::_errand_state_write('laundry', { state => 'wet' });
	is(&subs::_errand_state_read('laundry')->{'state'}, 'wet', 'a second write replaces the state');
}

# ------------------------------------------------------------ the routes themselves
require 'JawnOS/Controller/manager_market.pm';
local *Manager::market_save_list = sub { return 1; };
@market_rows = (
	{ uuid => 'u1', text => 'Milk', kind => 'need' },
	{ uuid => 'u2', text => 'Batteries', kind => 'want' },
);
{
	my $c = FakeController->new(params => {});
	Manager::action_99721($c);
	is($c->{'answer'}{'ok'}, 1, 'the needs route answers');
	is($c->{'answer'}{'count'}, 1, 'the needs route filters by kind');
	is($c->{'answer'}{'items'}[0]{'text'}, 'Milk', 'the needs route names the need');
	$c = FakeController->new(params => {});
	Manager::action_99722($c);
	is($c->{'answer'}{'count'}, 1, 'the wants route filters by kind');
	is($c->{'answer'}{'items'}[0]{'text'}, 'Batteries', 'the wants route names the want');
}
{
	my $c = FakeController->new(params => { text => 'Batteries', kind => 'need' });
	Manager::action_3451($c);
	is($c->{'answer'}{'ok'}, 1, 'the kind write accepts a named item');
	is($c->{'answer'}{'found'}, 1, 'the kind write finds one row');
	is($c->{'answer'}{'kind'}, 'need', 'the kind write names the need list');
	$c = FakeController->new(params => { text => 'Batteries', kind => 'bogus' });
	Manager::action_3451($c);
	is($c->{'answer'}{'ok'}, 0, 'a kind that is neither need nor want is refused');
	$c = FakeController->new(params => { kind => 'need' });
	Manager::action_3451($c);
	is($c->{'answer'}{'ok'}, 0, 'a kind write with no item is refused');
}

require 'JawnOS/Controller/manager_sco.pm';
our @sco_calls;
local *Manager::sco_client = sub { return bless {}, 'FakeScoClient' };
{
	my $c = FakeController->new(params => {});
	Manager::action_99723($c);
	is($c->{'answer'}{'state'}, 'starting', 'the talk route answers the gateway state');
	is($sco_calls[-1]{'cmd'}, 'rtc', 'talk uses the rtc command');
	is($sco_calls[-1]{'action'}, 'start', 'talk starts the bridge');
}

require 'JawnOS/Controller/manager_misc12.pm';
{
	local *subs::clothesline_daily_hours = sub { return { sessions => [] } };
	local *subs::clothesline_sequence_anticipate = sub {
		return { list => [ { app => 'coffee_maker', wave => 0 }, { app => 'dishes', wave => 1 } ],
			current_wave => 0 };
	};
	my $c = FakeController->new(params => {});
	Manager::action_99725($c);
	is($c->{'answer'}{'ok'}, 1, 'the clothesline next route answers');
	is($c->{'answer'}{'count'}, 2, 'the route reads the learned head');
	is($c->{'answer'}{'next'}, 'Coffee Maker', 'the next step is named');
	{
		local *subs::clothesline_daily_hours = sub { die "no db\n" };
		$c = FakeController->new(params => {});
		Manager::action_99725($c);
		is($c->{'answer'}{'ok'}, 0, 'an unreadable line says so');
	}
}

require 'JawnOS/Controller/manager_house.pm';
{
	delete @store{ grep { /^house\// } keys %store };
	my $c = FakeController->new(params => { state => 'dry' });
	Manager::action_99731($c);
	is($c->{'answer'}{'ok'}, 1, 'the laundry write is accepted');
	is(&subs::_errand_state_read('laundry')->{'state'}, 'dry', 'the laundry write is stored');
	$c = FakeController->new(params => {});
	Manager::action_99730($c);
	is($c->{'answer'}{'known'}, 1, 'the laundry read knows the state');
	is($c->{'answer'}{'state'}, 'dry', 'the laundry read names the state');
	$c = FakeController->new(params => { state => 'bogus' });
	Manager::action_99731($c);
	is($c->{'answer'}{'ok'}, 0, 'a bad laundry state is refused');

	$c = FakeController->new(params => { room => 'living room', temperature => '21.5', unit => 'C' });
	Manager::action_99733($c);
	is($c->{'answer'}{'ok'}, 1, 'the room climate write is accepted');
	$c = FakeController->new(params => { room => 'living room' });
	Manager::action_99732($c);
	is($c->{'answer'}{'known'}, 1, 'the room climate read knows the room');
	is($c->{'answer'}{'temperature'}, 21.5, 'the room climate read names the temperature');
	$c = FakeController->new(params => { room => 'living room' });
	Manager::action_99733($c);
	is($c->{'answer'}{'ok'}, 0, 'a room climate write with no temperature is refused');

	$c = FakeController->new(params => { door => 'front door', locked => '1' });
	Manager::action_99735($c);
	is($c->{'answer'}{'ok'}, 1, 'the door write is accepted');
	$c = FakeController->new(params => { door => 'front' });
	Manager::action_99734($c);
	is($c->{'answer'}{'known'}, 1, 'the door read knows the door');
	is($c->{'answer'}{'locked'}, 1, 'the door read names it locked');
	$c = FakeController->new(params => { door => 'side' });
	Manager::action_99734($c);
	is($c->{'answer'}{'known'}, 0, 'a door with no reading is not known');
	$c = FakeController->new(params => { door => 'front', locked => 'perhaps' });
	Manager::action_99735($c);
	is($c->{'answer'}{'ok'}, 0, 'a door state that is neither locked nor unlocked is refused');
}

# ------------------------------------------------------------ the action speech
{
	my $needs = $by{'market/needs'};
	like($needs->{'speech'}->({ count => 2, items => [ { text => 'Milk' }, { text => 'Eggs' } ] }),
		qr/2 things from the store.*Milk and Eggs/, 'the needs action names its count and items');
	like($needs->{'speech'}->({ count => 0, items => [] }), qr/do not need anything/,
		'an empty need list says nothing is needed');
	my $wants = $by{'market/wants'};
	like($wants->{'speech'}->({ count => 1, items => [ { text => 'Batteries' } ] }),
		qr/1 thing: Batteries/, 'the wants action names its count and item');
	like($wants->{'speech'}->({ count => 0, items => [] }), qr/wish list is empty/,
		'an empty wish list says so');

	my $set_kind = $by{'market/set_kind'};
	like($set_kind->{'speech'}->({ ok => 1, text => 'Batteries', kind => 'want', found => 1 }),
		qr/Moved Batteries to your wish list/, 'the kind action speaks a move');
	like($set_kind->{'speech'}->({ ok => 1, text => 'Batteries', kind => 'want', found => 0 }),
		qr/could not find Batteries/, 'the kind action speaks a missing item');
	like($set_kind->{'speech'}->({ ok => 1, text => 'Batteries', kind => 'want', found => 2 }),
		qr/2 matching items/, 'the kind action speaks a multiple match');

	my $screen = $by{'phone/screen_calls'};
	like($screen->{'speech'}->({ ok => 1, state => 'armed' }), qr/armed the receptionist/,
		'the screen action speaks an armed reception');
	my $caller = $by{'phone/caller_words'};
	like($caller->{'speech'}->({ state => 'in_call', partial => 'may i ask' }),
		qr/caller is saying: may i ask/, 'the caller action speaks the partial line');
	like($caller->{'speech'}->({ state => 'in_call', transcript => [ { who => 'caller', text => 'hello' } ] }),
		qr/caller said: hello/, 'the caller action speaks the last finished line');
	like($caller->{'speech'}->({ state => 'in_call', transcript => [] }),
		qr/has not said anything yet/, 'an up call with no words says so');
	like($caller->{'speech'}->({ state => 'idle' }), qr/no call to listen to/,
		'an idle gateway says there is no call');
	like($caller->{'speech'}->({ state => 'unreachable' }), qr/could not reach the call gateway/,
		'an unreachable gateway says so');
	my $talk = $by{'phone/talk'};
	like($talk->{'speech'}->({ ok => 1, state => 'starting' }), qr/connected to the call/,
		'the talk action speaks a connection');

	my $next = $by{'clothesline/next'};
	like($next->{'speech'}->({ count => 1, next => 'Make coffee', items => [ { name => 'Make coffee' } ] }),
		qr/Next on the clothesline is Make coffee/, 'the next action names the step');
	like($next->{'speech'}->({ count => 0 }), qr/nothing next/,
		'an empty head says there is nothing next');

	my $laundry = $by{'house/laundry'};
	like($laundry->{'speech'}->({ known => 1, state => 'dry' }), qr/laundry is dry/,
		'the laundry action speaks a dry state');
	like($laundry->{'speech'}->({ known => 1, state => 'wet' }), qr/still wet/,
		'the laundry action speaks a wet state');
	like($laundry->{'speech'}->({ known => 0 }), qr/no laundry state yet/,
		'the laundry action is honest with no reading');
	my $set_laundry = $by{'house/set_laundry'};
	like($set_laundry->{'speech'}->({ state => 'dry' }), qr/marked dry/,
		'the laundry write action speaks its state');

	my $climate = $by{'house/room_climate'};
	like($climate->{'speech'}->({ known => 1, room => 'living_room', temperature => 21.5, unit => 'C' }),
		qr/living room is 21\.5 degrees Celsius/, 'the room action speaks the temperature');
	like($climate->{'speech'}->({ known => 0, room => 'kitchen' }),
		qr/no room climate reading for the kitchen/, 'an unread room says it has no reading');
	my $set_climate = $by{'house/set_room_climate'};
	like($set_climate->{'speech'}->({ room => 'living_room', temperature => 21.5, unit => 'C' }),
		qr/set the living room to 21\.5 degrees Celsius/, 'the room write action speaks its reading');

	my $door = $by{'house/door'};
	like($door->{'speech'}->({ known => 1, door => 'front', locked => 1 }),
		qr/front door is locked/, 'the door action speaks a locked door');
	like($door->{'speech'}->({ known => 1, door => 'front', locked => 0 }),
		qr/front door is unlocked/, 'the door action speaks an unlocked door');
	like($door->{'speech'}->({ known => 0, door => 'front' }),
		qr/do not know whether the front door is locked/, 'the door action is honest with no reading');
	my $set_door = $by{'house/set_door'};
	like($set_door->{'speech'}->({ door => 'front', locked => 1 }),
		qr/front door is now locked/, 'the door write action speaks its state');
}

done_testing;
