# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Domain/CapabilityLang.pm perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/gb/13_voice_actions_media.pl perl/jobs.pl perl/help.pl
# covers:    A write is read back from the app's own state. The comparison
#           helper handles equals/not_equals/contains/exists and numbers vs
#           strings; each capability's registry row carries its verify clause
#           (the emitted rows too), proving Music transport (play, resume,
#           pause, stop), Sound volume, and Budget record_spend by the
#           transaction uuid the write returned ($result.<key> substituted into
#           the read params and the match); a capability without a verify clause
#           runs unverified; app_action_execute carries
#           verified/observed/verify_miss, keeps the
#           write ok on a miss, and lets the model name its own expect. A miss
#           also carries verify_seen - the value the read-back actually saw - so
#           the next step knows what to change.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON ();

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Manager/Part29.pm';

my $match = $Manager::APP_EXPECT_MATCH;
ok(ref $match eq 'CODE', 'the comparison helper is exposed for direct testing');

# ------------------------------------------------------------ the comparison
is($match->({ field => 'playing', equals => 1 }, { playing => 1 }, {}), 1,
	'equals matches the field');
is($match->({ field => 'playing', equals => 0 }, { playing => 1 }, {}), 0,
	'equals rejects a different value');
is($match->({ field => 'playing', not_equals => 1 }, { playing => 0 }, {}), 1,
	'not_equals matches a different value');
is($match->({ field => 'title', contains => 'Trek' }, { title => 'Star Trek' }, {}), 1,
	'contains matches a substring');
is($match->({ field => 'title', contains => 'Trek' }, { title => 'Voyager' }, {}), 0,
	'contains rejects a missing substring');
is($match->({ field => 'tags', contains => 'jazz' }, { tags => [ 'rock', 'jazz' ] }, {}), 1,
	'contains matches an array element');
is($match->({ field => 'uuid', exists => 1 }, { uuid => 'x' }, {}), 1,
	'exists is true for a present field');
is($match->({ field => 'uuid', exists => 1 }, {}, {}), 0,
	'exists is false for a missing field');
is($match->({ field => 'uuid', exists => 0 }, {}, {}), 1,
	'exists 0 accepts a missing field');
is($match->({ target => 'playing', equals => 1 }, { playing => 1 }, {}), 1,
	'target is accepted as the data key');

# A numeric-looking pair compares numerically; other strings compare as text.
is($match->({ field => 'volume', equals => '25' }, { volume => 25 }, {}), 1,
	'a numeric string matches the number');
is($match->({ field => 'volume', equals => 25 }, { volume => '25' }, {}), 1,
	'a number matches the numeric string');
is($match->({ field => 'title', equals => 'Star' }, { title => 'star' }, {}), 0,
	'non-numeric strings compare case-sensitively');
is($match->({ field => 'volume', equals => '$volume' }, { volume => 25 }, { volume => '25' }), 1,
	'a $param placeholder is substituted from the write params');
ok(!defined $match->({ field => 'volume', equals => '$volume' }, { volume => 25 }, {}),
	'a missing placeholder means the expectation is skipped');
is($match->({ field => 'volume', equals => '$volume' }, { volume => 25 }, { volume => '25' }), 1,
	'a $param placeholder is substituted from the write params');
is($match->({ field => 'transaction.uuid', equals => '$result.uuid' },
	{ transaction => { uuid => 'tx-1' } }, {}, { uuid => 'tx-1' }), 1,
	'a dotted field and $result.<key> compare the write\'s returned uuid');
is($match->({ field => 'transaction.uuid', equals => '$result.uuid' },
	{ transaction => { uuid => 'tx-other' } }, {}, { uuid => 'tx-1' }), 0,
	'a different returned uuid does not match');
is(($Manager::APP_EXPECT_SUBST->('$result.transaction.uuid', {}, { transaction => { uuid => 'tx-1' } }))[1],
	'tx-1', '$result.<path> reads a nested key from the write result');
ok(!($Manager::APP_EXPECT_SUBST->('$result.uuid', {}, {}))[0],
	'a missing result key is flagged rather than substituted empty');

