# tests-for: lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js perl/gb/03_engines_and_tools.pl perl/help/topics_apps.pl
# covers:    "Play the next episode of <show>." The fast resolver reads the
#           remembered queue and the current track from the player cache the
#           browser writes (file, with key trusted only when it matches a queue
#           file); a caller-supplied now_playing still wins for tests. It returns
#           the next track and the ordered remainder as play, and declines at the
#           queue end, for a current track not in the queue, and when no player
#           is known. Natural phrasings reach it, the brain sends musicToggle
#           before speaking, the Guide window returns play and its associate
#           starts it, the typed Guide declares the media tool, and the Music
#           topic names the spoken phrase.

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
use File::Slurp qw(read_file);
use Mojolicious;
use Mojo::Transaction::HTTP;

require 'JawnOS/Domain/MediaVoice.pm';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/Ai.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }
{ package TestLog; sub info { } sub warn { } sub error { } }

# The count path is never the subject here, but voice_media_answer tries it
# first; an empty record set keeps it quiet without a database.
local *subs::db_query = sub { return bless { rows => [] }, 'FakeQuery' };
local *subs::format_name = sub { join ' ', map { ucfirst } split /_+/, ($_[0] // '') };

sub answer { return &subs::voice_media_answer($_[0], $_[1] || {}) }

my $queue = [
	'/tv/the test show/1.mp4',
	'/tv/the test show/2.mp4',
	'/tv/the test show/3.mp4',
];
# A queue with another show between two episodes, to prove the scope filter.
my $mixed = [
	'/tv/the test show/1.mp4',
	'/tv/other show/1.mp4',
	'/tv/the test show/2.mp4',
	'/tv/the test show/3.mp4',
];

# ------------------------------------------------------------ stored player
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/1.mp4', key => '' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};

	my $r = answer('play the next episode');
	ok($r && $r->{'handled'}, 'the stored player names the current track');
	is($r->{'mode'}, 'next', 'the answer names the next mode');
	is($r->{'track'}, '/tv/the test show/2.mp4', 'the next file in the whole queue is chosen');
	is_deeply($r->{'play'}, [ '/tv/the test show/2.mp4', '/tv/the test show/3.mp4' ],
		'the ordered remainder starts at the next one');
	like($r->{'speech'}, qr/^Playing the next episode: 2\.$/, 'the speech names the next episode');
}

# ------------------------------------------------------------ explicit meta
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/1.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};

	my $r = answer('play the next episode', { now_playing => '/tv/the test show/1.mp4' });
	is($r->{'track'}, '/tv/the test show/2.mp4', 'the explicit now_playing wins over the stored player');

	$r = answer('play the next episode', { now_playing => { file => '/tv/the test show/2.mp4' } });
	is($r->{'track'}, '/tv/the test show/3.mp4', 'a hash now_playing carries its own file');
}

# ------------------------------------------------------------ show scope
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $mixed } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/1.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};

	my $r = answer('next episode of the test show');
	ok($r && $r->{'handled'}, 'a named show answers from the same player');
	is($r->{'track'}, '/tv/the test show/2.mp4', 'the next show episode skips the other show');
	is_deeply($r->{'play'}, [ '/tv/the test show/2.mp4', '/tv/the test show/3.mp4' ],
		'the remainder is scoped to the show');
	like($r->{'speech'}, qr/^Playing the next episode of Test Show: 2\.$/, 'the speech names the show');
}

# ------------------------------------------------------------ the key fallback
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { key => '/tv/the test show/2.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};
	my $r = answer('play the next episode');
	is($r->{'track'}, '/tv/the test show/3.mp4', 'a key that matches a queue file names the current track');

	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { key => 'not-a-queue-file' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};
	ok(!defined answer('play the next episode'), 'a key that matches nothing in the queue declines');
}

# ------------------------------------------------------------ the declines
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/3.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};
	ok(!defined answer('play the next episode'), 'the end of the queue declines');

	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/a different show/1.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};
	ok(!defined answer('play the next episode'), 'a current track not in the queue declines');

	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return undef;
	};
	ok(!defined answer('play the next episode'), 'an unknown player declines rather than guessing');
	ok(!defined answer('how many photos do i have'), 'a non-media question is still not media');
}

