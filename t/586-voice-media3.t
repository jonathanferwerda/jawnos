#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/Loader.pm perl/gb/13_voice_actions_media.pl lib/JawnOS/Routes/manager_gallery.pm lib/JawnOS/Controller/manager_gallery.pm lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/voice_music_extra.pm lib/JawnOS/Controller/voice_music_extra.pm perl/help/topics_apps.pl
# covers:    Wave 3's media rows 161, 163, 164, 167, 168, 169, 173, 174, 181 and
#           183. Every row accepts several natural phrasings, resolves through
#           the Guide's own app-action bridge (a read answers now, a write is
#           staged for a yes), and returns undef when the words are ambiguous or
#           the house holds no player, queue or last song. The rows are checked
#           against the declared actions, the routes the server dispatches and
#           the Music/Gallery/Studio help topics. A room resolves to exactly one
#           output, and two matches decline rather than guess.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;

require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require 'JawnOS/Domain/MediaVoice.pm';
require 'JawnOS/Routes.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }
{ package FakeController; }

# ---- shared stubs ----------------------------------------------------------
local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
local *subs::format_name = sub {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name =~ s/_/ /g;
	return join ' ', map { ucfirst } split / /, $name;
};
local *subs::controller_builder = sub { return bless {}, 'FakeController' };
local *subs::cache_get = sub { return undef };
local *subs::sound_status = sub { return { backend => 'pipewire' } };

# ---- the action bridge -----------------------------------------------------
# The resolver calls the same bridge the Guide does. The stub records the action
# and answers with whatever the current test set for that app/do.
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
sub answer { return &subs::voice_media_answer($_[0], $_[1] || { chip_id => 'watch-a' }) }

