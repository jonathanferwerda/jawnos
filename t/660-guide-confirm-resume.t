# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part29.pm scripts/guide_audit.pl
# covers:    A bare confirmation on a machine holding a pending action resumes
#           that held action through the Manager helper instead of asking the
#           model to reconstruct it. The turn is written with path 'confirm',
#           model 'pending', the real question and a verified/ran/failed
#           outcome; the row is consumed so a second yes runs nothing, and a
#           line that carries a new command is not treated as a confirmation.
#           _guide_confirmation_line accepts bare yes forms and refuses a
#           refusal or a command riding on a yes; _guide_decline_line accepts
#           only a bare no. A staged appointment proposal is answered the same
#           way: yes promotes it through guide_promote_staged once, no discards
#           it, a failed save puts it back, and a yes with a command leaves it
#           pending. The controller prompt appends a MUSIC NOW block only on a
#           Music turn and only from the player state it read. The audit tallies
#           the new 'confirm' path. The same write asked again while it is held
#           keeps the row already waiting and is reported as a repeat, so a model
#           that repeats itself cannot stack a second proposal.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

# The domain layer is lazy: load the real definitions before anything stubs or
# calls them. The controller is a package Manager file like t/589's subject.
subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_outcome update_database
	db_insert db_select db_update
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The sandbox database is a snapshot, so force one schema pass: this guarantees
# guide_turn exists and leaves a clean ledger and no held writes behind.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-confirm-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query('delete from cache where app = ? and context = ?', '__president', 'app_action_pending');

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

