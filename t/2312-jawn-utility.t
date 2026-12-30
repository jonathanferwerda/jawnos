#!/usr/bin/perl
# tests-for: engine/crates/jawn-utility/src/lib.rs engine/crates/jawn-utility/src/main.rs engine/crates/jawn-utility/Cargo.toml engine/crates/jawn-utility/fixtures/golden.json engine/Cargo.toml
# covers:    Slice E (job 00000901): the pure-Rust utility controller core
#            crate at parity with the Perl model — batch pools and
#            intervals (subs::batch_pools/batch_interval), the rolling
#            runtime window, the pass cap, epoch-aligned due slots and
#            selection, apply-run stamps and the controls fingerprint.
#            The golden fixture was generated from the Perl subs; this
#            test re-derives it with those subs so drift on either side
#            fails here. The crate's own cargo unit tests
#            (`cargo test -p jawn-utility`, via engine_tests) pin the
#            Rust side to the same fixture.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);
use JawnOSTest;

my $fixture_path = "$FindBin::Bin/../engine/crates/jawn-utility/fixtures/golden.json";
open(my $fh, '<', $fixture_path) or die "open $fixture_path: $!";
my $fixture_text = do { local $/; <$fh> };
close $fh;
my $fixture = decode_json($fixture_text);
my $controls = $fixture->{'controls'};
my $row = $controls->{'sig1'};
my $expected = $fixture->{'expected'};

# The crate is a workspace member beside the engine binary.
my $cargo = read_file("$FindBin::Bin/../engine/Cargo.toml");
like($cargo, qr{"crates/jawn-utility"}, 'jawn-utility is a workspace member');
ok(-f "$FindBin::Bin/../engine/crates/jawn-utility/src/main.rs", 'the CLI binary source exists');

# Pools and intervals resolve exactly as the fixture recorded from Perl.
is_deeply(subs::batch_pools($row), $expected->{'pools'}, 'batch_pools matches the golden pools');
is(subs::batch_interval($row, 'alpha'), 120, 'a pooled job keeps the pool pace');
is(subs::batch_interval($row, 'beta'), undef, 'an unpooled job has no pool pace');

# The due/selection formula of perl/utility_jobs.pl over the Perl pace.
my $now = $fixture->{'now'};
my $cap = subs::utility_pass_cap_value($fixture->{'pass_cap'});
is($cap, $expected->{'pass_cap_value'}, 'the pass cap matches');
is(subs::utility_pass_cap_value(undef), $expected->{'pass_cap_default'}, 'and its default');
my (@selected, @pending);
foreach my $t (sort keys %{$row}) {
	next if $t =~ /^__/;
	my $u = $row->{$t};
	next unless ref $u eq 'HASH';
	my $effective = subs::batch_interval($row, $t);
	$effective = ($u->{interval} || 0) unless defined $effective;
	my $period = $effective * 1000;
	my $anchor = $u->{last_run} || 0;
	$anchor = $u->{last_attempt} if ($u->{last_attempt} || 0) > $anchor;
	my $due = ($anchor && $period) ? (int($anchor / $period) + 1) * $period : $now;
	next unless $effective > 0 && $now >= $due && ($u->{toggle} // '') eq 'on';
	if (@selected < $cap) { push @selected, $t; } else { push @pending, $t; }
}
is_deeply(\@selected, $expected->{'selected'}, 'the selected due jobs match the fixture');
is_deeply(\@pending, $expected->{'pending'}, 'and the capped remainder stays pending');

# The fingerprint the Rust crate must reproduce byte for byte.
is(subs::utility_controller_fingerprint($controls), $expected->{'fingerprint'},
	'the Perl fingerprint still matches the golden fixture');

# Rolling windows, including the empty-history case with no average.
for my $i (0 .. 2) {
	my ($samples, $new, $limit) = (
		[ [], [1000, 2000, 3000], 'nonsense' ]->[$i],
		[ 20000, 4000, 'x' ]->[$i],
		[ 10, 3, 0 ]->[$i],
	);
	my ($window, $average) = subs::utility_runtime_window($samples, $new, $limit);
	is_deeply($window, $expected->{'windows'}[$i]{'window'}, "window case $i matches");
	is($average // undef, $expected->{'windows'}[$i]{'average'}, "window case $i average matches");
}

done_testing();
