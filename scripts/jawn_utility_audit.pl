#!/usr/bin/env perl
# jawn_utility_audit.pl - read-only live parity audit of the Perl utility
# controller model against the Rust jawn-utility crate over the stored
# __president/utility_controller setting blob.
#
#   perl scripts/jawn_utility_audit.pl [--db PATH] [--row SIG] [--now MS] [--json]
#
# The stored blob is read through a read-only SQLite connection; the audit never
# writes the database, a setting or a file. The binary resolves like the cutover
# seam in perl/utility_jobs.pl: $ENV{JAWNOS_UTILITY_BIN},
# perl/jawn-utility/jawn-utility, engine/target/release/jawn-utility,
# engine/target/debug/jawn-utility. With no binary it prints skip: and exits 0.
#
# For each machine row it compares:
#   * subs::utility_controller_fingerprint(controls) vs `jawn-utility fingerprint`
#   * subs::batch_pools(row) vs the crate's plan pools
#   * each job's Perl pace and slot (subs::batch_interval, last_run/last_attempt
#     anchor, (int(anchor/period)+1)*period or now, clamped to now + period)
#     vs `jawn-utility plan` interval_seconds/effective_seconds/anchor_ms/due_ms
#
# Exit 0 when every audited row matches, 1 on a mismatch (so a cutover can gate
# on it), 2 on a usage, load or read error.

use strict;
use warnings;

use Cwd qw(getcwd);
use File::Spec;
use File::Temp qw(tempfile);
use FindBin;
use lib "$FindBin::Bin/../lib";
use JawnOS::DB;
use IPC::Open3 qw(open3);
use JSON::PP ();

binmode(STDOUT, ':raw');
binmode(STDERR, ':raw');

my $orig_cwd = getcwd();
my $root = File::Spec->rel2abs("$FindBin::Bin/..");

# The canonical encoder (for comparisons and for recording a value) and the
# plain encoder (for the --json report and the binary's stdin).
my $canon = JSON::PP->new->canonical->utf8->allow_nonref;
my $json_out = JSON::PP->new->canonical->utf8->allow_nonref;

my ($db_arg, $row_filter, $opt_now, $json, $help);
for (my $i = 0; $i < @ARGV; $i++) {
	my $a = $ARGV[$i];
	if ($a eq '--json') { $json = 1; next }
	if ($a eq '--help' || $a eq '-h') { $help = 1; next }
	if ($a eq '--db') { $db_arg = $ARGV[++$i]; next }
	if ($a =~ /^--db=(.+)$/) { $db_arg = $1; next }
	if ($a eq '--row') { $row_filter = $ARGV[++$i]; next }
	if ($a =~ /^--row=(.+)$/) { $row_filter = $1; next }
	if ($a eq '--now') { $opt_now = $ARGV[++$i]; next }
	if ($a =~ /^--now=(.+)$/) { $opt_now = $1; next }
	print STDERR "jawn_utility_audit: unknown option $a\n";
	exit 2;
}
if ($help) {
	print <<'USAGE';
jawn_utility_audit.pl - read-only live parity audit (Perl controller vs jawn-utility)

  perl scripts/jawn_utility_audit.pl [--db PATH] [--row SIG] [--now MS] [--json]

  --db PATH   SQLite database to read (default database/jawnos.db)
  --row SIG   only audit this machine row (signatorial)
  --now MS    epoch milliseconds for the plan due slots (default rightNow())
  --json      print the machine-readable report
  --help      this text

Reads __president/utility_controller read-only (the database is never written),
resolves the binary like the cutover seam ($JAWNOS_UTILITY_BIN,
perl/jawn-utility/jawn-utility, engine/target/{release,debug}/jawn-utility), and
diffs the Perl model against it: the controls fingerprint, the batch pools and
each job's interval/anchor/due. Exits 0 when every row matches (or the binary is
absent, printing skip:), 1 on a mismatch, 2 on a usage, load or read error.
USAGE
	exit 0;
}
if (defined $opt_now && $opt_now !~ /^\d+$/) {
	print STDERR "jawn_utility_audit: --now must be epoch milliseconds\n";
	exit 2;
}