# --------------------------------------------------- the registry verify rows
my $music_row = help::app_action_find('music', 'transport');
my $music_verify = ref $music_row eq 'HASH' ? $music_row->{'verify'} : undef;
is(ref $music_verify eq 'HASH' ? ($music_verify->{'by'} // '') : '', 'action',
	'the transport spec is chosen by its action');
my $music_variants = ref $music_verify eq 'HASH' && ref $music_verify->{'variants'} eq 'HASH'
	? $music_verify->{'variants'} : {};
is($music_variants->{'play'}{'do'}, 'now_playing', 'play reads now_playing');
is($music_variants->{'play'}{'equals'}, 1, 'play expects playing 1');
is($music_variants->{'resume'}{'do'}, 'now_playing', 'resume reads now_playing');
is($music_variants->{'resume'}{'equals'}, 1, 'resume expects playing 1');
is($music_variants->{'resume'}{'miss'}, 'the player did not resume',
	'resume has its own miss, not play\'s');
is($music_variants->{'pause'}{'equals'}, 0, 'pause expects playing 0');
is($music_variants->{'stop'}{'equals'}, 0, 'stop expects playing 0');

my $sound_row = help::app_action_find('sound', 'set_volume');
my $sound_verify = ref $sound_row eq 'HASH' ? $sound_row->{'verify'} : undef;
is(ref $sound_verify eq 'HASH' ? ($sound_verify->{'do'} // '') : '', 'volume',
	'set_volume reads the volume');
is(ref $sound_verify eq 'HASH' ? ($sound_verify->{'field'} // '') : '', 'volume',
	'set_volume checks the volume field');
is(ref $sound_verify eq 'HASH' ? ($sound_verify->{'equals'} // '') : '', '$volume',
	'set_volume expects the supplied level');

my $spend_row = help::app_action_find('budget', 'record_spend');
my $spend_verify = ref $spend_row eq 'HASH' ? $spend_row->{'verify'} : undef;
is(ref $spend_verify eq 'HASH' ? ($spend_verify->{'do'} // '') : '',
	'transaction_information', 'record_spend reads transaction_information back');
is(ref $spend_verify eq 'HASH' ? ($spend_verify->{'field'} // '') : '',
	'transaction.uuid', 'record_spend checks the nested transaction uuid');
is(ref $spend_verify eq 'HASH' ? ($spend_verify->{'equals'} // '') : '',
	'$result.uuid', 'record_spend expects the uuid the write returned');
is_deeply(ref $spend_verify eq 'HASH' ? $spend_verify->{'read_params'} : undef,
	{ uuid => '$result.uuid' },
	'record_spend passes the returned uuid to the read action');
my $tx_read_row = help::app_action_find('budget', 'transaction_information');
is(ref $tx_read_row eq 'HASH' ? ($tx_read_row->{'kind'} // '') : '', 'read',
	'the transaction read-back is a read action');
is(ref $tx_read_row eq 'HASH' ? ($tx_read_row->{'route'} // '') : '',
	'/manager/transaction/information', 'the transaction read-back names its route');
ok(ref $tx_read_row eq 'HASH' && ref $tx_read_row->{'required'} eq 'HASH'
	&& $tx_read_row->{'required'}{'uuid'},
	'the transaction read-back requires the uuid');

# The emitted registry data carries the same verify clauses.
my ($gen_music) = grep {
	($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'transport'
} @gb::app_actions_generated;
is_deeply($gen_music && $gen_music->{'verify'}, $music_verify,
	'the emitted music transport row carries its verify clause');
my ($gen_sound) = grep {
	($_->{'app'} // '') eq 'sound' && ($_->{'do'} // '') eq 'set_volume'
} @gb::app_actions_generated;
is_deeply($gen_sound && $gen_sound->{'verify'}, $sound_verify,
	'the emitted sound set_volume row carries its verify clause');
ok(!ref(help::app_action_find('camera', 'photo')->{'verify'}),
	'a capability without a verify clause carries none');

# Music fullscreen reads its own state back through now_playing, so a leave that
# did not actually leave the page is caught instead of spoken as done.
my $fs_row = help::app_action_find('music', 'fullscreen');
my $fs_verify = ref $fs_row eq 'HASH' ? $fs_row->{'verify'} : undef;
is(ref $fs_verify eq 'HASH' ? ($fs_verify->{'do'} // '') : '', 'now_playing',
	'fullscreen reads now_playing back');
is(ref $fs_verify eq 'HASH' ? ($fs_verify->{'field'} // '') : '', 'fullscreen',
	'fullscreen checks the fullscreen field');
is(ref $fs_verify eq 'HASH' ? ($fs_verify->{'equals'} // '') : '', '$value',
	'fullscreen expects the requested on/off value');
is($Manager::APP_VERIFY_PREPARE->($fs_verify, { value => '0' })->{'equals'},
	'0', 'a leave expects fullscreen 0');
my ($gen_fs) = grep {
	($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'fullscreen'
} @gb::app_actions_generated;
is_deeply($gen_fs && $gen_fs->{'verify'}, $fs_verify,
	'the emitted fullscreen row carries its verify clause');

# ------------------------------------------------------------ the executor
local *Manager::help_app_visible = sub { 1 };
local *Manager::media_unlock_device = sub { 'device123' };
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return 'off' if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};

my $playing = 1;
my $playing_reads = 0;
my $playing_flip_after = 0;
my $volume = 25;
my $read_fails = 0;
my $tx_write_uuid = 'tx-1';
my $tx_write_has_uuid = 1;
my $tx_read_uuid = 'tx-1';
my $tx_read_has_uuid = 1;
my $tx_read_broken = '';
my $tx_read_seen_uuid = '';
my $tx_read_calls = 0;
{
	no warnings 'redefine';
	*main::Manager::action_16986 = sub {
		my $c = shift;
		my %out = (app => 'grocery', timestamp => 1, navigation => 'once');
		$out{'uuid'} = $tx_write_uuid if $tx_write_has_uuid;
		$c->render(json => \%out);
	};
	*main::Manager::action_16939 = sub {
		my $c = shift;
		$tx_read_calls++;
		$tx_read_seen_uuid = $c->param('uuid') // '';
		return $c->render(text => 'not a state') if $tx_read_broken eq 'text';
		return $c->render(json => { error => 'not found' }) if $tx_read_broken eq 'error';
		my %tx = (app => 'grocery');
		$tx{'uuid'} = $tx_read_uuid if $tx_read_has_uuid;
		$c->render(json => { autofillers => [], html => '', transaction => \%tx });
	};
	*main::Manager::action_99710 = sub {
		my $c = shift;
		$c->render(json => { ok => 1, action => ($c->param('action') // '') });
	};
	*main::Manager::action_99740 = sub {
		my $c = shift;
		$playing_reads++;
		return $c->render(text => 'not a state') if $read_fails;
		my $state = ($playing_flip_after && $playing_reads > $playing_flip_after) ? 1 : $playing;
		$c->render(json => { ok => 1, playing => $state });
	};
	*main::Manager::action_45412 = sub {
		my $c = shift;
		my $v = $c->param('volume');
		$volume = $v if defined $v && $v =~ /^\d+$/;
		$c->render(json => { ok => 1, volume => $volume });
	};
	*main::Manager::action_45411 = sub {
		my $c = shift;
		return $c->render(text => 'not a state') if $read_fails;
		$c->render(json => { ok => 1, volume => $volume });
	};
	*main::Manager::action_92011 = sub {
		my $c = shift;
		$c->render(json => { ok => 1 });
	};
}

my $fake_app;
sub fake_controller {
	$fake_app ||= Mojolicious->new(quiet => 1);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path('/manager/help/app');
	return $fake_app->build_controller($tx);
}
my $c = fake_controller();
my $fast = { _verify_attempts => 1, _verify_delay => 0 };

# The private verify flag must not turn a write into a silent read-back.
my ($guarded, $guarded_obs, $guarded_miss) = $Manager::APP_VERIFY_RUN->(
	$c, { app => 'music' },
	{ app => 'sound', do => 'set_volume', field => 'volume', equals => 1 },
	$fast);
is($guarded, 0, 'a write is not run as a read-back');
is_deeply($guarded_obs, {}, 'no state is observed for a write read-back');
is($guarded_miss, 'I could not read the state back', 'the guard reports an unreadable state');

# A play is proved by the player saying it is playing.
$playing = 1;
my $play = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'play' }, confirmed => 1 },
	{ %$fast });
ok($play->{'ok'}, 'the play write runs');
is($play->{'verified'}, 1, 'the play write is verified');
is_deeply($play->{'observed'}, { ok => 1, playing => 1 }, 'the read-back is carried');
like($play->{'speech'}, qr/Verified: playing is 1\./, 'the speech says what was verified');

# A resume is the server's own transport verb (the intent names resume, not
# play), so the map needs its own proof. Without it, a resume that did nothing
# came back 'ran' and the person was told it worked.
$playing = 1;
my $resume = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'resume' }, confirmed => 1 },
	{ %$fast });
ok($resume->{'ok'}, 'the resume write runs');
is($resume->{'verified'}, 1, 'the resume write is verified');
like($resume->{'speech'}, qr/Verified: playing is 1\./, 'the resume speech names the state');

$playing = 0;
my $resume_miss = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'resume' }, confirmed => 1 },
	{ %$fast });
ok($resume_miss->{'ok'}, 'a resume that did not start still answers ok');
is($resume_miss->{'verified'}, 0, 'but it is unverified');
is($resume_miss->{'verify_miss'}, 'the player did not resume', 'and names its own miss');

# The browser writes the shared player cache a moment after the console
# command arrives, so Music transport gets a longer read-back window than a
# synchronous app route. A read-back that lands on the fifth poll still wins;
# an explicit test setting still bounds the loop.
$playing = 0;
$playing_flip_after = 4;
$playing_reads = 0;
my $late = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'play' }, confirmed => 1 },
	{ _verify_delay => 0 });
is($late->{'verified'}, 1, 'a Music transport read-back that lands on the fifth poll verifies');
is($playing_reads, 5, 'the Music transport read-back waits past the four-attempt app-route window');
$playing_flip_after = 0;
$playing = 1;

# A pause is proved by the player saying it is not playing.
$playing = 0;
my $pause = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'pause' }, confirmed => 1 },
	{ %$fast });
is($pause->{'verified'}, 1, 'the pause write is verified');
like($pause->{'speech'}, qr/Verified: playing is 0\./, 'the pause speech carries the level');

# A stop that did not stop is a miss, but the write stays a success.
$playing = 1;
my $stop = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'stop' }, confirmed => 1 },
	{ %$fast });