sub expect {
	my ($label, $phrases, $mode, $speech_re) = @_;
	foreach my $text ( @{$phrases} ) {
		@calls = ();
		my $r = answer($text);
		ok($r && $r->{'handled'}, $label . ' answers: "' . $text . '"');
		is($r->{'mode'}, $mode, $label . ' names its mode: "' . $text . '"');
		like($r->{'speech'} // '', $speech_re, $label . ' speech: "' . $text . '"') if defined $speech_re;
		ok($calls[-1] && $calls[-1]->{'opts'}->{'voice'}, $label . ' goes through the voice bridge');
	}
}

# ============================================================ 161 now playing
{
	$reply_for{'music/now_playing'} = {
		ok => 1, app => 'music', do => 'now_playing',
		speech => 'Playing Morning Light.',
		data => { file => '/music/morning.mp3', title => 'Morning Light', playing => 1 },
	};
	expect('now playing',
		[ "What's playing right now?", 'What song is this?', 'What are we listening to?' ],
		'now_playing', qr/Morning Light/);
	is(last_call()->{'action'}->{'app'}, 'music', 'now playing asks Music');
	is(last_call()->{'action'}->{'do'}, 'now_playing', 'the now_playing action is used');

	# No player: the action answers, but no file or title means the house holds
	# nothing to name, so the Guide keeps the turn.
	$reply_for{'music/now_playing'} = {
		ok => 1, speech => 'Nothing is playing right now.', data => { file => '', title => '' },
	};
	@calls = ();
	ok(!answer("What's playing right now?"), 'now playing declines with no player');
}

# ============================================================ 163 subtitles
{
	$reply_for{'music/subtitles'} = {
		ok => 0, confirm => 1, staged => 'sub-1',
		speech => 'I can change the subtitles. Say yes to confirm.',
	};
	expect('subtitles',
		[ 'Turn on the subtitles.', 'Put the captions on.', 'Show subtitles.' ],
		'subtitles', qr/Say yes to confirm/);
	is(last_call()->{'action'}->{'do'}, 'subtitles', 'the subtitles action is used');
	is(last_call()->{'action'}->{'params'}->{'setting'}, 'subtitles', 'the subtitles setting is written');
	is(last_call()->{'action'}->{'params'}->{'value'}, 'showing', 'the subtitles show');
	ok(last_call()->{'opts'}->{'voice'}, 'the write is staged for a yes');

	answer('Turn off the subtitles.');
	is(last_call()->{'action'}->{'params'}->{'value'}, 'hidden', 'a turn-off hides the cue');

	@calls = ();
	ok(!answer('Are the subtitles on?'), 'a question about subtitles is left to the Guide');
	is(scalar @calls, 0, 'a question never reaches the write');
}

# ============================================================ 164 normalize
{
	$reply_for{'music/normalize'} = {
		ok => 0, confirm => 1, staged => 'norm-1',
		speech => 'I can change the volume normalization. Say yes to confirm.',
	};
	expect('normalize',
		[ 'Even out the loud and quiet songs.', 'Normalise the volume.', 'Make the quiet songs louder.' ],
		'normalize', qr/Say yes to confirm/);
	is(last_call()->{'action'}->{'do'}, 'normalize', 'the normalize action is used');
	is(last_call()->{'action'}->{'params'}->{'setting'}, 'normalize', 'the normalize setting is written');
	is(last_call()->{'action'}->{'params'}->{'value'}, 'mild', 'normalization goes to mild');

	@calls = ();
	ok(!answer('Is the volume normalization on?'), 'a question about normalization is left to the Guide');
	is(scalar @calls, 0, 'a question never reaches the write');
}

# ============================================================ 167 queue next
{
	$reply_for{'music/queue_next'} = {
		ok => 1, app => 'music', do => 'queue_next',
		speech => 'Next in the queue is Two by The Test Band.',
		data => {
			file => '/music/one.mp3', total => 2,
			songs => [
				{ file => '/music/one.mp3', title => 'One', artist => 'The Test Band', current => 1 },
				{ file => '/music/two.mp3', title => 'Two', artist => 'The Test Band', current => 0 },
			],
		},
	};
	expect('queue next',
		[ q{What's next in the queue?}, q{What's after this?}, q{What's coming up?} ],
		'queue_next', qr/Two/);
	is(last_call()->{'action'}->{'do'}, 'queue_next', 'the queue_next action is used');

	# No queue: nothing to name, so the Guide keeps the turn.
	$reply_for{'music/queue_next'} = {
		ok => 1, speech => 'There is nothing queued.',
		data => { file => '', total => 0, songs => [] },
	};
	@calls = ();
	ok(!answer(q{What's next in the queue?}), 'the queue read declines with no queue');
}

# ============================================================ 168 fullscreen
{
	$reply_for{'music/fullscreen'} = {
		ok => 0, confirm => 1, staged => 'fs-1',
		speech => 'I can change the picture to fullscreen. Say yes to confirm.',
	};
	expect('fullscreen',
		[ 'Go fullscreen.', 'Full screen.', 'Make the video fill the screen.',
		  'HR. Put video in full screen.', 'here John put video in full screen' ],
		'fullscreen', qr/Say yes to confirm/);
	is(last_call()->{'action'}->{'params'}->{'value'}, '1', 'fullscreen goes on');

	answer('Exit fullscreen.');
	is(last_call()->{'action'}->{'params'}->{'value'}, '0', 'leaving fullscreen sends 0');

	@calls = ();
	ok(!answer('Is it fullscreen?'), 'a question about the picture is left to the Guide');
	is(scalar @calls, 0, 'a question never reaches the write');
}

# ============================================================ 169 the room
{
	my @outputs = (
		{ key => 'me', label => 'This machine (internal speaker)', state => 'on', on => 1 },
		{ key => 'srv', label => 'Server', state => 'off', on => 0 },
		{ key => 'kitchen.local', label => 'Kitchen', state => 'off', on => 0 },
		{ key => 'deck.local', label => 'Deck', state => 'off', on => 0 },
	);
	$reply_for{'music/outputs'} = {
		ok => 1, speech => 'The music can play through four outputs.',
		data => { ok => 1, current => 'me', outputs => [ @outputs ] },
	};
	$reply_for{'music/output'} = {
		ok => 0, confirm => 1, staged => 'out-1',
		speech => 'I can send the music to that speaker. Say yes to confirm.',
	};
	my %place = (
		q{Play the music through the kitchen's speakers.} => 'kitchen.local',
		'Send the music to the deck.' => 'deck.local',
		'Use the kitchen speaker.' => 'kitchen.local',
	);
	foreach my $text ( sort keys %place ) {
		@calls = ();
		my $r = answer($text);
		ok($r && $r->{'handled'}, 'the room is named: "' . $text . '"');
		is($r->{'mode'}, 'output', 'the output mode is named');
		is(last_call()->{'action'}->{'app'}, 'music', 'Music owns the output');
		is(last_call()->{'action'}->{'do'}, 'output', 'the output action is used');
		is(last_call()->{'action'}->{'params'}->{'output'}, $place{$text},
			'the room resolves to its one output: "' . $text . '"');
	}

	# A misspelled room still names its one output.
	@calls = ();
	my $typo = answer('Play the music through the kitchin speakers.');
	ok($typo && $typo->{'handled'}, 'a misspelled room name is still handled');
	is(last_call()->{'action'}->{'params'}->{'output'}, $outputs[2]{'key'},
		'the one near room resolves for a spoken typo');

	# A room the house does not list is not guessed at.
	@calls = ();
	ok(!answer('Play the music through the garden speakers.'), 'an unknown room declines');
	ok(!(grep { ($_->{'action'}->{'do'} // '') eq 'output' } @calls),
		'an unknown room never reaches the write');

	# Two outputs carrying the same word are ambiguous.
	$reply_for{'music/outputs'} = {
		ok => 1, speech => 'The music can play through three outputs.',
		data => { ok => 1, current => 'me', outputs => [
			{ key => 'me', label => 'This machine (internal speaker)', state => 'on', on => 1 },
			{ key => 'kitchen.local', label => 'Kitchen', state => 'off', on => 0 },
			{ key => 'kitchen-up.local', label => 'Kitchen Upstairs', state => 'off', on => 0 },
		] },
	};
	@calls = ();
	ok(!answer('Play the music through the kitchen speakers.'), 'two matching rooms decline');
	ok(!(grep { ($_->{'action'}->{'do'} // '') eq 'output' } @calls),
		'an ambiguous room never reaches the write');
}

# ============================================================ 173 gallery order
{
	$reply_for{'gallery/sort'} = {
		ok => 1, speech => 'The gallery shows the oldest photos first.', data => { sort => 'asc' },
	};
	expect('gallery sort',
		[ 'Show my oldest photos first.', 'Oldest first.', 'Sort the gallery oldest to newest.' ],
		'gallery_sort', qr/oldest photos first/);
	is(last_call()->{'action'}->{'app'}, 'gallery', 'Gallery owns the order');
	is(last_call()->{'action'}->{'params'}->{'sort'}, 'asc', 'oldest first is asc');

	answer('Show my newest photos first.');
	is(last_call()->{'action'}->{'params'}->{'sort'}, 'desc', 'newest first is desc');

	@calls = ();
	ok(!answer('Are my photos oldest first?'), 'a question about the order is left to the Guide');
	is(scalar @calls, 0, 'a question never reaches the write');
}

# ============================================================ 174 archive
{
	$reply_for{'gallery/archive'} = {
		ok => 1, speech => 'The gallery looks on the archive drive too.', data => { archive => 'on' },
	};
	expect('gallery archive',
		[ 'Look for old photos on the archive drive.', 'Include the archives.', 'Check the archive drive too.' ],
		'gallery_archive', qr/archive drive/);
	is(last_call()->{'action'}->{'app'}, 'gallery', 'Gallery owns the archive switch');
	is(last_call()->{'action'}->{'params'}->{'status'}, 'on', 'the archive drive is included');

	answer('Leave the archives out.');
	is(last_call()->{'action'}->{'params'}->{'status'}, 'off', 'excluding the archive sends off');

	@calls = ();
	ok(!answer('Are the archives on?'), 'a question about the archive is left to the Guide');
	is(scalar @calls, 0, 'a question never reaches the write');
}

# ============================================================ 181 last song
{
	$reply_for{'studio/last_song'} = {
		ok => 1, app => 'studio', do => 'last_song',
		speech => 'Your last song is Night Drive.',
		data => { uuid => 'song-1', app => 'night_drive', name => 'Night Drive' },
	};
	expect('last song',
		[ 'Load my last song.', 'Open the song I was working on.', 'Bring back my last song.' ],
		'studio_last_song', qr/Night Drive/);
	is(last_call()->{'action'}->{'app'}, 'studio', 'Studio owns the last song');
	is(last_call()->{'action'}->{'do'}, 'last_song', 'the last_song action is used');

	# No saved song: nothing to load, so the Guide keeps the turn.
	$reply_for{'studio/last_song'} = { ok => 0, error => 'There is no last song yet.' };
	@calls = ();
	ok(!answer('Load my last song.'), 'the last song read declines with no saved song');
}

# ============================================================ 183 latency
{
	$reply_for{'studio/latency'} = {
		ok => 0, confirm => 1, staged => 'lat-1',
		speech => 'I can measure the studio latency. Say yes to confirm.',
	};
	expect('latency',
		[ 'Measure the studio latency.', 'How much delay is there?', 'Check the round trip.' ],
		'latency', qr/Say yes to confirm/);
	is(last_call()->{'action'}->{'app'}, 'studio', 'Studio owns the latency probe');
	is(last_call()->{'action'}->{'do'}, 'latency', 'the latency action is used');
	is(last_call()->{'action'}->{'params'}->{'backend'}, 'pipewire',
		'the machine name is the measured backend');

	answer('Measure the studio latency.', { chip_id => 'watch-a', latency_backend => 'alsa' });
	is(last_call()->{'action'}->{'params'}->{'backend'}, 'alsa', 'a named backend is measured');

	@calls = ();
	ok(!answer("What's the remote delay?"), 'a music sync question is not the studio latency');
	is(scalar @calls, 0, 'a music delay question never reaches the write');
}

# ============================================================ the registry
{
	my %want = (
		'music/now_playing' => [ 'read',  'get',  '/manager/music/transport_state' ],
		'music/subtitles'   => [ 'write', 'post', '/manager/music/remote_setting' ],
		'music/normalize'   => [ 'write', 'post', '/manager/music/remote_setting' ],
		'music/queue_next'  => [ 'read',  'get',  '/manager/music/remote_queue' ],
		'music/fullscreen'  => [ 'write', 'post', '/manager/music/fullscreen' ],
		'music/output'      => [ 'write', 'post', '/manager/music/remote_output' ],
		'music/outputs'     => [ 'read',  'get',  '/manager/music/remote_outputs' ],
		'gallery/sort'      => [ 'write', 'post', '/manager/gallery/voice_sort' ],
		'gallery/archive'   => [ 'write', 'post', '/manager/gallery/voice_archive' ],
		'studio/last_song'  => [ 'read',  'get',  '/manager/studio/last_song' ],
		'studio/latency'    => [ 'write', 'post', '/manager/studio/latency' ],
	);
	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();
	foreach my $key ( sort keys %want ) {
		my ($app, $do) = split m{/}, $key;
		my $a = help::app_action_find($app, $do);
		ok($a, "$key is declared") or next;
		my ($kind, $method, $path) = @{ $want{$key} };
		is($a->{'kind'}, $kind, "$key is a $kind");
		is(lc($a->{'method'} // ''), $method, "$key uses $method");
		is($a->{'route'}, $path, "$key names $path");
		ok($route{ $method . ' ' . $path }, "$key names a route the server dispatches");
		ok($topic_app{$app}, "$key names an app with a help topic");
		ok(ref $a->{'speech'} eq 'CODE', "$key can speak its result");
		ok(length($a->{'confirm'} // ''), "$key confirms its write") if $kind eq 'write';
		my $said = eval { $a->{'speech'}->({ ok => 1 }, {}) };
		ok(defined $said && length $said, "$key speaks a sentence from an answer");
	}

	# The two gallery voice routes exist beside their page routes, and the
	# studio's last-song read is registered.
	ok($route{'post /manager/gallery/voice_sort'}, 'the gallery voice_sort route exists');
	ok($route{'post /manager/gallery/voice_archive'}, 'the gallery voice_archive route exists');
	ok($route{'get /manager/studio/last_song'}, 'the studio last_song read exists');
	ok($route{'get /manager/music/remote_outputs'}, 'the Music output list route exists');

	# Both gallery writes are the same settings their page routes set.
	my $gallery = do { local (@ARGV, $/) = ('lib/JawnOS/Controller/manager_gallery.pm'); <> };
	like($gallery, qr/sub action_28082\b.*?setting\s*=>\s*'sort'.*?render\(json/s,
		'the voice_sort action writes the gallery sort setting and answers JSON');
	like($gallery, qr/sub action_28083\b.*?setting\s*=>\s*'archive'.*?render\(json/s,
		'the voice_archive action writes the gallery archive setting and answers JSON');
	my $studio = do { local (@ARGV, $/) = ('lib/JawnOS/Controller/manager_misc9.pm'); <> };
	like($studio, qr/sub action_28547\b.*?setting\s*=>\s*'last_song'.*?render\(json/s,
		'the last_song read answers JSON from the studio setting');
}

# ============================================================ the help topics
{
	my $music = join ' ', @{ help::get('music')->{'body'} || [] };
	like($music, qr/what is playing right now/i, 'the Music topic names the now-playing phrase');
	like($music, qr/what is next in the queue/i, 'the Music topic names the queue phrase');
	like($music, qr/turn on the subtitles/i, 'the Music topic names subtitles');
	like($music, qr/kitchen speakers/i, 'the Music topic names a room');
	my $gallery = join ' ', @{ help::get('gallery')->{'body'} || [] };
	like($gallery, qr/oldest photos first/i, 'the Gallery topic names the order phrase');
	like($gallery, qr/archive drive/i, 'the Gallery topic names the archive phrase');
	my $studio = join ' ', @{ help::get('studio')->{'body'} || [] };
	like($studio, qr/load my last song/i, 'the Studio topic names the last-song phrase');
	like($studio, qr/measure the studio latency/i, 'the Studio topic names the latency phrase');
}

done_testing();
