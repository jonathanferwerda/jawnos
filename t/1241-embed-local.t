# tests-for: perl/Embed.pl lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Loader.pm
# covers:    The local embedding supervisor's readiness, local-URL guard,
#           port selection and atomic status file; and the embedding response
#           parser accepting both Ollama's `embeddings` and llama.cpp's
#           OpenAI-compatible `data[].embedding` shapes.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);

my $root = tempdir('embed-local-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $data = tempdir('embed-data-XXXXXX', TMPDIR => 1, CLEANUP => 1);
local $ENV{'JAWNOS_EMBED_ROOT'} = $root;
local $ENV{'JAWNOS_DATA_DIR'} = $data;

require "$FindBin::Bin/../perl/Embed.pl";
require "$FindBin::Bin/../lib/JawnOS/Domain/Ai2.pm";
require Mojo::UserAgent;

# ------------------------------------------------------------ readiness
ok(!Embed::ready(), 'a missing binary and model are not ready');
open(my $server, '>', "$root/llama-server") or die $!;
print {$server} "#!/bin/sh\nexit 0\n";
close $server;
chmod 0755, "$root/llama-server";
ok(!Embed::ready(), 'a binary without a model is not ready');
open(my $model, '>', "$root/nomic.gguf") or die $!;
print {$model} "GGUF";
close $model;
ok(Embed::ready(), 'a staged binary and model are ready');

# ------------------------------------------------------------ the URL guard
ok(Embed::wanted('http://127.0.0.1:11435/v1/embeddings', 1),
	'a loopback llama.cpp endpoint wants the local supervisor');
ok(!Embed::wanted('http://100.64.0.2:11434/api/embed', 1),
	'a hub Ollama endpoint does not');
ok(!Embed::wanted('http://127.0.0.1:11435/v1/embeddings', 0),
	'readiness still gates the supervisor');
is(Embed::port_from_url('http://127.0.0.1:11436/v1/embeddings'), 11436,
	'the configured local port is carried through');
is(Embed::port_from_url('http://100.64.0.2:11434/api/embed'), 11435,
	'a non-local URL leaves the default port');

# ------------------------------------------------------------ status
ok(Embed::status_write(ok => 1, pid => 4242, port => 11435, adopted => 0),
	'status writes atomically');
my $status = Embed::status_read();
is($status->{'pid'}, 4242, 'status reads back the pid');
is($status->{'port'}, 11435, 'and the port');
ok($status->{'at'} > 0, 'and a timestamp');
Embed::status_clear();
is_deeply(Embed::status_read(), {}, 'clearing the status leaves no file');

# The CLI form calls main() with no arguments; it must still read @ARGV, or
# `--check` starts a second supervisor and takes the lock instead of reporting.
{
	local @ARGV = ('--check');
	is(Embed::main(), 1, 'main reads --check from @ARGV when called with no arguments');
}

# ------------------------------------------------------------ fallback
{
	local *subs::setting_grabber = sub {
		my ($opt) = @_;
		return 'http://100.64.0.2:11434/api/embed'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_url';
		return 'SEALED-HUB-KEY'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_key';
		return '';
	};
	my $fb = subs::ai_embedding_fallback_endpoint(
		'http://127.0.0.1:11435/v1/embeddings',
		sub { 'open:' . $_[0] },
		{ ollama_key => 'cloud' },
	);
	is($fb->{'url'}, 'http://100.64.0.2:11434/api/embed', 'a local endpoint falls back to the house hub row');
	is($fb->{'key'}, 'open:SEALED-HUB-KEY', 'with the house key decrypted');
	ok(!$fb->{'local'}, 'and the fallback is not local');
}
{
	local *subs::setting_grabber = sub { '' };
	my $fb = subs::ai_embedding_fallback_endpoint(
		'http://127.0.0.1:11435/v1/embeddings', sub { '' }, {},
	);
	ok(!defined $fb, 'no house row means no fallback');
}
{
	local *subs::setting_grabber = sub {
		my ($opt) = @_;
		return 'http://127.0.0.1:11435/v1/embeddings'
			if ($opt->{'setting'} // '') eq 'ollama_embed_url' && ($opt->{'device'} // '') eq 'all';
		return '';
	};
	my $fb = subs::ai_embedding_fallback_endpoint(
		'http://127.0.0.1:11435/v1/embeddings', sub { '' }, {},
	);
	ok(!defined $fb, 'the same URL is not a fallback');
}

# ------------------------------------------------------------ the retry itself
{
	package FakeEmbedRes;
	sub new { my ($class, $code, $body) = @_; bless { code => $code, body => $body }, $class }
	sub is_success { $_[0]->{'code'} >= 200 && $_[0]->{'code'} < 300 }
	sub code { $_[0]->{'code'} }
	sub json { $_[0]->{'body'} }
	package FakeEmbedTx;
	sub new { my ($class, $res, $error) = @_; bless { res => $res, error => $error }, $class }
	sub res { $_[0]->{'res'} }
	sub error { $_[0]->{'error'} }
	package main;

	my @seen;
	local *subs::ai_embedding_url = sub { 'http://127.0.0.1:11435/v1/embeddings' };
	local *subs::ai_embedding_key = sub { '' };
	local *subs::ai_key_settings = sub { () };
	local *subs::settings_grabber = sub { {} };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	local *subs::setting_grabber = sub {
		my ($opt) = @_;
		return 'http://100.64.0.2:11434/api/embed'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_url';
		return 'HUB-KEY'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_key';
		return '';
	};
	local *Mojo::UserAgent::post = sub {
		my (undef, $url) = @_;
		push @seen, $url;
		if ($url =~ m{^http://127\.0\.0\.1}) {
			return FakeEmbedTx->new(FakeEmbedRes->new(503, {}), { message => 'down' });
		}
		return FakeEmbedTx->new(FakeEmbedRes->new(200, {
			embeddings => [ [ 1, 2 ], [ 3, 4 ] ],
		}), undef);
	};

	my $r = subs::ai_embedding_texts([ 'a', 'b' ], 'nomic-embed-text', { batch => 2 });
	ok($r->{'ok'}, 'a local failure retries and succeeds on the house endpoint');
	is_deeply($r->{'embeddings'}, [ [ 1, 2 ], [ 3, 4 ] ], 'the house vectors are returned');
	is(scalar(@seen), 2, 'the local endpoint was tried before the house endpoint');
	like($seen[1], qr/^http:\/\/100\.64\.0\.2/, 'the retry went to the hub');
}
{
	package FakeEmbedRes2;
	sub new { my ($class, $code) = @_; bless { code => $code }, $class }
	sub is_success { $_[0]->{'code'} >= 200 && $_[0]->{'code'} < 300 }
	sub code { $_[0]->{'code'} }
	sub json { {} }
	package FakeEmbedTx2;
	sub new { my ($class, $res, $error) = @_; bless { res => $res, error => $error }, $class }
	sub res { $_[0]->{'res'} }
	sub error { $_[0]->{'error'} }
	package main;

	local *subs::ai_embedding_url = sub { 'http://127.0.0.1:11435/v1/embeddings' };
	local *subs::ai_embedding_key = sub { '' };
	local *subs::ai_key_settings = sub { () };
	local *subs::settings_grabber = sub { {} };
	local *subs::suds_grabber = sub { undef };
	local *subs::note_decrypter = sub { $_[1] };
	local *subs::setting_grabber = sub {
		my ($opt) = @_;
		return 'http://100.64.0.2:11434/api/embed'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_url';
		return 'HUB-KEY'
			if ($opt->{'device'} // '') eq 'all' && $opt->{'setting'} eq 'ollama_embed_key';
		return '';
	};
	local *Mojo::UserAgent::post = sub {
		return FakeEmbedTx2->new(FakeEmbedRes2->new(503), { message => 'down' });
	};
	my $r = subs::ai_embedding_texts([ 'a' ], 'nomic-embed-text', { batch => 1 });
	ok(!$r->{'ok'}, 'when both endpoints fail the call fails');
	like($r->{'error'}, qr/down|HTTP 503|did not answer/, 'and keeps the last error');
}

# ------------------------------------------------------------ response shapes
is_deeply(
	subs::ai_embedding_vectors({ embeddings => [ [ 1, 2 ], [ 3, 4 ] ] }),
	[ [ 1, 2 ], [ 3, 4 ] ],
	'Ollama embeddings are read as vectors',
);
is_deeply(
	subs::ai_embedding_vectors({ data => [ { embedding => [ 5, 6 ] }, { embedding => [ 7, 8 ] } ] }),
	[ [ 5, 6 ], [ 7, 8 ] ],
	'llama.cpp OpenAI data is read as vectors',
);
is_deeply(subs::ai_embedding_vectors({ data => [] }), [], 'an empty OpenAI list is empty, not undef');
is(subs::ai_embedding_vectors({}), undef, 'an unknown shape is not vectors');

done_testing();