ok($stop->{'ok'}, 'a missed verification does not fail the write');
is($stop->{'verified'}, 0, 'the stop write is unverified');
is($stop->{'verify_miss'}, 'the player is still playing', 'the miss says what went wrong');
is($stop->{'verify_seen'}, 'playing is 1', 'the miss names the value it saw');
like($stop->{'speech'}, qr/But the player is still playing\./, 'the speech says it is unverified');

# An absolute volume is proved by reading the level back.
$volume = 25;
my $loud = Manager::app_action_execute($c,
	{ action => 'app', app => 'sound', do => 'set_volume', params => { volume => '40' }, confirmed => 1 },
	{ %$fast });
ok($loud->{'ok'}, 'the volume write runs');
is($loud->{'verified'}, 1, 'the volume write is verified');
is($loud->{'observed'}{'volume'}, 40, 'the observed volume is the read level');
like($loud->{'speech'}, qr/Verified: volume is 40\./, 'the volume speech carries the level');

# A delta has no fixed expected level, so it is not verified at all.
my $nudge = Manager::app_action_execute($c,
	{ action => 'app', app => 'sound', do => 'set_volume', params => { delta => '10' }, confirmed => 1 },
	{ %$fast });
ok($nudge->{'ok'}, 'the delta write runs');
ok(!exists $nudge->{'verified'}, 'a delta write is not verified');
unlike($nudge->{'speech'}, qr/Verified/, 'and the speech claims no verification');

