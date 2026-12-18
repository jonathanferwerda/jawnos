# tests-for: lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl
# covers:    A write is read back from the app's own state. The comparison
#           helper handles equals/not_equals/contains/exists and numbers vs
#           strings; the built-in map proves Music transport (play, resume,
#           pause, stop) and Sound volume; app_action_execute carries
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
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;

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

# ------------------------------------------------------------ the built-in map
my $map = \%Manager::APP_ACTION_VERIFY;
is($map->{'music'}{'transport'}{'_by'}, 'action', 'the transport spec is chosen by its action');
is($map->{'music'}{'transport'}{'play'}{'do'}, 'now_playing', 'play reads now_playing');
is($map->{'music'}{'transport'}{'play'}{'equals'}, 1, 'play expects playing 1');
is($map->{'music'}{'transport'}{'resume'}{'do'}, 'now_playing', 'resume reads now_playing');
is($map->{'music'}{'transport'}{'resume'}{'equals'}, 1, 'resume expects playing 1');
is($map->{'music'}{'transport'}{'resume'}{'miss'}, 'the player did not resume',
	'resume has its own miss, not play\'s');
is($map->{'music'}{'transport'}{'pause'}{'equals'}, 0, 'pause expects playing 0');
is($map->{'music'}{'transport'}{'stop'}{'equals'}, 0, 'stop expects playing 0');
is($map->{'sound'}{'set_volume'}{'do'}, 'volume', 'set_volume reads the volume');
is($map->{'sound'}{'set_volume'}{'field'}, 'volume', 'set_volume checks the volume field');
is($map->{'sound'}{'set_volume'}{'equals'}, '$volume', 'set_volume expects the supplied level');

# ------------------------------------------------------------ the executor
local *Manager::help_app_visible = sub { 1 };
local *Manager::media_unlock_device = sub { 'device123' };
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return 'off' if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};

my $playing = 1;
my $volume = 25;
my $read_fails = 0;
{
	no warnings 'redefine';
	*main::Manager::action_99710 = sub {
		my $c = shift;
		$c->render(json => { ok => 1, action => ($c->param('action') // '') });
	};
	*main::Manager::action_99740 = sub {
		my $c = shift;
		return $c->render(text => 'not a state') if $read_fails;
		$c->render(json => { ok => 1, playing => $playing });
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

done_testing();
