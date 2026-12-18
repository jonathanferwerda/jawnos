# tests-for: scripts/voice_bench.py
# covers: the local ASR comparison harness: its prepare/run commands and the
#         word-error-rate and normalization helpers the report is built on.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

use JawnOSTest;

my $repo = root();
my $py = `command -v python3 2>/dev/null`;
chomp $py;

SKIP: {
	skip 'no python3 on PATH', 5 unless length $py;
	my $script = "$repo/scripts/voice_bench.py";
	my $help = `$py $script --help 2>&1`;
	is($? >> 8, 0, 'the harness prints its help');
	like($help, qr/prepare/, 'prepare builds a manifest from a corpus');
	like($help, qr/\brun\b/, 'run executes the configured engines');

	my $probe = `$py -c "import sys; sys.path.insert(0, '$repo/scripts'); import voice_bench as v; print(v.wer('hello world', 'hello word')); print(v.normalize('Hello, World!'))" 2>&1`;
	like($probe, qr/\(1, 2\)/, 'WER counts one substitution in two words');
	like($probe, qr/hello world/, 'normalization lowers text and drops punctuation');
}

done_testing();