# A read that cannot answer is unverified, not a failed write.
$read_fails = 1;
$playing = 1;
my $blind = Manager::app_action_execute($c,
	{ action => 'app', app => 'music', do => 'transport', params => { action => 'play' }, confirmed => 1 },
	{ %$fast });
ok($blind->{'ok'}, 'the write stays ok when the read cannot answer');
is($blind->{'verified'}, 0, 'the write is unverified');
is_deeply($blind->{'observed'}, {}, 'the observation is empty');
is($blind->{'verify_miss'}, 'I could not read the state back',
	'the miss names the unreadable state');
ok(!exists $blind->{'verify_seen'}, 'an unreadable state names no value');
like($blind->{'speech'}, qr/But I could not read the state back\./,
	'the speech says the state could not be read');
$read_fails = 0;

# The seen text names the expected field first, skips the read's own ok flag,
# keeps one line and never grows past four facts.
is(Manager::_app_verify_seen({ field => 'volume' }, { ok => 1, muted => 0, volume => 40 }),
	'volume is 40, muted is 0', 'the named field leads and ok is never shown');
is(Manager::_app_verify_seen({ field => 'uuid', exists => 1 }, {}),
	'uuid is missing', 'a field the read did not return says missing');
is(Manager::_app_verify_seen({ field => 'title' }, { title => "  Star\nTrek  " }),
	'title is Star Trek', 'a value is flattened to one line');
