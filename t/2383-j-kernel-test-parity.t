# tests-for: scripts/engine_tests.pl
# covers:    VPN/kernel engine test parity: every J kernel workspace crate with
#            host-testable cargo tests has a t/ wrapper that runs
#            `cargo test --offline -p <crate>` (j-vpn, j-dns, j-vpn-l3 and the
#            kernel mechanisms), j-core's unit tests are the QEMU selftests,
#            and scripts/engine_tests.pl maps kernel/ changes to the right
#            kernel package, its kernel/Cargo.toml manifest and offline cargo.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/engine_tests.pl";

# The J kernel workspace's crates (kernel/Cargo.toml members = crates/*).
my @crates;
opendir(my $dh, "$root/kernel/crates") or die "kernel/crates: $!";
for my $entry (sort readdir $dh) {
	next if $entry =~ /^\./;
	next unless -f "$root/kernel/crates/$entry/Cargo.toml";
	push @crates, $entry;
}
closedir $dh;
cmp_ok(scalar(@crates), '>=', 20, 'the kernel workspace crates are present');

# The t/ wrappers that run a crate's cargo tests.
my %wrapper;
opendir(my $tdh, "$root/t") or die "t: $!";
for my $entry (sort readdir $tdh) {
	next unless $entry =~ /\.t$/;
	my $text = read_file("$root/t/$entry");
	next unless defined $text;
	for my $line (split /\n/, $text) {
		next unless $line =~ /cargo/ && $line =~ /test/;
		for my $crate (@crates) {
			$wrapper{$crate}{$entry} = 1 if $line =~ /-p \Q$crate\E\b/;
		}
	}
}
closedir $tdh;

# j-core is no_std with its own panic handler, so `cargo test -p j-core` cannot
# build host tests (duplicate lang item panic_impl); its unit tests run inside
# the QEMU selftest boot (scripts/j_kernel.pl --selftest, pinned by t/2345 and
# t/2377).
my @host_tested;
for my $crate (@crates) {
	next if $crate eq 'j-core';
	my $has_tests = 0;
	for my $start ("$root/kernel/crates/$crate/src", "$root/kernel/crates/$crate/tests") {
		next unless -d $start;
		my @stack = ($start);
		while (@stack) {
			my $dir = pop @stack;
			opendir(my $d, $dir) or next;
			for my $entry (readdir $d) {
				next if $entry =~ /^\./;
				my $path = "$dir/$entry";
				if (-d $path) {
					push @stack, $path;
				}
				elsif ($entry =~ /\.rs$/) {
					my $text = read_file($path) // '';
					$has_tests = 1 if $text =~ /#\[cfg\(test\)\]|#\[test\]/;
				}
			}
			closedir $d;
		}
	}
	push @host_tested, $crate if $has_tests;
}
cmp_ok(scalar(@host_tested), '>=', 15, 'kernel crates with host cargo tests found');

for my $crate (@host_tested) {
	ok(scalar(keys %{ $wrapper{$crate} || {} }) > 0,
		"$crate has a t/ wrapper running cargo test -p $crate");
}

for my $crate (qw(j-vpn j-dns j-vpn-l3 j-media-router j-media j-compositor j-display j-input)) {
	ok(scalar(keys %{ $wrapper{$crate} || {} }) > 0,
		"VPN/engine crate $crate is covered by a cargo-test wrapper");
}

for my $file (
	't/2372-j-vpn-protocol.t',
	't/2373-j-dns-codec.t',
	't/2377-j-kernel-vpn-l3.t',
	't/2380-j-media-router.t',
	't/2378-j-display-compositor.t',
) {
	my $text = read_file("$root/$file") // '';
	like($text, qr/cargo.{0,20}test.{0,60}--offline/, "$file runs cargo test --offline");
}

for my $file ('t/2345-j-kernel-slice1.t', 't/2377-j-kernel-vpn-l3.t') {
	my $text = read_file("$root/$file") // '';
	like($text, qr/J: selftest/, "$file runs j-core's tests in the QEMU selftest");
}

# --- the engine_tests.pl map covers the kernel workspace ---------------------

sub run_et {
	my @args = @_;
	my $out = `'$^X' '$script' @args 2>&1`;
	return ($? >> 8, $out);
}

{
	my ($code, $out) = run_et('--files', 'kernel/crates/j-vpn/src/lib.rs', '--dry-run');
	is($code, 0, 'engine_tests maps a kernel crate change');
	like($out, qr/cargo test --offline --manifest-path \S*kernel\/Cargo\.toml -p j-vpn\b/,
		'to cargo test -p j-vpn on the kernel manifest, offline');
	like($out, qr/kernel\/Cargo\.toml -p j-vpn\b/, 'the j-vpn unit itself runs from the kernel manifest');
	# An engine crate may path-depend on j-vpn (jawnos-vpnd does since
	# v0.2.14, jawn-vpn-android since v0.2.49), so an engine-manifest line is
	# legitimate for those dependents only; it must never be the j-vpn unit
	# itself.
	my @engine_lines = grep { /engine\/Cargo\.toml/ } split /\n/, $out;
	ok( !grep({ !/-p (?:jawnos-vpnd|jawn-vpn-android)\b/ } @engine_lines),
		'any engine-manifest line is only a path-dependent engine crate (jawnos-vpnd, jawn-vpn-android)' );
	like($out, qr/engine\/Cargo\.toml -p jawn-vpn-android\b/,
		'jawn-vpn-android (path-dependent on j-vpn) runs from the engine manifest');
	unlike($out, qr/engine\/Cargo\.toml -p j-vpn\b/, 'j-vpn is not run from the engine manifest');
}

{
	my ($code, $out) = run_et(
		'--files', 'kernel/crates/j-dns/src/lib.rs', 'kernel/crates/j-vpn-l3/src/lib.rs', '--dry-run');
	is($code, 0, 'engine_tests maps the VPN crates');
	like($out, qr/kernel\/Cargo\.toml -p j-dns\b/, 'j-dns');
	like($out, qr/kernel\/Cargo\.toml -p j-vpn-l3\b/, 'j-vpn-l3');
}

{
	my ($code, $out) = run_et('--files', 'kernel/Cargo.toml', '--json');
	is($code, 0, 'a kernel workspace manifest change maps');
	like($out, qr/"package":"j-core"/, 'every kernel crate, including j-core');
	like($out, qr/"package":"j-vpn"/, 'and the VPN crates');
}

{
	my ($code, $out) = run_et('--files', 'services/net-service/service.asm', '--dry-run');
	is($code, 0, 'a services/ change maps');
	like($out, qr/kernel\/Cargo\.toml -p j-core\b/, 'to j-core, which embeds the asm');
}

{
	my ($code, $out) = run_et('--files', 'docs/roadmap.md', 'scripts/j_kernel.pl');
	is($code, 0, 'non-crate paths still select nothing');
	like($out, qr/no engine test needs to run for this change/, 'says so');
}

done_testing();