# ------------------------------------------------------------ natural phrasings
{
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/1.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};
	foreach my $text ( 'play the next episode', 'next episode of the test show', "what's after this episode" ) {
		my $r = answer($text);
		ok($r && $r->{'handled'}, '"' . $text . '" answers');
		is($r->{'track'}, '/tv/the test show/2.mp4', '"' . $text . '" picks the next episode');
	}
}

# ------------------------------------------------------------ the brain hook
{
	&subs::preload('voice_brain');
	my @events;
	my @sent;
	my @said;
	local $subs::log = bless {}, 'TestLog';
	local *subs::voice_funnel_enabled = sub { return 1 };
	local *subs::voice_funnel_fast = sub {
		return {
			handled => 1, kind => 'media', mode => 'next',
			speech => 'Playing the next episode of Test Show: 2.',
			play => [ '/tv/the test show/2.mp4', '/tv/the test show/3.mp4' ],
		};
	};
	local *Websocket::send = sub { push @events, 'send'; push @sent, [ @_ ]; return 1; };
	local *Websocket::console_command = sub { return { cmd => $_[0], args => [ @_[ 1 .. $#_ ] ] } };
	local *subs::watch_reply = sub { push @events, 'speak'; push @said, $_[1]; return 1 };
	# The reply also keeps "read that again" and draws a card; neither is the
	# subject here, and the card would send its own console frame.
	local *subs::voice_last_reply_store = sub { return 1 };
	local *subs::voice_card_show = sub { return 1 };

	my $out = &subs::voice_brain('play the next episode of the test show',
		{ chip_id => 'watch-test', ts => 0 });
	ok($out && $out->{'action'} eq 'funnel', 'the fast answer claims the turn');
	is_deeply(\@events, [ 'send', 'speak' ], 'the play is sent before the reply is spoken');
	is($sent[0][0], 'server', 'the console command goes to the server tab');
	is($sent[0][1]{'console'}{'cmd'}, 'musicToggle', 'the command is musicToggle');
	is_deeply($sent[0][1]{'console'}{'args'}, [ [ '/tv/the test show/2.mp4', '/tv/the test show/3.mp4' ], 1 ],
		'the ordered remainder and same_order ride along');
	is($said[0], 'Playing the next episode of Test Show: 2.', 'the speech is unchanged');

	# A fast answer with no play list sends nothing.
	@events = @sent = @said = ();
	local *subs::voice_funnel_fast = sub {
		return { handled => 1, kind => 'weather', speech => 'It is cold.' };
	};
	&subs::voice_brain("what's the weather", { chip_id => 'watch-test', ts => 0 });
	is(scalar @sent, 0, 'a plain fast answer sends no console command');
	is_deeply(\@events, [ 'speak' ], 'and only speaks');
}

# ------------------------------------------------------------ the route and screen
{
	require './perl/gb/03_engines_and_tools.pl';
	require './perl/help.pl';
	require 'JawnOS/Routes.pm';
	require 'JawnOS/Controller/manager_help.pm';

	local *Manager::media_unlock_device = sub { return 'device123' };
	local *subs::cache_get = sub {
		my ($p) = @_;
		return { files => $queue } if ($p->{'context'} // '') eq 'queue';
		return { file => '/tv/the test show/1.mp4' } if ($p->{'context'} // '') eq 'player';
		return undef;
	};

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

	my $c = $controller->('/manager/help/media');
	$c->req->url->query({ mode => 'next', query => 'the test show' });
	&main::Manager::action_37712($c);
	my $r = $c->res->json;
	ok($r && $r->{'ok'}, 'the next-episode route answers');
	is($r->{'track'}, '/tv/the test show/2.mp4', 'the route names the next track');
	is_deeply($r->{'play'}, [ '/tv/the test show/2.mp4', '/tv/the test show/3.mp4' ],
		'the route returns the ordered remainder');

	my $js = read_file('public/js/manager/help.js');
	my $media_at = index($js, "\$.get('/manager/help/media'");
	my $media_block = $media_at >= 0 ? substr($js, $media_at, 1000) : '';
	ok(length $media_block, 'the associate has a media branch');
	like($media_block, qr/musicToggle\(r\.play, 1\)/,
		'the media branch starts the play remainder with musicToggle');

	my ($tool) = grep { ($_->{'name'} // '') eq 'media' } @gb::guide_tools;
	ok($tool, 'the typed Guide declares the media tool');
	ok($tool && $tool->{'args'}{'mode'}, 'the media tool takes a mode');
	ok($tool && $tool->{'args'}{'query'}, 'and a query');
	like(($tool->{'desc'} // ''), qr/declines rather than guessing/, 'and tells the model to decline');
	ok(help::live_verb_names()->{'media'}, 'the Guide vocabulary carries media');

	my $topics = read_file('perl/help/topics_apps.pl');
	like($topics, qr/Play the next episode/, 'the Music topic names the spoken phrase');
}

# ------------------------------------------------------------ last and first
{
	my $season = [
			'/tv/the test show/season 1/1.mp4',
			'/tv/the test show/season 1/2.mp4',
			'/tv/the test show/season 2/1.mp4',
			'/tv/the test show/season 2/2.mp4',
	];
	local *subs::cache_get = sub {
			my ($p) = @_;
			return { files => $queue } if ($p->{'context'} // '') eq 'queue';
			return undef;
	};

	my $r = &subs::_media_last_answer('play the last episode', {});
	ok($r && $r->{'handled'}, 'the last episode answers without a current track');
	is($r->{'track'}, '/tv/the test show/3.mp4', 'the last episode is the end of the run');
	is_deeply($r->{'play'}, [ '/tv/the test show/3.mp4' ], 'the last episode plays only itself');
	like($r->{'speech'}, qr/^Playing the last episode: 3\.$/, 'the speech names the last episode');

	$r = &subs::_media_first_answer('play the first episode of the test show', {});
	ok($r && $r->{'handled'}, 'the first episode answers');
	is($r->{'track'}, '/tv/the test show/1.mp4', 'the first episode is the head of the run');
	is_deeply($r->{'play'}, $queue, 'the first episode plays the run from the start');
	like($r->{'speech'}, qr/^Playing the first episode of Test Show: 1\.$/, 'the speech names the show');

	# A season scopes the run; both picks stay inside it.
	local *subs::cache_get = sub {
			my ($p) = @_;
			return { files => $season } if ($p->{'context'} // '') eq 'queue';
			return undef;
	};
	$r = &subs::_media_first_answer('play the first episode of season 2 of the test show', {});
	is($r->{'track'}, '/tv/the test show/season 2/1.mp4', 'first stays inside the named season');
	$r = &subs::_media_last_answer('play the last episode of season 2 of the test show', {});
	is($r->{'track'}, '/tv/the test show/season 2/2.mp4', 'last stays inside the named season');
	$r = &subs::_media_last_answer('season 2 of the test show', {});
	is($r->{'track'}, '/tv/the test show/season 2/2.mp4', 'a bare show and season name the last episode');

	# The natural phrasings reach the same picks through the resolver.
	local *subs::cache_get = sub {
			my ($p) = @_;
			return { files => $queue } if ($p->{'context'} // '') eq 'queue';
			return undef;
	};
	$r = answer('play the last episode');
	is($r->{'mode'}, 'last', 'the resolver claims "the last episode"');
	$r = answer('start from the first episode of the test show');
	is($r->{'mode'}, 'first', 'the resolver claims the first episode');

	# A scope that matches no file declines rather than guessing.
	ok(!defined &subs::_media_last_answer('play the last episode of a show we do not have', {}),
			'an unmatched show declines for last');
	ok(!defined &subs::_media_first_answer('play the first episode of a show we do not have', {}),
			'an unmatched show declines for first');
}

done_testing();