is(Manager::_app_verify_seen({}, { a => 1, b => 2, c => 3, d => 4, e => 5 }),
	'a is 1, b is 2, c is 3, d is 4', 'at most four facts ride along');

# A capability without a verify clause runs the write and claims no read-back.
my $photo = Manager::app_action_execute($c,
	{ action => 'app', app => 'camera', do => 'photo', params => {}, confirmed => 1 },
	{ %$fast });
ok($photo->{'ok'}, 'a write without a verify clause runs');
ok(!exists $photo->{'verified'}, 'and it is not marked verified');
unlike($photo->{'speech'}, qr/Verified/, 'and the speech claims no verification');
is($Manager::APP_VERIFY_SPEC->(help::app_action_find('camera', 'photo')), undef,
	'the verify spec is undef for a capability without a verify clause');

# The model may name its own read-back, with field or target.
$playing = 0;
my $expect = Manager::app_action_execute($c,
	{
		action => 'app', app => 'music', do => 'transport',
		params => { action => 'play' }, confirmed => 1,
		expect => { do => 'now_playing', field => 'playing', equals => 0 },
	},
	{ %$fast });
is($expect->{'verified'}, 1, 'the model expectation overrides the built-in one');
$playing = 1;
my $target = Manager::app_action_execute($c,
	{
		action => 'app', app => 'music', do => 'transport',
		params => { action => 'play' }, confirmed => 1,
		expect => { do => 'now_playing', target => 'playing', equals => 1 },
	},
	{ %$fast });
is($target->{'verified'}, 1, 'expect accepts target as the data key');

# A ledger write proves itself by reading the transaction back by the uuid the
# write route returned.
my $spend_params = {
	account => 'cash', app => 'grocery', movement => 'expense', total => '12.50',
};
$tx_write_uuid = 'tx-1'; $tx_write_has_uuid = 1;
$tx_read_uuid = 'tx-1'; $tx_read_has_uuid = 1;
$tx_read_broken = ''; $tx_read_seen_uuid = ''; $tx_read_calls = 0;
my $spend = Manager::app_action_execute($c,
	{ action => 'app', app => 'budget', do => 'record_spend',
	  params => $spend_params, confirmed => 1 },
	{ %$fast });
ok($spend->{'ok'}, 'the record_spend write runs');
is($spend->{'verified'}, 1, 'the record_spend write is verified');
is($tx_read_calls, 1, 'the transaction read-back ran once');
is($tx_read_seen_uuid, 'tx-1', 'the read-back received the uuid from the write result');
is($spend->{'observed'}{'transaction'}{'uuid'}, 'tx-1',
	'the observed read-back carries the transaction uuid');
like($spend->{'speech'}, qr/Verified: transaction\.uuid is tx-1\./,
	'the speech says which transaction was verified');

# A read-back that finds a different row is unverified, but the write stays ok.
$tx_read_uuid = 'tx-other';
my $spend_mismatch = Manager::app_action_execute($c,
	{ action => 'app', app => 'budget', do => 'record_spend',
	  params => $spend_params, confirmed => 1 },
	{ %$fast });
ok($spend_mismatch->{'ok'}, 'a mismatched read-back still leaves the write ok');
is($spend_mismatch->{'verified'}, 0, 'a different uuid is unverified');
is($spend_mismatch->{'verify_miss'}, 'the transaction was not recorded',
	'the miss says the transaction was not recorded');
like($spend_mismatch->{'speech'}, qr/But the transaction was not recorded\./,
	'the speech carries the miss sentence');
like($spend_mismatch->{'verify_seen'} // '', qr/transaction\.uuid is tx-other/,
	'the miss names the uuid it actually saw');

