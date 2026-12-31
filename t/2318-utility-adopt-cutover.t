#!/usr/bin/perl
# tests-for: perl/utility_jobs.pl docs/rust-utility-controller.md
# covers:    Slice F9 — the adoption cutover: with misc/utility_rust_core /
#            JAWNOS_UTILITY_RUST on, utility_controller's row migrations
#            (relay ungroup, clothesline retire, navigation default, defaults
#            merge, pristine inherit), the device-row prune and each job's
#            good/bad status come from the Rust core's adopt mode; flag off or
#            a failing core keeps the Perl path unchanged.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

{
	package T2318Log;
	sub info  { push @{$_[0]{'store'}}, $_[1]; return 1 }
	sub error { push @{$_[0]{'store'}}, $_[1]; return 1 }
}

my $root = root();
require "$root/perl/utility_jobs.pl";
my $src = read_file("$root/perl/utility_jobs.pl");
my ($pkg) = $src =~ /^package\s+([A-Za-z_]\w*);/m;
ok($pkg, "found the utility package ($pkg)");

sub adopt_row    { no strict 'refs'; return &{"${pkg}::utility_rust_adopt_row"}(@_) }
sub status_call  { no strict 'refs'; return &{"${pkg}::utility_rust_status"}(@_) }
sub prune_call   { no strict 'refs'; return &{"${pkg}::utility_rust_prune"}(@_) }
sub bridge_close { no strict 'refs'; return &{"${pkg}::utility_rust_bridge_close"}() }

