# tests-for: lib/JawnOS/Controller/manager_misc9.pm perl/Music/04_music_websockets.pl public/js/manager/studio/05_inputs.js
# covers:    A browser-recorded video take becomes a plain server file through
#            POST /manager/studio/take (action=upload): the write accepts only
#            webm/mp4/mkv/mov, refuses audio and an oversized take, reserves a
#            direct child named studio-take-<epoch>-<n>-ch<ch>.<ext> without
#            overwriting, and returns the take_file URL that then resolves as
#            the engine's video source. The take_file route serves the matching
#            content type and still refuses a directory, a prefix, a traversal,
#            an absolute path and another folder. The recorder uploads only a
#            video blob and adopts the returned URL as take.serverSrc.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Spec ();
use File::Basename qw(basename);
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");

# --- the request/response pieces a route action touches ----------------------

{
	package FakeHeaders;
	sub new { my ($class, %a) = @_; return bless { %a }, $class }
	sub content_type {
		my ($self, $value) = @_;
		$self->{'content_type'} = $value if @_ > 1;
		return $self->{'content_type'};
	}
	sub cache_control {
		my ($self, $value) = @_;
		$self->{'cache_control'} = $value if @_ > 1;
		return $self->{'cache_control'};
	}
	package FakeRes;
	sub new { return bless {}, shift }
	sub headers { return $_[0]->{'headers'} ||= FakeHeaders->new }
	package FakeReply;
	sub new { return bless {}, shift }
	sub file { $_[0]->{'file'} = $_[1]; return $_[0] }
	package FakeUpload;
	sub new { my ($class, %a) = @_; return bless { %a }, $class }
	sub headers { return FakeHeaders->new(content_type => $_[0]->{'type'}) }
	sub filename { return $_[0]->{'filename'} }
	sub size { return $_[0]->{'size'} }
	sub move_to {
		my ($self, $path) = @_;
		return 0 if $self->{'move_fails'};
		File::Slurp::write_file($path, $self->{'bytes'} // '');
		return 1;
	}
	package FakeRequest;
	sub new { my ($class, @uploads) = @_; return bless { uploads => [@uploads] }, $class }
	sub uploads {
		my ($self, $name) = @_;
		return [ @{ $self->{'uploads'} } ] unless defined $name;
		return [ grep { ($_->{'name'} // '') eq $name } @{ $self->{'uploads'} } ];
	}
	package FakeCtx;
	sub new {
		my ($class, %a) = @_;
		return bless {
			params  => $a{'params'} || {},
			uploads => $a{'uploads'} || [],
			status  => 200,
		}, $class;
	}
	sub param { return $_[0]->{'params'}{$_[1]} }
	sub req { return $_[0]->{'req'} ||= FakeRequest->new(@{ $_[0]->{'uploads'} }) }
	sub res { return $_[0]->{'res'} ||= FakeRes->new }
	sub reply { return $_[0]->{'reply'} ||= FakeReply->new }
	sub render {
		my ($self, @args) = @_;
		while (@args) {
			my $name  = shift @args;
			my $value = shift @args;
			$self->{$name} = $value;
		}
	}
}

require "$root/lib/JawnOS/Controller/manager_misc9.pm";

# The folder helper is the route's boundary; the test localizes it. path_name()
# is the same helper the real split uses, replaced with a leak-free stand-in.
{
	package subs;
	sub path_name {
		my $name = shift;
		$name =~ s/[^A-Za-z0-9_.-]+/_/g;
		return $name;
	}
}

# --- load the video resolver without a Mojolicious app -----------------------

our $APP;
{
	package StudioSourceFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{'app'}{'routes'}{$path} = $cb;
		return $self;
	}
}
{
	package StudioSourceFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return StudioSourceFakeRoutes->new(shift) }
}
package main;

$APP = StudioSourceFakeApp->new;
*Manager::app = sub { $APP };

my $resolver_file = "$root/perl/Music/04_music_websockets.pl";
my $loaded = do $resolver_file;
is($@, '', 'the video resolver compiles');
ok($loaded, 'the video resolver loads');

my $folder = tempdir(CLEANUP => 1);
my $outside = tempdir(CLEANUP => 1);
local *Manager::studio_take_folder = sub { $folder };

my $cap = $Manager::studio_video_take_max_bytes;
ok(defined $cap && $cap > 0, 'the upload size cap is a positive number of bytes');

# --- a WebM take lands as a server file -------------------------------------

my $webm = "WEBM\x00fake take bytes";
{
	my $upload = FakeUpload->new(
		name => 'video', type => 'video/webm; codecs="vp9,opus"',
		filename => 'take.webm', size => length($webm), bytes => $webm,
	);
	my $c = FakeCtx->new(params => { action => 'upload', channel => '2' }, uploads => [$upload]);
	Manager::action_44023($c);
	is($c->{'status'}, 200, 'a WebM upload is accepted');
	is($c->{'json'}{'ok'}, 1, 'the upload answers ok');
	like($c->{'json'}{'src'}, qr{\A/manager/studio/take_file\?file=},
		'the take carries a take_file URL');
	my $path = $c->{'json'}{'path'};
	like(basename($path), qr{\Astudio-take-\d+-\d+-ch2\.webm\z},
		'the file is a direct child with the take name and the channel');
	ok(-f $path, 'the file exists');
	is(read_file($path), $webm, 'the recorded bytes are written plain, never sealed');
	is($c->{'json'}{'type'}, 'video/webm', 'the answer names the content type');

	my $serve = FakeCtx->new(params => { file => $path });
	Manager::action_44045($serve);
	is($serve->{'res'}{'headers'}{'content_type'}, 'video/webm', 'the take_file route serves WebM');
	is($serve->{'reply'}{'file'}, abs_path($path), 'the route hands over the written file');
	is($serve->{'res'}{'headers'}{'cache_control'}, 'private, no-store', 'with no browser cache');

	my ($error, $spec) = Manager::studio_video_source_resolve({ kind => 'take', src => $c->{'json'}{'src'} });
	ok(!defined $error, 'the returned URL resolves as a video source') or diag($error);
	is($spec->{'kind'}, 'ffmpeg', 'the engine gets an ffmpeg source');
	is($spec->{'path'}, abs_path($path), 'and it points at the uploaded file');

	# A second upload in the same folder never overwrites the first take.
	my $second = "WEBM\x00second";
	my $again = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => length($second), bytes => $second,
	);
	my $c2 = FakeCtx->new(params => { action => 'upload', channel => '2' }, uploads => [$again]);
	Manager::action_44023($c2);
	is($c2->{'json'}{'ok'}, 1, 'a second take is accepted');
	isnt($c2->{'json'}{'path'}, $path, 'the second take gets its own name');
	is(read_file($path), $webm, 'the first take keeps its bytes');
	is(read_file($c2->{'json'}{'path'}), $second, 'and the second keeps its own');
}

# --- every video extension maps to its own content type ----------------------

{
	my %want = (
		webm => 'video/webm',
		mp4  => 'video/mp4',
		mkv  => 'video/x-matroska',
		mov  => 'video/quicktime',
		wav  => 'audio/wav',
	);
	my $n = 0;
	for my $ext (sort keys %want) {
		my $path = File::Spec->catfile($folder, 'studio-take-1700000000-' . (++$n) . '-ch3.' . $ext);
		write_file($path, 'bytes');
		my $serve = FakeCtx->new(params => { file => $path });
		Manager::action_44045($serve);
		is($serve->{'res'}{'headers'}{'content_type'}, $want{$ext},
			"a .$ext take is served as $want{$ext}");
		is($serve->{'reply'}{'file'}, abs_path($path), "and the .$ext file is handed to the reply");
	}
}

# --- the write refuses anything that is not a bounded video ------------------

{
	my $before = () = glob(File::Spec->catfile($folder, '*'));
	my $audio = FakeUpload->new(
		name => 'video', type => 'audio/wav', filename => 'take.wav',
		size => 12, bytes => 'RIFF-fake',
	);
	my $c = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$audio]);
	Manager::action_44023($c);
	is($c->{'status'}, 400, 'an audio upload is refused');
	like($c->{'json'}{'error'}, qr/webm, mp4, mkv or mov/, 'the refusal names the video containers');
	is(scalar(() = glob(File::Spec->catfile($folder, '*'))), $before, 'and writes nothing');

	my $huge = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => $cap + 1, bytes => 'ignored',
	);
	my $big = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$huge]);
	Manager::action_44023($big);
	is($big->{'status'}, 413, 'an oversized take is refused');
	like($big->{'json'}{'error'}, qr/1 GiB/, 'the refusal names the size limit');
	is(scalar(() = glob(File::Spec->catfile($folder, '*'))), $before, 'and still writes nothing');

	my $empty = FakeUpload->new(
		name => 'video', type => 'video/webm', filename => 'take.webm',
		size => 0, bytes => '',
	);
	my $zero = FakeCtx->new(params => { action => 'upload', channel => '1' }, uploads => [$empty]);
	Manager::action_44023($zero);
	is($zero->{'status'}, 400, 'an empty take is refused');
}

