#!/usr/bin/perl
# tests-for: engine/crates/jawn-utility/src/bridge.rs engine/crates/jawn-utility/src/main.rs docs/rust-utility-controller.md
# covers:    Slice F7 — the persistent line bridge mode (`jawn-utility bridge`
#            / `--bridge`): one JSON request per line on stdin, one flushed
#            JSON response per line, until EOF; errors answer ok:false and the
#            session continues.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();
my $bridge = read_file("$root/engine/crates/jawn-utility/src/bridge.rs");
my $main   = read_file("$root/engine/crates/jawn-utility/src/main.rs");
my $docs   = read_file("$root/docs/rust-utility-controller.md");

like($bridge, qr/pub fn serve<R: BufRead, W: Write>\(reader: R, writer: W\)\s*->\s*(?:std::)?io::Result<usize>/,
	'bridge.rs declares serve<R: BufRead, W: Write>');
like($bridge, qr/\.flush\(\)/, 'each response is flushed');
like($bridge, qr/\{"ok": false/, 'errors answer ok:false');
like($bridge, qr/run_mode/, 'bridge dispatches through the same run_mode');
like($bridge, qr/#\[cfg\(test\)\]/, 'bridge.rs carries unit tests');
like($main, qr/^mod bridge;/m, 'main.rs declares the bridge module');
like($main, qr/mode == "bridge" \|\| mode == "--bridge"/, 'main.rs dispatches bridge and --bridge');
like($main, qr/bridge::serve\(/, 'main.rs calls serve()');
like($docs, qr/## Bridge mode \(F7\)/, 'the docs carry the Bridge mode (F7) section');
like($docs, qr/one JSON request per line/, 'the section describes the line protocol');

# A real two-line session when a built binary exists; skip cleanly when absent.
my ($bin) = grep { -f $_ && -x $_ } (
	"$root/engine/target/debug/jawn-utility",
	"$root/engine/target/release/jawn-utility",
	"$root/perl/jawn-utility/jawn-utility",
);
if (!$bin) {
	SKIP: { skip 'no built jawn-utility binary', 3; }
}
else {
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $bin, 'bridge');
	print {$in}
		qq({"mode":"window","samples":[],"new":50}\n),
		qq({"mode":"fingerprint","sig1":{"alpha":{"interval":60,"toggle":"on"}}}\n);
	close $in;
	my $text = do { local $/; <$out> };
	waitpid($pid, 0);
	my @lines = grep { length } split /\n/, ($text // '');
	is(scalar(@lines), 2, 'the real binary answers two lines');
	my $first = eval { decode_json($lines[0] // '') };
	my $second = eval { decode_json($lines[1] // '') };
	is($first && $first->{'average'}, 50, 'the first answer is the window mode result');
	ok($second && defined $second->{'fingerprint'} && length $second->{'fingerprint'},
		'the second answer is the fingerprint mode result');
}

done_testing();
