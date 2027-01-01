# tests-for: scripts/voice_bench.py
# covers: the local ASR comparison harness: its prepare/run commands and the
#         word-error-rate and normalization helpers the report is built on.
use strict;
use warnings;

use FindBin;
use File::Temp qw(tempdir);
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

SKIP: {
	skip 'no python3 on PATH', 2 unless length $py;
	my $dir = tempdir(CLEANUP => 1);
	my $probe = "$dir/probe.py";
	open(my $fh, '>', $probe) or die "cannot write $probe: $!";
	print $fh <<'PY';
import json, os, sys, tempfile
repo = sys.argv[1]
sys.path.insert(0, os.path.join(repo, "scripts"))
import voice_bench as v
doc = {"ok": 1, "pieces": [[{"text": "hello", "start": 0.0, "end": 0.4},
                            {"text": ",", "join": True, "start": 0.4, "end": 0.5},
                            {"text": "world", "start": 0.5, "end": 0.9}]]}
print("text=" + v.transcript_tinyasr(json.dumps(doc)))
d = tempfile.mkdtemp()
argsfile = os.path.join(d, "args.txt")
stub = os.path.join(d, "tinyasr-stub")
body = ("#!" + sys.executable + "\nimport json, sys\n"
        "open(" + repr(argsfile) + ", 'w').write('\\n'.join(sys.argv[1:]))\n"
        "print(json.dumps(" + repr(doc) + "))\n")
open(stub, "w").write(body)
os.chmod(stub, 0o755)
text, wall = v.run_engine({"kind": "tinyasr", "label": "t", "bin": stub,
    "model": "/m/pack.tzf", "vad": "/m/vad.onnx", "para": "/m/para.tpar",
    "lang": "en", "threads": 4}, {"id": "x", "wav": "/tmp/clip.wav"})
print("text=" + text)
print("args=" + " ".join(open(argsfile).read().split()))
PY
	close $fh;
	my $out = `$py $probe $repo 2>&1`;
	like($out, qr/text=hello, world/, 'the tinyasr engine joins words and punctuation');
	like($out, qr/args=.*--model \/m\/pack\.tzf.*--vad \/m\/vad\.onnx.*--lang en.*--para \/m\/para\.tpar.*--threads 4.*--file \/tmp\/clip\.wav/s,
		'the tinyasr engine passes model, vad, lang, para, threads and file');
}

done_testing();