# --- the read still refuses a directory, a prefix, a traversal, another root -

{
	my $dir = File::Spec->catdir($folder, 'studio-take-1700000000-8-ch1.webm');
	make_path($dir);
	my $outside_file = File::Spec->catfile($outside, 'studio-take-1700000000-9-ch1.webm');
	write_file($outside_file, 'outside');

	my @asked = (
		$dir,
		$outside_file,
		File::Spec->catfile($folder, '..', basename($outside), basename($outside_file)),
		'/etc/passwd',
		File::Spec->catfile($folder, 'studio-take-1700000000-9-ch1.webm.bak'),
		File::Spec->catfile($folder, 'prefix-studio-take-1700000000-9-ch1.webm'),
		File::Spec->catfile($folder, 'studio-take-1700000000-9-ch1.wav/..'),
	);
	my $names = [qw(directory another-folder traversal absolute suffix prefix climbing)];
	for my $i (0 .. $#asked) {
		my $serve = FakeCtx->new(params => { file => $asked[$i] });
		Manager::action_44045($serve);
		is($serve->{'status'}, 404, "a $names->[$i] answer is refused");
		ok(!exists $serve->{'reply'}{'file'}, "and $names->[$i] hands back nothing");
	}
}

# --- the recorder uploads only video and adopts the returned URL ------------

sub body {
	my ($src, $name) = @_;
	my ($b) = $src =~ /^(?:async )?function \Q$name\E\([^)]*\) \{(.*?)^\}/ms;
	return defined $b ? $b : '';
}

{
	my $inputs = read_file("$root/public/js/manager/studio/05_inputs.js");
	my $upload = body($inputs, 'studioVideoTakeUpload');
	ok(length $upload, 'the recorder has one video upload function');
	like($upload, qr/new FormData\(\)/, 'it sends the blob as a form upload');
	like($upload, qr/append\('action', 'upload'\)/, 'the take route is told this is an upload');
	like($upload, qr/append\('video', take\.data/, 'the recorded blob is the uploaded file');
	like($upload, qr/take\.serverSrc = answer\.src/, 'the take adopts the returned server URL');
	like($upload, qr{\^video}, 'only a video take reaches the upload');
	like($upload, qr/serverStatus = 'failed'/, 'a failed upload is recorded on the take');
	unlike($upload, qr/take\.src = answer/, 'the local blob stays the playback source');

	my $record = body($inputs, 'studioStartTake');
	like($record, qr/studioVideoTakeUpload\(take, ch\)/,
		'the recorder fires the upload after it closes a take');
}

done_testing();