{
	package GuideConfirmTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# ------------------------------------------------------------ the phrase reader
# The helper is private, but it is the whole decision: only a bare yes may run a
# held action. A refusal or a yes with a command on it must go to the model.
my @accepted = (
	'yes', 'yeah', 'yep', 'sure', 'ok', 'okay', 'alright',
	'go ahead', 'do it', 'please do', 'i confirm', 'confirm',
	'no need to confirm', "you don't need to confirm", 'correct',
	"go ahead, you don't need to confirm",
);
foreach my $phrase (@accepted) {
	ok(Manager::_guide_confirmation_line($phrase), "accepts '$phrase'");
}
is(Manager::_guide_confirmation_line("that\x{2019}s right"), 1,
	'accepts "that is right" written with a curly apostrophe');
is(Manager::_guide_confirmation_line('Yes, please.'), 1, 'accepts a punctuated yes please');
is(Manager::_guide_confirmation_line('GO AHEAD'), 1, 'accepts it in any case');

my @refused = (
	'no', "don't", 'cancel', 'never mind', 'stop',
	'yes, pause music', 'yes, the other one', 'what did you confirm',
);
foreach my $phrase (@refused) {
	ok(!Manager::_guide_confirmation_line($phrase), "refuses '$phrase'");
}

# ------------------------------------------------------------ the phrase reader, no
# A bare no is the other half of the same question. It must be as strict as the
# yes reader: a no with a choice or a command on it is a new instruction, and
# "stop" belongs to the Music app, not to a proposal.
my @declined = (
	'no', 'nope', 'nah', 'no thanks', 'no thank you', 'never mind',
	"don't", 'do not', 'cancel', 'not now', 'forget it', "please don't",
);
foreach my $phrase (@declined) {
	ok(Manager::_guide_decline_line($phrase), "declines '$phrase'");
}
my @not_declined = (
	'', 'yes', 'no, the other one', 'no, pause music', 'stop', 'wait',
	'no I meant 3pm', 'no need to confirm', 'nothing',
);
foreach my $phrase (@not_declined) {
	ok(!Manager::_guide_decline_line($phrase), "does not treat '$phrase' as a bare no");
}

# ------------------------------------------------------------ the MUSIC NOW block
# A Music turn reads the player state; the block names what it saw and the exact
# transport form. A turn that is not about Music must not read the player at all.
{
	my $calls = 0;
	no warnings 'redefine';
	local *Manager::music_transport_state = sub {
		$calls++;
		return { ok => 1, playing => 0, title => 'Blue in Green', file => '/music/blue.mp3' };
	};
	my $block = Manager::_guide_music_now(1);
	is($calls, 1, 'a Music turn reads the player state once');
	like($block, qr/MUSIC NOW/, 'the block is labelled MUSIC NOW');
	like($block, qr/\bthe player is paused\b/, 'it says the player is paused');
	like($block, qr/Blue in Green/, 'it names the track it read');
	like($block, qr/not the play_music search/, 'it separates transport play from the search');
	like($block, qr/\Q{"action":"app","app":"music","do":"transport","params":{"action":"play|pause|stop"}}\E/,
		'it gives the exact transport form');

	$calls = 0;
	my $none = Manager::_guide_music_now(0);
	is($none, '', 'a non-Music turn adds no block');
	is($calls, 0, 'and does not read the player state');

	my $empty = Manager::_guide_music_now_block({ ok => 1, playing => 0 });
	like($empty, qr/nothing is loaded/, 'an empty player says nothing is loaded');
	my $playing = Manager::_guide_music_now_block({ ok => 1, playing => 1, title => 'Song' });
	like($playing, qr/\bthe player is playing\b/, 'a playing player says so');
	is(Manager::_guide_music_now_block(undef), '', 'a state that could not be read adds no block');
}

my $controller_src = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
like($controller_src, qr/MUSIC NOW/, 'the controller prompt carries the MUSIC NOW block');
like($controller_src, qr/_guide_music_now\b/, 'and appends it through the helper');

# ------------------------------------------------------------ the resume
# One held write is seeded the way a spoken proposal stores it; the executor is
# localised so this tests the resume wiring, not the music route.
my $clock = 1_800_000_000_000;
my $exec_calls = 0;
my $seed_id;
{
	local *subs::rightNow = sub { $clock };
	local $subs::device = 'guide-test';
	$seed_id = Manager::app_action_pending_store({},
		{ app => 'music', do => 'transport', params => { action => 'pause' } });
	like($seed_id // '', qr/^[a-f0-9]{24}$/, 'the held write is seeded with its opaque id');
}

{
	local *subs::rightNow = sub { $clock };
	local *subs::device_setter = sub { 'computer' };
	local *subs::guide_turn_prune = sub { 0 };
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::media_unlock_device = sub { 'computer' };
	no warnings 'redefine';
	local *Manager::app_action_execute = sub {
		$exec_calls++;
		return {
			ok => 1,
			speech => 'Paused. Verified: playing is 0.',
			verified => 1,
			observed => { playing => 0 },
		};
	};

	my $vc = GuideConfirmTestController->new(param => {
		model => '',
		context => '{}',
		topic => '',
		transcript => encode_json([
			{ role => 'user', content => "go ahead, you don't need to confirm" },
		]),
	});
	Manager::action_34818($vc);

	my $out = $vc->{'rendered'} || {};
	is($out->{'action'}{'action'}, 'say', 'the confirmation answers with say');
	like($out->{'action'}{'text'} // '', qr/Paused/, 'and carries the executor speech');
	my $turn = $out->{'turn'};
	ok(defined $turn && length $turn, 'the turn is written');

	my $row = defined $turn ? turn_by_uuid($turn) : {};
	is($row->{'path'}, 'confirm', 'the turn path is confirm');
	is($row->{'outcome'}, 'verified', 'a read-back match records verified');
	is($row->{'action_ok'}, '1', 'the action is recorded as ok');
	is($row->{'action'}, 'app', 'the action is recorded as an app action');
	is($row->{'model'}, 'pending', 'the model column says pending, not a model');
	is($row->{'action_app'}, 'music', 'the app is recorded');
	is($row->{'question'}, "go ahead, you don't need to confirm", 'the real question is kept');
	my $args = eval { decode_json($row->{'action_args'} // '{}') } || {};
	is($args->{'app'}, 'music', 'the stored action args name the app');
	is($args->{'do'}, 'transport', 'and the do');
	is($exec_calls, 1, 'the held action ran exactly once');

	my $left = Manager::app_action_pending_list($vc, 'computer');
	is(scalar @{ $left || [] }, 0, 'the held row is consumed');

	# A second confirmation with nothing held must not invent or rerun anything;
	# with no model selected it falls through to the existing no-model answer.
	my $again = GuideConfirmTestController->new(param => {
		model => '',
		context => '{}',
		topic => '',
		transcript => encode_json([
			{ role => 'user', content => 'yes' },
		]),
	});
	Manager::action_34818($again);
	like($again->{'rendered'}{'error'} // '', qr/No Guide model is set/,
		'a second confirmation with nothing held falls through to the no-model error');
	is($again->{'rendered'}{'action'}, undef, 'and runs no action');
	is($exec_calls, 1, 'and does not run the executor again');

	# A line that carries a command is not a confirmation: it leaves the held
	# write for the person's next real yes and runs nothing itself.
	local $subs::device = 'guide-test';
	local *subs::rightNow = sub { $clock };
	my $held_id = Manager::app_action_pending_store({},
		{ app => 'music', do => 'transport', params => { action => 'pause' } });
	ok(defined $held_id, 'a held write is seeded again');

	my $cmd = GuideConfirmTestController->new(param => {
		model => '',
		context => '{}',
		topic => '',
		transcript => encode_json([
			{ role => 'user', content => 'play music' },
		]),
	});
	Manager::action_34818($cmd);
	my $still = Manager::app_action_pending_list($cmd, 'computer');
	is(scalar @{ $still || [] }, 1, 'a new command leaves the held write in place');
	is($exec_calls, 1, 'and runs nothing through the executor');
}

# ------------------------------------------------------------ the held write once
# A model that repeats the same write must not stack a second "should I?" behind
# the first. The store keeps the row already waiting and says it is a repeat; a
# different write still replaces it, and the TTL does not slide on a repeat.
{
	local $subs::device = 'guide-hold-test';
	local *subs::rightNow = sub { $clock };
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::media_unlock_device = sub { 'computer' };
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'app_action_pending');
	my $repeat = 1;
	my $first = Manager::app_action_pending_store({},
		{ app => 'music', do => 'transport', params => { action => 'pause' } });
	my $second = Manager::app_action_pending_store({},
		{ app => 'music', do => 'transport', params => { action => 'pause' } }, \$repeat);
	is($second, $first, 'the same write keeps the row already held');
	is($repeat, 1, 'and is reported as a repeat');
	my $list = Manager::app_action_pending_list(undef, 'computer');
	is(scalar @{ $list || [] }, 1, 'so only one proposal is waiting');

	$repeat = 0;
	my $different = Manager::app_action_pending_store({},
		{ app => 'music', do => 'transport', params => { action => 'play' } }, \$repeat);
	is($different, $first, 'the speaker keeps one held id');
	is($repeat, 0, 'a different write is not a repeat');
	my $taken = Manager::app_action_pending_take({});
	is($taken->{'params'}{'action'}, 'play', 'and it replaces the held row');
	my $left = Manager::app_action_pending_list(undef, 'computer');
	is(scalar @{ $left || [] }, 0, 'the block leaves no held write behind');
}

# ------------------------------------------------------------ the staged proposal
# A bare yes or no answers the appointment proposal this machine is holding,
# through the Staged card's own promote path, without a model turn. The claim is
# the row's status moving off pending, so a second yes finds nothing left to
# apply; a decline drops the proposal the old prompt told the model to discard.
{
	my $dev = 'guide-staged-confirm';
	local $subs::device = $dev;
	local *subs::rightNow = sub { $clock };
	local *subs::device_setter = sub { $dev };
	local *subs::guide_turn_prune = sub { 0 };
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::media_unlock_device = sub { $dev };
	subs::db_query('delete from cache where app = ? and context = ?',
		'__president', 'app_action_pending');
	subs::db_query('delete from staged_appointments where device = ?', $dev);

	my @promoted;
	local *Manager::guide_promote_staged = sub {
		my ($c, $uuid) = @_;
		push @promoted, $uuid;
		subs::db_update('staged_appointments', { status => 'promoted' }, { uuid => $uuid });
		return { promoted => $uuid, uuid => 'real-' . $uuid, app => 'dentist' };
	};

	my $seed = sub {
		my ($uuid) = @_;
		subs::db_insert('staged_appointments', {
			uuid => $uuid, staged_time => $clock, source => 'test',
			app => 'dentist', type => 'start', timestamp => $clock + 3_600_000,
			title => 'Dentist', notes => '', data => '', device => $dev,
			status => 'pending',
		});
	};
	my $ask = sub {
		my ($line) = @_;
		my $vc = GuideConfirmTestController->new(param => {
			model => '', context => '{}', topic => '',
			transcript => encode_json([ { role => 'user', content => $line } ]),
		});
		Manager::action_34818($vc);
		return $vc->{'rendered'} || {};
	};

	# yes applies once
	my $uuid = 'staged-yes-' . int(rand(1_000_000));
	$seed->($uuid);
	my $yes = $ask->('yes');
	is_deeply(\@promoted, [$uuid], 'a bare yes promotes the staged proposal');
	like($yes->{'action'}{'text'} // '', qr/^Saved "Dentist"\.$/,
		'and says it is saved, naming what was saved');
	my $turn = turn_by_uuid($yes->{'turn'});
	is($turn->{'path'}, 'confirm', 'the turn path is confirm');
	is($turn->{'model'}, 'pending', 'the model column says pending');
	is($turn->{'action'}, 'promote', 'the action is recorded as promote');
	is($turn->{'action_ok'}, '1', 'the save is recorded as ok');
	is($turn->{'outcome'}, 'confirmed', 'and confirmed');
	is($turn->{'action_app'}, 'dentist', 'the app is recorded');
	is($turn->{'action_result_uuid'}, "real-$uuid", 'the written appointment is recorded');
	my $row = subs::db_select('staged_appointments', undef, { uuid => $uuid })->hash || {};
	is($row->{'status'}, 'promoted', 'the proposal is no longer pending');

	# yes twice does not
	my $again = $ask->('yes');
	is(scalar @promoted, 1, 'a second yes does not promote it again');
	like($again->{'error'} // '', qr/No Guide model is set/,
		'and falls through to the no-model answer');

	# no discards
	my $uuid_no = 'staged-no-' . int(rand(1_000_000));
	$seed->($uuid_no);
	my $no = $ask->('no thanks');
	my $dropped = subs::db_select('staged_appointments', undef, { uuid => $uuid_no })->hash || {};
	is($dropped->{'status'}, 'discarded', 'a bare no discards the proposal');
	is(scalar @promoted, 1, 'and promotes nothing');
	is($no->{'action'}{'text'}, 'Dropped the staged appointment.', 'and says it was dropped');
	my $turn_no = turn_by_uuid($no->{'turn'});
	is($turn_no->{'path'}, 'confirm', 'the discard is on the confirm path');
	is($turn_no->{'action'}, 'discard', 'the turn records the discard');
	is($turn_no->{'outcome'}, 'discarded', 'with a discarded outcome');

	# a yes carrying a command is not a bare yes
	my $uuid_cmd = 'staged-cmd-' . int(rand(1_000_000));
	$seed->($uuid_cmd);
	$ask->('yes, play music');
	my $still = subs::db_select('staged_appointments', undef, { uuid => $uuid_cmd })->hash || {};
	is($still->{'status'}, 'pending', 'a yes with a command leaves the proposal pending');
	is(scalar @promoted, 1, 'and promotes nothing');

	# a save that failed is spoken, recorded, and put back on the card
	my $uuid_bad = 'staged-bad-' . int(rand(1_000_000));
	$seed->($uuid_bad);
	{
		local *Manager::guide_promote_staged = sub { return { error => 'that appointment is gone' } };
		my $bad = $ask->('yes');
		like($bad->{'action'}{'text'} // '', qr/^I could not save it: that appointment is gone\.$/,
			'a save that failed says why');
		my $back = subs::db_select('staged_appointments', undef, { uuid => $uuid_bad })->hash || {};
		is($back->{'status'}, 'pending', 'and puts the proposal back for another try');
		my $turn_bad = turn_by_uuid($bad->{'turn'});
		is($turn_bad->{'outcome'}, 'failed', 'and records the failure');
	}
}

# ------------------------------------------------------------ the audit path
# The new path must be known to the report, or a confirm turn would be listed as
# "other" and hidden from the path tally.
{
	require(root() . '/scripts/guide_audit.pl');
	my $now = 2_000_000_000_000;
	my $report = guide_audit_report(
		[ { timestamp => $now - 1000, surface => 'act', path => 'confirm',
		    question => 'pause music', outcome => 'verified', action_ok => '1' } ],
		$now, days => 7
	);
	is($report->{'volume'}{'paths'}{'confirm'}, 1,
		'the audit tallies a confirm turn under its own path');
	is($report->{'volume'}{'paths'}{'other'}, 0,
		'a confirm turn is not counted as other');
}

done_testing();