# A read-back with no transaction uuid is likewise unverified.
$tx_read_uuid = 'tx-1'; $tx_read_has_uuid = 0;
my $spend_missing = Manager::app_action_execute($c,
	{ action => 'app', app => 'budget', do => 'record_spend',
	  params => $spend_params, confirmed => 1 },
	{ %$fast });
ok($spend_missing->{'ok'}, 'a read-back with no uuid still leaves the write ok');
is($spend_missing->{'verified'}, 0, 'a missing read-back uuid is unverified');
is($spend_missing->{'verify_miss'}, 'the transaction was not recorded',
	'the missing uuid uses the transaction miss');
like($spend_missing->{'verify_seen'} // '', qr/transaction\.uuid is missing/,
	'the miss says the uuid was missing');

# A read route that fails or answers non-JSON is unverified, not a failed write.
$tx_read_has_uuid = 1;
for my $broken (qw(text error)) {
	$tx_read_broken = $broken;
	my $spend_blind = Manager::app_action_execute($c,
		{ action => 'app', app => 'budget', do => 'record_spend',
		  params => $spend_params, confirmed => 1 },
		{ %$fast });
	ok($spend_blind->{'ok'}, "the write stays ok when the read answers $broken");
	is($spend_blind->{'verified'}, 0, "a $broken read answer is unverified");
	is($spend_blind->{'verify_miss'}, 'I could not read the state back',
		"a $broken read answer names the unreadable state");
	like($spend_blind->{'speech'}, qr/But I could not read the state back\./,
		"the speech says the $broken read could not be read");
}
$tx_read_broken = '';

# A write route that returns no uuid skips the read-back rather than crashing or
# claiming a proof.
$tx_write_has_uuid = 0; $tx_read_calls = 0;
my $spend_no_uuid = Manager::app_action_execute($c,
	{ action => 'app', app => 'budget', do => 'record_spend',
	  params => $spend_params, confirmed => 1 },
	{ %$fast });
ok($spend_no_uuid->{'ok'}, 'a write whose route returns no uuid still runs');
ok(!exists $spend_no_uuid->{'verified'}, 'a write with no returned uuid is not verified');
unlike($spend_no_uuid->{'speech'}, qr/Verified/, 'and the speech claims no verification');
is($tx_read_calls, 0, 'no read-back runs when the write returned no uuid');
$tx_write_has_uuid = 1;

