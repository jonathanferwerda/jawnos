# tests-for: perl/Music/04_music_websockets.pl public/js/manager/studio/21_video_engine.js templates/studio/markup.html.ep docs/video-engine.md
# covers:    The broadcast wire-format choice: the plan's broadcast_format
#            validation (jvid, mjpeg, default, refusal), the status format
#            helper, the program route passing the engine's format into the
#            remote hello, the markup select defaulting to Motion JPEG, the
#            plan merge in the Studio JS, and the MVID decoder. No engine, no
#            network, no media files.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOS::Video::Engine ();

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

# --- load the websocket file without a Mojolicious app -----------------------
our $APP;
{
	package VideoFormatFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
}
{
	package VideoFormatFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return VideoFormatFakeRoutes->new(shift) }
}

# --- the route's collaborators ----------------------------------------------
{
	package VideoFormatFakeTx;
	sub new { return bless { sent => [], handlers => {}, write => '' }, shift }
	sub send { my ($self, $msg) = @_; push @{ $self->{'sent'} }, $msg; return 1 }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub finish { return 1 }
}
{
	package VideoFormatFakeController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			auth     => $args{'auth'},
			rendered => 0,
			handlers => {},
			finished => 0,
			tx       => ($args{'tx'} || VideoFormatFakeTx->new),
		}, $class;
	}
	sub session { return $_[0]->{'auth'} }
	sub rendered { my ($self, $code) = @_; $self->{'rendered'} = $code; return $self }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub tx { return $_[0]->{'tx'} }
	sub finish { $_[0]->{'finished'} = 1; return $_[0] }
}
{
	package VideoFormatFakeStream;
	sub new { return bless { handlers => {}, closed => 0 }, shift }
	sub on { my ($self, $ev, $cb) = @_; $self->{'handlers'}->{$ev} = $cb; return $self }
	sub close { $_[0]->{'closed'} = 1; return 1 }
}

package main;

$APP = VideoFormatFakeApp->new;
*Manager::app = sub { $APP };

my $loaded = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the websocket file compiles');
ok($loaded, 'the websocket file loads');

# --- the plan's format validation -------------------------------------------
{
	my @plans;
	local *Manager::studio_video_source_resolve = sub {
		return (undef, { kind => 'test' });
	};
	local *JawnOS::Video::Engine::video_engine_plan = sub {
		push @plans, $_[0];
		return { ok => 1, plan => $_[0] };
	};

	my $reply = Manager::studio_video_command('plan', { source => { kind => 'test' } });
	is($reply->{'plan'}{'sinks'}[1]{'format'}, 'jvid',
		'a plan with no broadcast_format asks for raw JVID');

	$reply = Manager::studio_video_command('plan',
		{ source => { kind => 'test' }, broadcast_format => 'jvid' });
	is($reply->{'plan'}{'sinks'}[1]{'format'}, 'jvid', 'jvid is accepted');

	$reply = Manager::studio_video_command('plan',
		{ source => { kind => 'test' }, broadcast_format => 'mjpeg' });
	is($reply->{'plan'}{'sinks'}[1]{'format'}, 'mjpeg', 'mjpeg is accepted');

	$reply = Manager::studio_video_command('plan',
		{ source => { kind => 'test' }, broadcast_format => 'mpeg' });
	is($reply->{'ok'}, 0, 'an unknown format is refused');
	is($reply->{'error'}, 'unknown broadcast format "mpeg"; expected "jvid" or "mjpeg"',
		'with one sentence naming both formats');
	is(scalar(@plans), 3, 'only the accepted plans reach the engine');
}

# --- the status helper ------------------------------------------------------
{
	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 2468, format => 'mjpeg' } ],
	}), 'mjpeg', 'the status sink format is read by name');

	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'preview', port => 1111, format => 'mjpeg' } ],
	}), 'jvid', 'a preview format is not the broadcast format');

	is(Manager::studio_video_broadcast_format({
		ok    => 1,
		sinks => [ { name => 'broadcast', port => 2468 } ],
	}), 'jvid', 'an old engine without the field is raw JVID');

	is(Manager::studio_video_broadcast_format({ ok => 0, error => 'no engine' }), 'jvid',
		'a stopped engine is raw JVID');
	is(Manager::studio_video_broadcast_format(undef), 'jvid', 'no status is raw JVID');
}

