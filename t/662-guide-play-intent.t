# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part28.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl docs/guide-learning.md
# covers:    A bare "play music" (music, the music, some music, something,
#            anything, stuff, it, that, this, more, a thing) names no media: it is
#            a resume through the Music app's own transport, never a library
#            search for the word. The server executor reads the player state,
#            resumes a paused track through music_transport_local, polls the state
#            up to four times at 0.25 s, and answers Already playing / Resumed /
#            nothing loaded. A named track, artist, album, show or episode still
#            reaches help_music_file. The voice/remote executor shares the guard.
#            The play_music tool description and the controller prompt name the
#            exact transport form and say play_music is only for named media.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require JawnOS::Domain::Loader;

subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings
);

package FakePlayController;
sub new { return bless {}, shift }

package main;

# ---- fixtures ---------------------------------------------------------------
# The transport state is the player's own cache. The mock transport flips it to
# playing unless a case wants a resume that never proves itself.
my %state;
my $resume_works = 1;
my (@transport, @searches, @console);

local *Manager::music_transport_state = sub { return { %state } };
local *Manager::music_transport_local = sub {
	my ($action, $opts) = @_;
	push @transport, $action;
	$state{'playing'} = 1 if $resume_works && ($action // '') eq 'play';
	return 1;
};
local *Manager::help_music_file = sub {
	my ($c, $q, $shuffle, $add) = @_;
	push @searches, { query => $q, shuffle => $shuffle, add => $add };
	return {
		found => 1, kind => 'track', title => 'Test Song',
		file => '/music/test/song.mp3', files => [ '/music/test/song.mp3' ],
		start => '/music/test/song.mp3', same_order => 1,
	};
};
# The named-machine half lives in Part28; this test loads Part29 alone and
# exercises the local play path, so the shared helper has no machine to handle.
local *Manager::guide_play_music_machine = sub { return undef };
local *Manager::guide_play_music_machine_result = sub { return undef };
local *Websocket::console_command = sub {
	my ($cmd, @args) = @_;
	push @console, [ $cmd, @args ];
	return { cmd => $cmd, args => \@args };
};
local *Websocket::send = sub { return 1 };

sub play {
	my ($args) = @_;
	return Manager::guide_verb_execute(FakePlayController->new,
		{ action => 'play_music', %{ $args || {} } });
}

sub reset_calls { @transport = (); @searches = (); @console = (); $resume_works = 1 }

# ---- a paused player resumes through the transport --------------------------
{
	reset_calls();
	%state = (playing => 0, file => '/music/test/song.mp3', title => 'Test Song');
	my $out = play({ query => 'music' });
	is($out, 'Resumed Test Song.', 'a bare play resumes the loaded track and names it');
	is_deeply(\@transport, [ 'play' ], 'it asked the Music transport to play once');
	is(scalar @searches, 0, 'it did not search the library');
	is(scalar @console, 0, 'and sent no library play to the browser');
}

# ---- a track already playing is named, not started again -------------------
{
	reset_calls();
	%state = (playing => 1, file => '/music/test/song.mp3', title => 'Test Song');
	my $out = play({ query => 'the music' });
	is($out, 'Already playing Test Song.', 'an already-playing track is named');
	is(scalar @transport, 0, 'and the transport is not asked again');
	is(scalar @searches, 0, 'and nothing is searched');
}

# ---- nothing loaded asks what to play --------------------------------------
{
	reset_calls();
	%state = (playing => 0, file => '', title => '');
	my $out = play({ query => 'something' });
	is($out, 'There is nothing loaded to resume. What should I play?',
		'an empty player asks what to play');
	is(scalar @transport, 0, 'and nothing is sent to the transport');
	is(scalar @searches, 0, 'and nothing is searched');
}

# ---- a resume that never proves playing is reported honestly ---------------
{
	reset_calls();
	%state = (playing => 0, file => '/music/test/song.mp3', title => 'Test Song');
	$resume_works = 0;
	my $out = play({ query => 'more' });
	is($out, 'I asked the player to resume, but it is still paused.',
		'a resume that does not prove playing is reported honestly');
	is_deeply(\@transport, [ 'play' ], 'the transport was asked once');
	is(scalar @searches, 0, 'and the library was not searched');
}

# ---- every generic word takes the resume path ------------------------------
for my $word ('music', 'the music', 'some music', 'something', 'anything',
	'stuff', 'it', 'that', 'this', 'more', 'a thing', 'MUSIC') {
	reset_calls();
	%state = (playing => 1, file => '/music/test/song.mp3', title => 'Test Song');
	my $out = play({ query => $word });
	is($out, 'Already playing Test Song.', qq{"$word" is a bare play});
	is(scalar @searches, 0, qq{"$word" does not search the library});
}

# ---- a named query still searches and plays ---------------------------------
{
	reset_calls();
	%state = (playing => 0, file => '', title => '');
	my $out = play({ query => 'test song', shuffle => 1 });
	is($out, 'now playing Test Song', 'a named query still answers with the match');
	is(scalar @searches, 1, 'and it searched the library once');
	is($searches[0]{'query'}, 'test song', 'with the person\'s words');
	is($searches[0]{'shuffle'}, 1, 'and the shuffle flag');
	is(scalar @transport, 0, 'and it did not touch the transport');
	is(scalar @console, 1, 'and it sent the named play to the browser');
	is($console[0][0], 'musicPlayTrack', 'as a named track play');
}

# ---- the voice/remote executor shares the guard ----------------------------
{
	my $part28 = read_file('lib/JawnOS/Manager/Part28.pm');
	like($part28,
		qr/if \(\$q =~ \/\^\(\?:the music\|some music\|a thing\|music\|something\|anything\|stuff\|it\|that\|this\|more\)\$\//,
		'the remote/voice play_music branch detects the same generic words');
	like($part28, qr/return &_guide_primitive_execute\(\$c, 'play_music'/,
		'and hands a bare play to the shared executor');
}

# ---- the tool description says only named media ----------------------------
my ($tool) = grep { ($_->{'name'} // '') eq 'play_music' } @gb::guide_tools;
ok($tool, 'play_music is a declared guide tool');
like($tool->{'desc'} // '', qr/only for a named thing/i,
	'the tool says it is only for named media');
like($tool->{'desc'} // '',
	qr/\{"action":"app","app":"music","do":"transport","params":\{"action":"play"\}\}/,
	'the tool carries the exact transport form');
like($tool->{'desc'} // '', qr/ask what to play/i,
	'and asks what to play when nothing is named or loaded');
like($tool->{'desc'} // '', qr/bare "pause" or "stop"/i,
	'and says a bare pause or stop is the transport');

my $generated = read_file('perl/gb/guide_tools_generated.pl');
like($generated, qr/"do":"transport"/,
	'the generated tool module carries the transport form too');

# ---- the controller prompt makes the same distinction ----------------------
my $prompt = eval { help::actions_prompt(undef, 0, '') } // '';
like($prompt,
	qr/\{"action":"app","app":"music","do":"transport","params":\{"action":"play"\}\}/,
	'the controller prompt carries the exact transport form');
like($prompt, qr/play_music only for a named track/i,
	'and says play_music is only for a named track');
like($prompt, qr/never \{"do":"pause"\}/,
	'and names the wrong do the model kept trying');

# ---- the learning doc records the behaviour --------------------------------
my $doc = read_file('docs/guide-learning.md');
like($doc, qr/bare play is a transport step/i,
	'the learning doc says a bare play is a transport step');
like($doc, qr/`play_music` is only for a named track/,
	'and that play_music is only a named-media search');

done_testing();