# A stub jawn-utility that answers `adopt` in both the bridge and the
# single-shot CLI, logging "kind pid mode what" for every adopt request.
my $stub_dir = tempdir(CLEANUP => 1);
my $stub = "$stub_dir/jawn-utility";
my $stub_src = <<'STUB';
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP qw(decode_json encode_json);
$| = 1;
my $mode = $ARGV[0] // '';
my $calls = $ENV{'JAWNOS_TEST_CALLS'};
sub logline {
	my ($kind, $what) = @_;
	return unless $calls;
	open my $c, '>>', $calls or die $!;
	print {$c} "$kind $$ $what\n";
	close $c;
}
sub respond_adopt {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	if ($req->{'status'}) {
		my $now = $req->{'now_ms'} || 0;
		my $lr = $req->{'last_run_ms'} || 0;
		my $eff = $req->{'effective_seconds'} || 0;
		return encode_json({ status => ($now - $lr > $eff * 5 * 1000 ? 'bad' : 'good'), changed => JSON::PP::false });
	}
	if ($req->{'prune'}) {
		my $controls = ref $req->{'controls'} eq 'HASH' ? $req->{'controls'} : {};
		my @removed = grep { exists $controls->{$_} } @{$req->{'device_types'} || []};
		return encode_json({ removed => \@removed, controls => $controls, changed => (@removed ? JSON::PP::true : JSON::PP::false) });
	}
	my %row = ref $req->{'row'} eq 'HASH' ? %{$req->{'row'}} : ();
	for my $k (keys %row) { $row{$k} = { %{$row{$k}} } if ref $row{$k} eq 'HASH' }
	my $defaults = ref $req->{'defaults'} eq 'HASH' ? $req->{'defaults'} : {};
	my $legacy = ref $req->{'legacy'} eq 'HASH' ? $req->{'legacy'} : undef;
	my %answer;
	my $changed = 0;
	if ($req->{'relay_ungroup'} && ref $row{'remote_relay'} eq 'HASH'
		&& ($row{'remote_relay'}{'group'} // '') eq 'fast' && (($row{'remote_relay'}{'interval'} || 0) == 60)) {
		$row{'remote_relay'}{'group'} = '';
		$answer{'relay_ungroup'} = JSON::PP::true;
		$changed = 1;
	} else { $answer{'relay_ungroup'} = JSON::PP::false }
	if ($req->{'clothesline'} && ref $row{'clothesline'} eq 'HASH'
		&& ($row{'clothesline'}{'group'} // '') eq 'fast' && (($row{'clothesline'}{'interval'} || 0) == 300)) {
		$row{'clothesline'}{'group'} = '';
		$row{'clothesline'}{'interval'} = 1800;
		$answer{'clothesline'} = JSON::PP::true;
		$changed = 1;
	} else { $answer{'clothesline'} = JSON::PP::false }
	if ($req->{'navigation'} && ref $row{'navigation'} eq 'HASH'
		&& ($row{'navigation'}{'toggle'} || 'off') eq 'off' && (($row{'navigation'}{'interval'} || 0) == 600)
		&& !$row{'__batch_groups'}) {
		$row{'navigation'}{'interval'} = 240;
		$answer{'navigation'} = JSON::PP::true;
		$changed = 1;
	} else { $answer{'navigation'} = JSON::PP::false }
	if ($req->{'merge_defaults'}) {
		my $merged = 0;
		for my $t (sort keys %{$defaults}) {
			next if $t =~ /^__/;
			next if exists $row{$t};
			$row{$t} = $defaults->{$t};
			$merged = 1;
		}
		$answer{'merge_defaults'} = $merged ? JSON::PP::true : JSON::PP::false;
		$changed = 1 if $merged;
	}
	if ($req->{'inherit'} && $legacy && !$row{'__settings'}{'last_change'}) {
		my $pristine = 1;
		for my $t (sort keys %{$defaults}) {
			my $def = ($defaults->{$t}{'toggle'} || 'off');
			my $cur = (($row{$t} || {})->{'toggle'} || 'off');
			if ($cur ne $def) { $pristine = 0; last }
		}
		if ($pristine) {
			my $copied = 0;
			for my $t (sort keys %{$defaults}) {
				my $l = $legacy->{$t} or next;
				for my $k (qw/toggle interval/) {
					next unless defined $l->{$k};
					$row{$t} ||= {};
					$row{$t}{$k} = $l->{$k};
					$copied = 1;
				}
			}
			$answer{'inherit'} = $copied ? JSON::PP::true : JSON::PP::false;
			$changed = 1 if $copied;
		} else { $answer{'inherit'} = JSON::PP::false }
	} else { $answer{'inherit'} = JSON::PP::false }
	$answer{'row'} = \%row;
	$answer{'changed'} = $changed ? JSON::PP::true : JSON::PP::false;
	return encode_json(\%answer);
}
sub respond {
	my ($m, $req) = @_;
	return respond_adopt($req) if $m eq 'adopt';
	return encode_json({ ok => JSON::PP::true, mode => $m });
}
if ($mode eq 'bridge' || $mode eq '--bridge') {
	while (defined(my $line = <STDIN>)) {
		next if $line =~ /^\s*$/;
		my $req = eval { decode_json($line) };
		$req = {} unless ref $req eq 'HASH';
		my $m = $req->{'mode'} || 'plan';
		my $what = $req->{'status'} ? 'status' : $req->{'prune'} ? 'prune' : 'row';
		logline('bridge', "$m $what") if $m eq 'adopt';
		print respond($m, $req), "\n";
	}
	exit 0;
}
my $in = do { local $/; <STDIN> };
my $req = (defined $in && length $in) ? eval { decode_json($in) } : {};
$req = {} unless ref $req eq 'HASH';
my $what = $req->{'status'} ? 'status' : $req->{'prune'} ? 'prune' : 'row';
logline('single', "$mode $what");
print respond($mode, $req), "\n";
exit 0;
STUB
write_file($stub, $stub_src);
chmod 0755, $stub;

my $logs = [];
my $logger = bless { store => $logs }, 'T2318Log';
{
	no strict 'refs';
	${"${pkg}::log"} = $logger;
}

my $reset = sub {
	no strict 'refs';
	${"${pkg}::utility_rust_noted"} = 0;
	${"${pkg}::utility_rust_bridge_off"} = 0;
	${"${pkg}::utility_rust_bridge_noted"} = 0;
	bridge_close();
	@{$logs} = ();
};

# --- source pins: the controller calls the helpers behind the flag ----------
like($src, qr/my \$rust_migrated = 0;/, 'utility_controller tracks whether the Rust migrations ran');
like($src, qr/&utility_rust_adopt_row\(\$controls->\{\$signatorial\}/, 'utility_controller calls utility_rust_adopt_row on the machine row');
like($src, qr/\$status = \(\$now - \$gb::timeouts->\{\$t\}->\{'last_run'\} > \$effective \* 5 \* 1000\) \? 'bad' : 'good'/, 'utility_controller keeps the per-job status arithmetic in Perl (no per-job RPC, Slice F14)');
unlike($src, qr/&utility_rust_status\(\$now,/, 'the controller does not call utility_rust_status per job');
like($src, qr/&utility_rust_prune\(\$controls, \\\@gb::device_types, \$gb::utility_defaults\)/, 'utility_controller asks the core for the device-row prune');
like($src, qr/if \(!\$rust_migrated\) \{/, 'the Perl row migrations are skipped only when the Rust migrations ran');
like($src, qr/if \(!\$rust_pruned\) \{/, 'the Perl device-row prune is skipped only when the Rust prune ran');

# --- flag off: the helpers do nothing and spawn nothing --------------------
{
	local $ENV{'JAWNOS_UTILITY_RUST'};
	delete $ENV{'JAWNOS_UTILITY_RUST'};
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local *subs::setting_grabber = sub { return '' };
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	my $call_log = "$stub_dir/off.log";
	unlink $call_log;
	local $ENV{'JAWNOS_TEST_CALLS'} = $call_log;
	$reset->();
	my $row = { clothesline => { group => 'fast', interval => 300 }, remote_relay => { group => 'fast', interval => 60 } };
	my ($ran, $changed) = adopt_row($row, { defaults => { fresh => { toggle => 'on' } }, now => 500 });
	is($ran, 0, 'flag off: adopt_row did not run');
	is($changed, 0, 'flag off: nothing changed');
	is_deeply($row, { clothesline => { group => 'fast', interval => 300 }, remote_relay => { group => 'fast', interval => 60 } }, 'flag off: row untouched');
	my ($pran, $pchanged) = prune_call({ dev1 => { x => 1 } }, [ 'dev1' ], {});
	is($pran, 0, 'flag off: prune did not run');
	is($pchanged, 0, 'flag off: prune changed nothing');
	ok(!-e $call_log, 'flag off spawns no child');
	{
		no strict 'refs';
		is(scalar(keys %{"${pkg}::utility_rust_bridge"}), 0, 'flag off leaves no bridge handle');
	}
}

# --- flag on: one `adopt` row call migrates the row in place -----------------
{
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	my $call_log = "$stub_dir/on.log";
	unlink $call_log;
	local $ENV{'JAWNOS_TEST_CALLS'} = $call_log;
	$reset->();
	my $sub = sub { return 'kept' };
	my $row = {
		remote_relay => { toggle => 'on', group => 'fast', interval => 60 },
		clothesline  => { toggle => 'on', group => 'fast', interval => 300 },
		navigation   => { toggle => 'off', interval => 600 },
		keep         => { toggle => 'on', interval => 120, subroutine => $sub },
		__settings   => { last_change => 12 },
	};
	my $defaults = {
		remote_relay => { toggle => 'on', group => '', interval => 60 },
		clothesline  => { toggle => 'on', group => '', interval => 1800 },
		navigation   => { toggle => 'off', interval => 240 },
		keep         => { toggle => 'on', interval => 120 },
		fresh        => { toggle => 'on', interval => 300 },
	};
	my $legacy = { fresh => { toggle => 'off', interval => 999 } };
	my ($ran, $changed) = adopt_row($row, { defaults => $defaults, legacy => $legacy, now => 777 });
	is($ran, 1, 'flag on: the core ran the row migrations');
	is($changed, 1, 'flag on: a migration changed the row');
	is($row->{'remote_relay'}{'group'}, '', 'relay ungroup applied');
	is($row->{'clothesline'}{'group'}, '', 'clothesline left the fast pool');
	is($row->{'clothesline'}{'interval'}, 1800, 'clothesline takes its 30 minute pace');
	is($row->{'navigation'}{'interval'}, 240, 'navigation takes the four minute default');
	is($row->{'fresh'}{'toggle'}, 'on', 'a job added since configuration is merged in');
	is($row->{'keep'}{'subroutine'}, $sub, 'the live row keeps its subroutine CODE ref');
	is($row->{'__settings'}{'last_change'}, 777, 'the migrated row is stamped with the change time');
	my @lines = grep { length } split /\n/, (-e $call_log ? read_file($call_log) : '');
	is(scalar(@lines), 1, 'one adopt call served the migrations');
	like($lines[0], qr/^bridge \d+ adopt row$/, 'the call went over the persistent bridge as an adopt row request');
	my $pid = (split / /, $lines[0])[1];
	my $s1 = status_call(20000, 10000, 1);
	is($s1, 'bad', 'status bad when last_run is older than 5 x effective');
	my $s2 = status_call(14000, 10000, 1);
	is($s2, 'good', 'status good inside 5 x effective');
	my @lines2 = grep { length } split /\n/, read_file($call_log);
	is(scalar(@lines2), 3, 'both status calls were served');
	is_deeply([ map { (split / /, $_)[1] } @lines2 ], [ $pid, $pid, $pid ], 'the same bridge child served row and status');
	is_deeply([ map { (split / /, $_)[2] } @lines2 ], [ 'adopt', 'adopt', 'adopt' ], 'all three were adopt requests');
	# prune deletes the removed rows from the live controls tree
	my $machine = 'a' x 32;
	my $controls = { dev1 => { x => 1 }, dev2 => { y => 2 }, $machine => { prep => { toggle => 'on' } } };
	my ($pran, $pchanged) = prune_call($controls, [ 'dev1', 'dev2' ], { prep => { toggle => 'on' } });
	is($pran, 1, 'flag on: the core ran the prune');
	is($pchanged, 1, 'flag on: the prune removed a row');
	ok(!exists $controls->{'dev1'} && !exists $controls->{'dev2'}, 'the removed device rows are deleted');
	ok(exists $controls->{$machine}, 'the machine row stays');
}

# --- pristine inherit: a row with no last_change takes the legacy switches --
{
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local $ENV{'JAWNOS_TEST_CALLS'} = '';
	$reset->();
	my $own = { alpha => { toggle => 'off', interval => 60 }, beta => { toggle => 'off', interval => 30 } };
	my $defs = { alpha => { toggle => 'off', interval => 60 }, beta => { toggle => 'off', interval => 30 } };
	my $legacy = { alpha => { toggle => 'on', interval => 90 }, beta => { toggle => 'on', interval => 45 } };
	my ($ran, $changed) = adopt_row($own, { defaults => $defs, legacy => $legacy, now => 888 });
	is($ran, 1, 'pristine inherit: the core ran');
	is($changed, 1, 'pristine inherit: the row changed');
	is($own->{'alpha'}{'toggle'}, 'on', 'pristine row takes the legacy alpha toggle');
	is($own->{'alpha'}{'interval'}, 90, 'pristine row takes the legacy alpha interval');
	is($own->{'beta'}{'toggle'}, 'on', 'pristine row takes the legacy beta toggle');
	is($own->{'__settings'}{'last_change'}, 888, 'the inherited row is stamped');
	my $own2 = { alpha => { toggle => 'off', interval => 60 } };
	my ($ran2, $changed2) = adopt_row($own2, { defaults => { alpha => { toggle => 'off', interval => 60 } }, now => 999 });
	is($ran2, 1, 'no legacy row: the core still runs the other migrations');
	is($changed2, 0, 'no legacy row: nothing to inherit');
	ok(!$own2->{'__settings'}, 'no legacy row: no last_change stamp');
}

# --- a bad or missing binary falls back to Perl and notes once --------------
{
	local $ENV{'JAWNOS_UTILITY_RUST'} = 'on';
	local $ENV{'JAWNOS_UTILITY_BIN'} = '/no/such/jawn-utility';
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	$reset->();
	my $row = { remote_relay => { group => 'fast', interval => 60 } };
	my ($ran, $changed) = adopt_row($row, { defaults => { fresh => { toggle => 'on' } }, now => 5 });
	is($ran, 0, 'missing binary: adopt_row did not run');
	is($changed, 0, 'missing binary: nothing changed');
	is($row->{'remote_relay'}{'group'}, 'fast', 'missing binary leaves the row for the Perl migration');
	like(join("\n", @{$logs}),
		qr/utility rust core: adopt failed or is missing; using the Perl schedule/,
		'the missing core is noted once for the Perl fallback');
}

# --- the docs section ------------------------------------------------------
my $doc = read_file("$root/docs/rust-utility-controller.md");
like($doc, qr/^## Adoption cutover \(F9\)/m, 'docs/rust-utility-controller.md has the F9 section');

done_testing();