my $db_path = (defined $db_arg && length $db_arg) ? $db_arg : "$root/database/jawnos.db";
$db_path = File::Spec->rel2abs($db_path, $orig_cwd) unless File::Spec->file_name_is_absolute($db_path);

my $fallback_now = defined $opt_now ? 0 + $opt_now : int(time() * 1000);

# A clear skip + exit 0 when the binary (or the stored blob) is absent: nothing
# to compare is not a mismatch.
sub finish_skip {
	my ($msg, $now_value) = @_;
	if ($json) {
		print $json_out->encode({
			db => $db_path,
			now => $now_value,
			skip => $msg,
			rows => [],
			totals => { rows => 0, ok => 0, mismatch => 0, jobs => 0 },
		}), "\n";
	}
	else {
		print "skip: $msg\n";
	}
	exit 0;
}

sub resolve_bin {
	my $env = $ENV{'JAWNOS_UTILITY_BIN'};
	if (defined $env && length $env) {
		return File::Spec->file_name_is_absolute($env) ? $env : File::Spec->rel2abs($env, $orig_cwd);
	}
	for my $rel (
		'perl/jawn-utility/jawn-utility',
		'engine/target/release/jawn-utility',
		'engine/target/debug/jawn-utility',
	) {
		my $path = "$root/$rel";
		return $path if -f $path && -x $path;
	}
	return undef;
}

my $bin = resolve_bin();
if (!defined $bin || !-f $bin || !-x $bin) {
	finish_skip('no jawn-utility binary (set JAWNOS_UTILITY_BIN or build perl/jawn-utility/jawn-utility)', $fallback_now);
}

chdir $root or do {
	print STDERR "jawn_utility_audit: cannot chdir $root: $!\n";
	exit 2;
};
my $loaded = eval { require './perl/subroutines.pl'; 1 };
if (!$loaded) {
	my $err = $@ || 'unknown error';
	$err =~ s/\s+\z//;
	print STDERR "jawn_utility_audit: cannot load the house app from $root ($err)\n";
	exit 2;
}
my $now = defined $opt_now ? 0 + $opt_now : 0 + &subs::rightNow();

if (!-f $db_path) {
	print STDERR "jawn_utility_audit: no database at $db_path\n";
	exit 2;
}
my $adapter = eval { JawnOS::DB->new(dbfile => $db_path) };
my $dbh = $adapter ? $adapter->dbh : undef;
if ($dbh) {
	$dbh->do('PRAGMA query_only = 1');
	$dbh->do('PRAGMA busy_timeout = 2000');
}
if (!$dbh) {
	my $err = $@ || 'unknown error';
	$err =~ s/\s+\z//;
	print STDERR "jawn_utility_audit: cannot open $db_path read-only: $err\n";
	exit 2;
}
my ($raw, $db_err);
eval {
	($raw) = $dbh->selectrow_array(
		'SELECT value FROM settings WHERE app = ? AND setting = ? ORDER BY id DESC LIMIT 1',
		undef, '__president', 'utility_controller');
	1;
} or do {
	$db_err = $@ || 'unknown error';
};
eval { $dbh->disconnect; 1 };
if ($db_err) {
	$db_err =~ s/\s+\z//;
	print STDERR "jawn_utility_audit: cannot read utility_controller from $db_path: $db_err\n";
	exit 2;
}
if (!defined $raw || !length $raw) {
	finish_skip("no __president utility_controller setting in $db_path", $now);
}
my $controls = eval { JSON::PP->new->utf8->decode($raw) };
if ($@ || ref $controls ne 'HASH') {
	print STDERR "jawn_utility_audit: utility_controller is not a JSON object in $db_path\n";
	exit 2;
}