# ---------------------------------------------------- the second look
&subs::preload($_) for qw(
	subprocessor setting_setter setting_grabber guide_speech_allowed
	guide_reply_trim controller_builder rightNow
);
{
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::media_unlock_device = sub { 'device123' };
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return 'off' if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
		return '';
	};
	local *subs::controller_builder = sub { return $c };
	local *subs::guide_reply_trim = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::guide_speech_allowed = sub { return 0 };
	local *subs::rightNow = sub { return 1766000000000 };
	my @bubbles;
	local *subs::setting_setter = sub {
		my ($row) = @_;
		push @bubbles, $row if ($row && ($row->{'setting'} // '') eq 'the_jawn_bubble');
		return 1;
	};

	ok(Manager::_app_verify_uses_result({ equals => '$result.uuid' }),
		'a result-dependent spec is not retried blindly');
	ok(!Manager::_app_verify_uses_result({ equals => '$value' }),
		'a simple expected value can be retried');

	my $serial = 'tok-1';
	local *Manager::_guide_command_serial_changed = sub {
		my ($token) = @_;
		return 1 if !defined $token || !length $token;
		return $token ne $serial ? 1 : 0;
	};
	my $raw_vol = { do => 'volume', field => 'volume', equals => '$volume',
		miss => 'the volume did not change' };
	my $spec_vol = $Manager::APP_VERIFY_PREPARE->($raw_vol, { volume => '40' });

	# The delayed read misses, the retry writes the volume, the second read sees it.
	$volume = 10;
	@bubbles = ();
	my $payload = {
		token => 'tok-1', at => 1765999990000,
		app => 'sound', do => 'set_volume', params => { volume => '40' },
		spec => $spec_vol, raw_spec => $raw_vol, retry => 1,
		delay => 0, retry_delay => 0,
	};
	my $retried = Manager::app_verify_followup_run($payload);
	ok($retried, 'a delayed miss retries the write and verifies it');
	is($volume, 40, 'the retry actually ran the same write');
	is(scalar @bubbles, 1, 'and one follow-up bubble is written');
	my $row = eval { Mojo::JSON::decode_json($bubbles[0]->{'value'} // '') };
	is(ref $row, 'HASH', 'the bubble row is JSON');
	is($row->{'kind'}, 'notice', 'as a notice');
	like($row->{'text'} // '', qr/^On second look,.*tried again.*worked/s,
		'and says the second try worked');

	# A second miss says so plainly after the retry, never claims success.
	$volume = 10;
	@bubbles = ();
	no warnings 'redefine';
	my $orig_vol_write = \&main::Manager::action_45412;
	*main::Manager::action_45412 = sub {
		my ($ctl) = @_;
		$ctl->render(json => { ok => 1, volume => 10 });
	};
	my $still = Manager::app_verify_followup_run($payload);
	*main::Manager::action_45412 = $orig_vol_write;
	ok(!$still, 'a retry that still misses returns false');
	is(scalar @bubbles, 1, 'and still writes one follow-up');
	my $row2 = eval { Mojo::JSON::decode_json($bubbles[0]->{'value'} // '') };
	like($row2->{'text'} // '', qr/^On second look,.*didn.t happen.*still didn.t/s,
		'and says it still did not happen');

	# A newer command supersedes the wait: nothing is tried or said.
	$volume = 10; @bubbles = (); $serial = 'tok-2';
	my $late = Manager::app_verify_followup_run({ %$payload, delay => 0 });
	ok(!$late, 'a superseded follow-up does nothing');
	is($volume, 10, 'it does not retry against the newer command');
	is(scalar @bubbles, 0, 'and writes no bubble over the newer one');
	$serial = 'tok-1';

	# Scheduling is a forked job, never an inline sleep in the request.
	my @jobs;
	local *subs::subprocessor = sub {
		my ($code, $opts) = @_;
		push @jobs, ($opts->{'name'} // '');
		return 1;
	};
	$volume = 25;
	my $sched = Manager::app_action_execute($c,
		{ action => 'app', app => 'sound', do => 'set_volume', params => { volume => '40' }, confirmed => 1 },
		{ %$fast, guide => 1 });
	ok($sched->{'ok'}, 'a guide write still runs');
	is_deeply(\@jobs, [ 'guide verify look' ], 'and its second look is queued as its own job');
	@jobs = ();
	$volume = 25;
	Manager::app_action_execute($c,
		{ action => 'app', app => 'sound', do => 'set_volume', params => { volume => '40' }, confirmed => 1 },
		{ %$fast });
	is(scalar @jobs, 0, 'a non-guide write queues no follow-up');
}

# ---------------------------------------------------- the command serial
{
	require File::Temp;
	my $tmp = File::Temp::tempdir(CLEANUP => 1);
	local *Manager::_guide_command_serial_path = sub { return "$tmp/serial.json" };
	local *subs::rightNow = sub { return 1766000000000 };
	my $t1 = Manager::guide_command_mark('turn:a');
	is(Manager::_guide_command_serial_read(), $t1, 'the mark is readable as the current serial');
	is(Manager::guide_command_mark('turn:a'), $t1, 'the same turn key keeps its token across steps');
	my $t2 = Manager::guide_command_mark('turn:b');
	isnt($t2, $t1, 'a new turn mints a different token');
	is(Manager::_guide_command_serial_changed($t1), 1, 'the old token is seen as superseded');
	is(Manager::_guide_command_serial_changed($t2), 0, 'the current token is unchanged');
	my $t3 = Manager::guide_command_mark('turn:c', 5000);
	is(Manager::guide_command_mark('turn:c', 5000), $t3, 'a keyed mark within its grace keeps the token');
	isnt(Manager::guide_command_mark('turn:c', -1), $t3, 'a keyed mark past its grace mints a new token');
	is(Manager::_guide_command_serial_changed(''), 0, 'an empty token is never treated as superseded');
}
{
	my $jobs = read_file('perl/jobs.pl');
	like($jobs, qr/sub job_guide_verify_look\b/, 'the second look has a named job for a no-fork box');
	like($jobs, qr/'guide verify look' => \\&job_guide_verify_look/, 'and is registered in the job table');
}

done_testing();
