# tests-for: scripts/jawnql_usability.pl
# covers:    jawnql usability matrix (job 00001312): the harness' probe matrix
#            declaration, its --help/--json/--check contract, the --check
#            accounting rule (every non-pass probe names its gap job, a
#            declared gap that now passes is stale) and a live full run when a
#            jawnql engine binary is available on this host.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/jawnql_usability.pl";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

ok(-f $script, 'the usability harness script exists');
my $src = slurp($script);
like($src, qr/schema\s+=>\s+'jawnql-usability\/1'/, 'the report schema is pinned');
like($src, qr/^my \@PROBES = \(/m, 'the probe matrix is declared');
like($src, qr/--check\b.*fail/m, 'the --check accounting contract is documented');
like($src, qr/sub store_write_results/, 'the store-path writes pass is pinned (bench --writes dml/group-commit)');
like($src, qr/sub realpath_results/, 'the real JawnOS paths pass is pinned (jawnqld + DBD::JawnQL + JawnOS::DB + Minion)');
like($src, qr/sub maintenance_results/, 'the maintenance matrix pass is pinned (store check/compact/backup/restore/rekey + daemon health/backup/restore)');
like($src, qr/name => 'standalone_values',\s*\n\s*sql => q\{VALUES \(1, 'a'\), \(2, 'b'\)\} \},/, 'the standalone VALUES probe is declared with no gap job (job 00001417)');
like($src, qr/store-\$n\.jawnql/, 'the backup retention probe runs snapshot files with --keep and checks pruning (job 00001363)');
like($src, qr/maint_backup_retention/, 'the backup retention probe is pinned');
like($src, qr/sub sync_results/, 'the sync/replication pass is pinned (two peer-mode daemons, change replication, peer envelope client)');
like($src, qr/realpath_daemon_opens_imported_store/, 'a real-path probe is pinned');
like($src, qr/alarm \$timeout/, 'the bench write pass has a bounded timeout guard');
like($src, qr/gap\s+=>\s+'00001288'/, 'a declared gap job is pinned (recursive CTE)');
like($src, qr/name => 'limit_minus_one_offset',/, 'the LIMIT -1 OFFSET probe is declared (job 00001282 landed, no gap job)');
like($src, qr/name => 'scalar_two_arg_max_min',/, 'the scalar two-arg max/min probe is declared (job 00001293 landed, no gap job)');
unlike($src, qr/gap\s+=>\s+'00001292'/, 'landed job 00001292 (OR REPLACE/IGNORE, RETURNING) is not a stale gap annotation');
unlike($src, qr/gap\s+=>\s+'00001294'/, 'landed standalone VALUES lowering job 00001294 is not a stale gap annotation');
unlike($src, qr/gap\s+=>\s+'00001295'/, 'landed job 00001295 (INSERT ... SELECT/DEFAULT VALUES) is not a stale gap annotation');
unlike($src, qr/realpath_daemon_opens_imported_store\s*=>\s*'00001355'/, 'landed realpath import-serve gap 00001355 is not a stale annotation');
unlike($src, qr/realpath_jawnos_db_select_builder\s*=>\s*'00001352'/, 'landed select-builder gap 00001352 is not a stale annotation');
unlike($src, qr/realpath_minion_enqueue\s*=>\s*'00001312'/, 'the passing Minion real-path probe carries no stale gap annotation');
unlike($src, qr/gap\s+=>\s+'00001417'/, 'the resolved standalone VALUES ROW_EXPORT_PENDING gap 00001417 is not a stale annotation');
like($src, qr/my \$REAL_CLIENT = <<'CLIENT';\nuse strict;\nuse warnings;\nuse utf8;\nbinmode\(STDOUT, ':encoding\(UTF-8\)'\);/, 'the embedded real-path client has a UTF-8 output layer');
like($src, qr/name => 'pragma_integrity_check',/, 'the read-side PRAGMA integrity_check probe is declared (job 00001339)');
like($src, qr/name => 'pragma_foreign_keys',/, 'the read-side PRAGMA foreign_keys probe is declared (job 00001339)');
like($src, qr/tooling => '`jawnql store check` \/ `jawnql doctor`'/, 'the integrity_check probe names the store tooling replacement');
like($src, qr/\$p->\{tooling\}/, 'a maintenance PRAGMA probe records the expected tooling refusal');
like($src, qr/\$r\{status\} eq 'tooling'/, 'the tooling refusal is accounted for without a gap job');
like($src, qr/refused => 'CREATE TRIGGER refused by design/, 'the trigger probe is a documented refusal (job 00001340)');
like($src, qr/allowed non-pass answers|declares the gap job/,
	'the harness documents that every non-pass probe names its gap job');

sub run_script {
	my (@args) = @_;
	my ($in, $out, $err);
	$err = gensym;
	my $pid = open3($in, $out, $err, $^X, $script, @args);
	close $in if $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	close $out if $out;
	close $err if $err;
	waitpid $pid, 0;
	return ($? >> 8, $stdout // '', $stderr // '');
}

my ($code, $out, $err) = run_script('--help');
is($code, 0, '--help exits 0');
like($out, qr/--check/, '--help documents --check');
like($out, qr/--only CATEGORY/, '--help documents --only');

my @engines = grep { defined $_ && -f $_ && -x $_ } (
	$ENV{'JAWNQL_BIN'},
	"$root/engine/target/release/jawnql",
	"$root/engine/target/debug/jawnql",
	"$root/perl/jawnql/jawnql",
);
my %allowed = map { $_ => 1 } qw(
	pass pass_allowed pass_rows gap error diff write_path refused unavailable golden_error tooling
);

SKIP: {
	skip 'no jawnql engine binary on this host', 22 unless @engines;
	my $bin = $engines[0];
	($code, $out, $err) = run_script('--jawnql-bin', $bin, '--json', '--check');
	is($code, 0, 'full matrix --check exits 0 with the engine') or diag($err);
	my $rep = eval { JSON::PP->new->decode($out) };
	ok(ref $rep eq 'HASH', '--json prints a report document');
	is($rep->{schema}, 'jawnql-usability/1', 'the report schema is jawnql-usability/1');
	cmp_ok(scalar @{ $rep->{results} || [] }, '>=', 50, 'the full matrix ran at least 50 probes');
	ok(scalar @{ $rep->{unaccounted} || [] } == 0, 'no unaccounted failure in the full matrix')
		or diag(join('; ', @{ $rep->{unaccounted} || [] }));
	ok(scalar @{ $rep->{stale_gaps} || [] } == 0, 'no stale gap job declaration in the full matrix')
		or diag(join('; ', @{ $rep->{stale_gaps} || [] }));
	my @bad = grep { !$allowed{ $_->{status} // '' } || !length($_->{name} // '') || !length($_->{sql} // '') }
		@{ $rep->{results} || [] };
	is(scalar @bad, 0, 'every probe result carries name, sql and a known status');
	my @pass = grep { $_->{status} =~ /^pass/ } @{ $rep->{results} || [] };
	cmp_ok(scalar @pass, '>=', 30, 'at least 30 read/catalog probes pass on the engine');
	my @store = grep { $_->{store_write} } @{ $rep->{results} || [] };
	cmp_ok(scalar @store, '>=', 7, 'the store-path writes pass reported its 7 probes');
	my @store_pass = grep { $_->{status} eq 'pass' } @store;
	cmp_ok(scalar @store_pass, '>=', 7, 'the verified store DML shapes and group-commit measurements pass');
	my @gaps = grep { $_->{status} eq 'gap' || $_->{status} eq 'diff' || $_->{status} eq 'error' } @{ $rep->{results} || [] };
	my @missing_gap = grep { !defined $_->{gap} } @gaps;
	ok(scalar @missing_gap == 0, 'every gap/diff/error probe names the gap job that owns it');
	my @rp = grep { $_->{realpath} } @{ $rep->{results} || [] };
	is(scalar @rp, 12, 'the real JawnOS paths pass reported its 12 probes');
	my @rp_ran = grep { $_->{status} ne 'unavailable' } @rp;
	my @rp_pass = grep { $_->{status} eq 'pass' } @rp;
	my @rp_nogap = grep { $_->{status} ne 'pass' && $_->{status} ne 'unavailable' && !defined $_->{gap} } @rp;
	if (@rp_ran) {
		cmp_ok(scalar @rp_pass, '>=', 6, 'at least 6 real JawnOS path probes pass on the real daemon');
		is(scalar @rp_nogap, 0, 'every failing real-path probe names its gap job')
			or diag(join('; ', map { $_->{name} . ':' . $_->{status} } @rp_nogap));
	} else {
		pass('real-path probes unavailable (no jawnql/jawnqld binary on this host)');
		pass('real-path gap accounting skipped (no engine binary)');
	}
	my @mt = grep { $_->{maintenance} } @{ $rep->{results} || [] };
	is(scalar @mt, 13, 'the maintenance matrix pass reported its 13 probes');
	my @mt_ran = grep { $_->{status} ne 'unavailable' } @mt;
	my @mt_pass = grep { $_->{status} eq 'pass' } @mt;
	my @mt_nogap = grep { $_->{status} ne 'pass' && $_->{status} ne 'unavailable' && !defined $_->{gap} } @mt;
	if (@mt_ran) {
		cmp_ok(scalar @mt_pass, '>=', 12, 'at least 12 maintenance probes pass (store ops, doctor/verify, daemon backup/restore, DBD funcs, peer start)');
		is(scalar @mt_nogap, 0, 'every failing maintenance probe names its gap job')
			or diag(join('; ', map { $_->{name} . ':' . $_->{status} } @mt_nogap));
	} else {
		pass('maintenance probes unavailable (no jawnql/jawnqld binary on this host)');
		pass('maintenance gap accounting skipped (no engine binary)');
	}
	my @sy = grep { $_->{sync} } @{ $rep->{results} || [] };
	is(scalar @sy, 3, 'the sync/replication pass reported its 3 probes');
	my @sy_ran = grep { $_->{status} ne 'unavailable' } @sy;
	my @sy_pass = grep { $_->{status} eq 'pass' } @sy;
	my @sy_nogap = grep { $_->{status} ne 'pass' && $_->{status} ne 'unavailable' && !defined $_->{gap} } @sy;
	if (@sy_ran) {
		cmp_ok(scalar @sy_pass, '>=', 1, 'at least the two-daemon peer-mode start passes');
		is(scalar @sy_nogap, 0, 'every failing sync/replication probe names its gap job')
			or diag(join('; ', map { $_->{name} . ':' . $_->{status} } @sy_nogap));
	} else {
		pass('sync probes unavailable (no jawnql/jawnqld binary on this host)');
		pass('sync gap accounting skipped (no engine binary)');
	}
}

done_testing();
