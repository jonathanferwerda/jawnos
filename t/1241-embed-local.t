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