sub rust_call {
	my ($bin_path, $mode, $request) = @_;
	my $input_json = $json_out->encode($request);
	my ($err_fh) = tempfile('jawn-utility-audit-err-XXXXXX', TMPDIR => 1, UNLINK => 1);
	my ($out_text, $status, $pid) = ('', undef, 0);
	my $ran = eval {
		local $SIG{'PIPE'} = 'IGNORE';
		$pid = open3(my $in, my $out, $err_fh, $bin_path, $mode);
		print {$in} $input_json;
		close $in;
		$out_text = do { local $/; <$out> };
		close $out;
		waitpid($pid, 0);
		$status = $?;
		$pid = 0;
		1;
	};
	if (!$ran) {
		if ($pid) { eval { kill 'TERM', $pid }; eval { waitpid($pid, 0) }; }
		my $err = $@ || 'unknown error';
		$err =~ s/\s+\z//;
		return (undef, "cannot run $bin_path $mode: $err");
	}
	my $err_text = '';
	eval { seek($err_fh, 0, 0); local $/; $err_text = $err_fh ? (<$err_fh> // '') : '' };
	$err_text =~ s/\s+\z//;
	if (!defined $status || $status != 0) {
		my $code = defined $status ? ($status >> 8) : -1;
		return (undef, "jawn-utility $mode exited $code" . (length $err_text ? ": $err_text" : ''));
	}
	my $decoded = eval { JSON::PP->new->utf8->decode($out_text) };
	if ($@ || !defined $decoded) {
		return (undef, "jawn-utility $mode returned bad JSON");
	}
	return ($decoded, undef);
}

sub to_num {
	my $v = shift;
	return 0 unless defined $v;
	return 0 unless $v =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	return 0 + $v;
}

sub nums_eq {
	my ($a, $b) = @_;
	return 1 if !defined $a && !defined $b;
	return 0 if !defined $a || !defined $b;
	return (0 + $a) == (0 + $b) ? 1 : 0;
}

sub pool_tuples {
	my ($list) = @_;
	my @out;
	return \@out unless ref $list eq 'ARRAY';
	for my $p (@$list) {
		next unless ref $p eq 'HASH';
		push @out, [
			defined $p->{'id'} ? "$p->{'id'}" : '',
			defined $p->{'label'} ? "$p->{'label'}" : '',
			defined $p->{'seconds'} ? 0 + $p->{'seconds'} : 0,
		];
	}
	return \@out;
}

sub short_val {
	my $v = shift;
	return 'null' unless defined $v;
	my $s = ref $v ? $canon->encode($v) : "$v";
	$s =~ s/\s+/ /g;
	return length($s) > 80 ? substr($s, 0, 77) . '...' : $s;
}

my @sigs = grep { ref $controls->{$_} eq 'HASH' } sort keys %{$controls};
if (defined $row_filter && length $row_filter) {
	@sigs = grep { $_ eq $row_filter } @sigs;
}

my @rows_out;
my @text;
my ($tot_rows, $tot_ok, $tot_mismatch, $tot_jobs) = (0, 0, 0, 0);
push @text, "jawn-utility audit: db=$db_path now=$now";
push @text, "row " . (do { my $l = $row_filter; $l =~ s/[\r\n\t]+/ /g; $l }) . ": absent"
	if defined $row_filter && length $row_filter && !@sigs;

for my $sig (@sigs) {
	my $row = $controls->{$sig};
	my @mismatch;

	# 1. The controls fingerprint, per row so a difference is attributable.
	my $subset = { $sig => $row };
	my $perl_fp = &subs::utility_controller_fingerprint($subset);
	my ($fp_res, $fp_err) = rust_call($bin, 'fingerprint', { controls => $subset });
	if ($fp_err) {
		print STDERR "jawn_utility_audit: $fp_err\n";
		exit 2;
	}
	my $rust_fp = (ref $fp_res eq 'HASH' && defined $fp_res->{'fingerprint'}) ? $fp_res->{'fingerprint'} : '';
	if ($perl_fp ne $rust_fp) {
		push @mismatch, { job => '', field => 'fingerprint', perl => $perl_fp, rust => $rust_fp };
	}

	# 2. Pools and per-job schedule from the plan for --now.
	my ($plan, $plan_err) = rust_call($bin, 'plan', {
		controls => { $sig => $row },
		machine => $sig,
		now => $now,
	});
	if ($plan_err) {
		print STDERR "jawn_utility_audit: $plan_err\n";
		exit 2;
	}
	my $perl_pools = pool_tuples(&subs::batch_pools($row));
	my $rust_pools = pool_tuples(ref $plan eq 'HASH' ? $plan->{'pools'} : []);
	if ($canon->encode($perl_pools) ne $canon->encode($rust_pools)) {
		push @mismatch, { job => '', field => 'pools', perl => $perl_pools, rust => $rust_pools };
	}

	my %rust_jobs;
	if (ref $plan eq 'HASH' && ref $plan->{'jobs'} eq 'ARRAY') {
		for my $rj (@{ $plan->{'jobs'} }) {
			next unless ref $rj eq 'HASH' && defined $rj->{'name'};
			$rust_jobs{$rj->{'name'}} = $rj;
		}
	}
	my @perl_jobs = grep { ref $row->{$_} eq 'HASH' } grep { !/^__/ } sort keys %{$row};
	my %seen_perl;
	for my $name (@perl_jobs) {
		$seen_perl{$name} = 1;
		my $u = $row->{$name};
		my $own = to_num($u->{'interval'});
		my $pool_seconds = &subs::batch_interval($row, $name);
		my $effective = defined $pool_seconds ? (0 + $pool_seconds) : $own;
		my $last_run = to_num($u->{'last_run'});
		my $last_attempt = to_num($u->{'last_attempt'});
		my $anchor = $last_attempt > $last_run ? $last_attempt : $last_run;
		my $due_ms;
		if ($effective > 0) {
			my $period = $effective * 1000;
			$due_ms = $anchor > 0 ? (int($anchor / $period) + 1) * $period : $now;
			# A clock stepped backwards must not park a job longer than its
			# interval; the runner and the Rust plan both clamp it to now.
			$due_ms = $now if $due_ms > $now + $period;
		}
		else {
			$due_ms = $now;
		}
		my $rj = $rust_jobs{$name};
		if (!$rj) {
			push @mismatch, { job => $name, field => 'job', perl => 'present', rust => undef };
			next;
		}
		push @mismatch, { job => $name, field => 'interval_seconds', perl => $own, rust => $rj->{'interval_seconds'} }
			unless nums_eq($own, $rj->{'interval_seconds'});
		push @mismatch, { job => $name, field => 'effective_seconds', perl => $effective, rust => $rj->{'effective_seconds'} }
			unless nums_eq($effective, $rj->{'effective_seconds'});
		push @mismatch, { job => $name, field => 'anchor_ms', perl => $anchor, rust => $rj->{'anchor_ms'} }
			unless nums_eq($anchor, $rj->{'anchor_ms'});
		push @mismatch, { job => $name, field => 'due_ms', perl => $due_ms, rust => $rj->{'due_ms'} }
			unless nums_eq($due_ms, $rj->{'due_ms'});
	}
	for my $name (sort keys %rust_jobs) {
		next if $seen_perl{$name};
		push @mismatch, { job => $name, field => 'job', perl => undef, rust => 'present' };
	}

	my $jobs_n = scalar(@perl_jobs);
	my $ok = @mismatch ? 0 : 1;
	$tot_rows++;
	$tot_ok += $ok;
	$tot_mismatch += ($ok ? 0 : 1);
	$tot_jobs += $jobs_n;
	push @rows_out, {
		row => $sig,
		ok => ($ok ? JSON::PP::true : JSON::PP::false),
		mismatches => \@mismatch,
		jobs => $jobs_n,
	};
	if (!$json) {
		my $label = $sig;
		$label =~ s/[\r\n\t]+/ /g;
		if ($ok) {
			push @text, "row $label: ok ($jobs_n job(s))";
		}
		else {
			my $first = $mismatch[0];
			my $where = (defined $first->{'job'} && length $first->{'job'})
				? "$first->{'job'}.$first->{'field'}"
				: $first->{'field'};
			push @text, "row $label: mismatch - first $where perl=" . short_val($first->{'perl'})
				. " rust=" . short_val($first->{'rust'}) . " (" . scalar(@mismatch) . " mismatch(es))";
		}
	}
}

if ($json) {
	print $json_out->encode({
		db => $db_path,
		now => $now,
		rows => \@rows_out,
		totals => { rows => $tot_rows, ok => $tot_ok, mismatch => $tot_mismatch, jobs => $tot_jobs },
	}), "\n";
}
else {
	print "$_\n" for @text;
	print "totals: rows=$tot_rows ok=$tot_ok mismatch=$tot_mismatch jobs=$tot_jobs\n";
}
exit($tot_mismatch ? 1 : 0);
