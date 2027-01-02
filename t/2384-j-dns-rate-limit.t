# tests-for: kernel/crates/j-dns/src/host.rs kernel/crates/j-dns/src/bin/jawnos_dnsd.rs docs/house-dns.md
# covers:    the house DNS per-source rate limit (job 00001362 remainder, Freja's
#            review note): a bounded token bucket per source so a spoofed roster
#            address cannot flood lookups or reflect, wired into the UDP daemon.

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
like($host, qr/pub struct RateLimiter/, 'the rate limiter is exported');
like($host, qr/pub fn allow\(&mut self, client: Ipv4Addr, now_ms: u64\) -> bool/, 'a source is checked by address and clock');
like($host, qr/pub fn new\(capacity: u32, refill_per_sec: u32, max_sources: usize\)/, 'the bucket is capacity, refill and a bounded table');
like($host, qr/A full table evicts only a bucket that is FULL/, 'a full table evicts only a full or idle bucket, never a live one');
like($host, qr/now_ms\.saturating_sub\(last_drop_log_ms\) >= 1000/, 'the drop log is throttled');
like($host, qr/RateLimiter::new\(\d+, \d+, \d+\)/, 'the daemon wires a bounded limiter');
like($host, qr/if !limiter\.allow\(client, now_ms\)/, 'an over-burst query is dropped before the lookup');
like($host, qr/rate limit dropped a query from \{client\}/, 'and the drop is logged with the source');

my $doc = read_file("$root/docs/house-dns.md");
like($doc, qr/per-source token-bucket rate limit/, 'the design note records the rate limit');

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
	skip 'no cargo toolchain on this machine', 5 unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-dns --features std 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-dns --features std passes') or diag($out);
	like($out, qr/test result: ok\. [1-9]\d* passed; 0 failed/, 'the codec, host and rate-limit tests ran');
	like($out, qr/rate_limiter_allows_a_burst_then_refuses_until_refill/, 'the burst-then-refill path is covered');
	like($out, qr/rate_limiter_isolates_sources_and_bounds_the_table/, 'and per-source isolation with a bounded table');
}

done_testing();
