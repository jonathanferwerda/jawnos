# tests-for: kernel/crates/j-dns/src/host.rs kernel/crates/j-dns/src/bin/jawnos_dnsd.rs docs/house-dns.md
# covers:    the house DNS upstream forwarder (job 00001362 remainder, Freja's
#            anti-poisoning note): reply source/txid/question match, bailiwick
#            check, TTL cap, the loopback round trip and a silent upstream.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = read_file("$root/kernel/crates/j-dns/src/host.rs");
like($host, qr/pub fn verify_upstream_reply\(/, 'the reply verifier is exported');
like($host, qr/pub fn forward_query\(/, 'the forwarder is exported');
like($host, qr/pub fn forward_query_with_id\(/, 'the forwarder takes an injectable txid for tests');
like($host, qr/pub fn random_txid\(/, 'the CSPRNG txid source is exported');
like($host, qr{/dev/urandom}, 'the upstream txid comes from the system CSPRNG');
like($host, qr/reply\[0\] = client_id\[0\];/, 'and the client transaction id is restored in the reply');
like($host, qr/pub fn serve_udp_with\(/, 'the daemon serves with an optional upstream');
like($host, qr/pub const FORWARD_TTL_CAP: u32 = \d+;/, 'the forwarded TTL cap is pinned');
like($host, qr/if from != upstream \{\s*return Err\(ForwardError::SourceMismatch\);/, 'a reply from another address is refused');
like($host, qr/if rp\.id != rq\.id \{\s*return Err\(ForwardError::TxidMismatch\);/, 'a wrong transaction id is refused');
like($host, qr/ForwardError::QuestionMismatch/, 'a reply for another question is refused');
like($host, qr/if !name_is_within\(&owner, &qname\) \{\s*return Err\(ForwardError::Bailiwick\);/, 'an off-bailiwick owner is refused');
like($host, qr/if ttl > FORWARD_TTL_CAP \{/, 'the TTL is clamped');
like($host, qr/forward refused: \{why:\?\}/, 'a refused forward is logged and the clean SERVFAIL answers');
like($host, qr/no stale answer|never a\s+poisoned or stale answer/, 'the no-stale-answer rule is documented');
like($host, qr/out\.truncate\(at\);\n\tout\[10\] = 0;/, 'the additional section is stripped from a forwarded reply');
like($host, qr/if rp\.qdcount != 1 \{\s*return Err\(ForwardError::QuestionMismatch\);/, 'a reply with more than one question is refused');
like($host, qr/pub const MAX_IN_FLIGHT_FORWARDS: usize = 8;/, 'the in-flight forward cap is pinned');
like($host, qr/pub fn servfail_reply\(/, 'the clean SERVFAIL builder is exported');
like($host, qr/std::thread::spawn\(move \|\|/, 'a forward runs on its own worker thread');
like($host, qr/FORWARD_TIMEOUT_MS: u64 = 400;/, 'the forward timeout is bounded');

my $bin = read_file("$root/kernel/crates/j-dns/src/bin/jawnos_dnsd.rs");
like($bin, qr/"--upstream"/, 'the daemon takes an optional upstream');
like($bin, qr/--upstream must be ADDR:PORT/, 'and refuses a bad one');
like($bin, qr/serve_udp_with\(/, 'the daemon serves with the optional upstream');

my $doc = read_file("$root/docs/house-dns.md");
like($doc, qr/upstream forwarder/i, 'the design note describes the forwarder');

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{HOME}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 7 unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-dns --features std 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-dns --features std passes') or diag($out);
	like($out, qr/test result: ok\. [1-9]\d* passed; 0 failed/, 'the codec, host, rate-limit and forward tests ran');
	like($out, qr/forward_verifies_source_txid_question_and_clamps_ttl/, 'the anti-poisoning refusals are covered');
	like($out, qr/forward_query_talks_to_a_loopback_upstream/, 'and a loopback forward round trip');
	like($out, qr/a_flood_of_fresh_sources_cannot_displace_live_buckets/, 'and the limiter eviction rule');
	like($out, qr/additional_section_is_stripped_and_qdcount_must_be_one/, 'and the additional-section strip');
	like($out, qr/servfail_reply_echoes_the_question_with_no_records/, 'and the clean SERVFAIL builder');
	like($out, qr/forward_query_rewrites_the_txid_and_restores_the_client_id/, 'the CSPRNG txid rewrite is covered');
	like($out, qr/random_txid_answers_from_the_system_csprng/, 'and the CSPRNG source');
}

done_testing();