# --- the program route passes the engine's format into the peer hello -------
{
	my @opened;
	my $stream = VideoFormatFakeStream->new;

	no warnings 'redefine';
	local *Mojo::IOLoop::client = sub {
		my ($class, $args, $cb) = @_;
		$cb->(undef, undef, $stream);
		return;
	};
	local *Mojo::IOLoop::timer = sub { return };
	local *JawnOS::Video::Engine::video_engine_status = sub {
		return { ok => 1, sinks => [ { name => 'broadcast', port => 2468, format => 'mjpeg' } ] };
	};
	local *subs::random_string_creator = sub { return 'remote-stream' };
	local *Manager::music_video_machines = sub {
		return [ { key => 'peer.on', enabled => 1 } ];
	};
	local *Manager::music_video_source_client_open = sub {
		my ($ctx, $st, $key) = @_;
		push @opened, { ctx => $ctx, st => $st, key => $key };
	};
	local *Manager::music_video_source_close = sub { return };
	local *Manager::music_video_program_forward = sub { return };

	my $c = VideoFormatFakeController->new(auth => 'approved');
	$APP->{'routes'}->{'/manager/studio/video/program'}->($c);

	is(scalar(@opened), 1, 'the enabled peer is opened once');
	is($opened[0]->{'st'}->{'hello'}->{'format'}, 'mjpeg',
		'the remote hello carries the engine\'s chosen format');
}

# --- the markup select defaults to Motion JPEG ------------------------------
my $markup = slurp("$root/templates/studio/markup.html.ep");
like($markup, qr/id="studio_video_broadcast_format"/, 'the format select exists');
like($markup, qr/id="studio_video_broadcast_format"[\s\S]*?<option value="mjpeg" selected>/,
	'Motion JPEG is the selected default');
like($markup, qr/id="studio_video_broadcast_format"[\s\S]*?<option value="jvid">/,
	'raw JVID is the other choice');
like($markup, qr/id="studio_video_broadcast_format"[^\n]*Choose how the broadcast picture is sent/,
	'its hint is translatable text');

# --- the Studio JS merges the format and decodes both magics ----------------
my $engine = slurp("$root/public/js/manager/studio/21_video_engine.js");
like($engine, qr/function studioVideoBroadcastFormat\(\)/, 'the format reader exists');
like($engine, qr/return \(select && select\.value === 'jvid'\) \? 'jvid' : 'mjpeg';/,
	'a missing select keeps the Motion JPEG default');
like($engine, qr/broadcast_format: studioVideoBroadcastFormat\(\)/,
	'the plan carries the chosen format');
like($engine, qr/magic === 'DIVM'/, 'the MVID branch is present');
like($engine, qr/0x4D564944/, 'and names the little-endian MVID magic');
like($engine, qr/getUint32\(12, true\)/, 'reading the sequence little-endian');
like($engine, qr/getFloat64\(4, true\)/, 'and the media time little-endian');
like($engine, qr/createImageBitmap\(blob\)/, 'Motion JPEG is decoded with createImageBitmap');
like($engine, qr/arrayBuffer|new Image\(\)/, 'with an Image fallback for older browsers');

# --- the docs describe both formats ----------------------------------------
my $docs = slurp("$root/docs/video-engine.md");
like($docs, qr/\{"kind": "broadcast", "port": 0\}/, 'the raw broadcast example stays');
like($docs, qr/"format": "mjpeg"/, 'the Motion JPEG plan is documented');
like($docs, qr/0x4D564944/, 'with the MVID magic');
like($docs, qr/16-byte header/, 'and its 16-byte header');
like($docs, qr/compatible default for remote screens/, 'and when to choose each');

done_testing();
