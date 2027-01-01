#!/usr/bin/perl
# tests-for: engine/crates/jawnql-chunk/examples/vfs_import_scan.rs engine/crates/jawnql-chunk/tests/vfs_import_scan.rs engine/crates/jawnql-chunk/tests/support/vfs_import.rs scripts/jawnql_vfs_import.pl docs/jawnql.md docs/jawnql-scorecard.md
# covers:    jawnql pooled VFS migration implementation part B (job 00001151):
#            the read-only content-hash import scanner (example + shared support
#            module + crate tests), the Perl root resolver (archive_dir
#            expansion, file-location roots, shunned-machine refusal), the
#            recorded measurement docs, and the crate tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-chunk";
my $script = "$root/scripts/jawnql_vfs_import.pl";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $example = slurp("$crate/examples/vfs_import_scan.rs");
my $crate_test = slurp("$crate/tests/vfs_import_scan.rs");
my $support = slurp("$crate/tests/support/vfs_import.rs");
my $pl = slurp($script);
my $doc = slurp("$root/docs/jawnql.md");
my $scorecard = slurp("$root/docs/jawnql-scorecard.md");

# --- the scanner example / support module -----------------------------------
isnt(length $example, 0, 'the VFS import scanner example exists');
like($example, qr/jawnql-vfs-import-scan\/1/, 'the example prints its scan schema');
like($example, qr/fn run_measure\(/, 'the example carries the measurement pass');
like($example, qr/archive-dir/, 'the example accepts archive_dir roots');
like($example, qr/--shunned/, 'the example accepts a shunned-machine list');
like($example, qr/--checkpoint/, 'the example accepts a checkpoint file');
like($example, qr/--resume/, 'the example supports resume');
isnt(length $support, 0, 'the shared scanner support module exists');
like($support, qr/pub fn local_only_reason\(/, 'the support module carries the local-only skip rule');
like($support, qr/"music", "download", "photo", "document", "video", "scan", "rec"/, 'the support module names the seven location types');
like($support, qr/VFS_MIN_CHUNK: usize = 256 \* 1024/, 'the scanner uses the 1 MiB VFS chunk profile (256 KiB min)');
like($support, qr/VFS_MASK: u64 = 1024 \* 1024 - 1/, 'the scanner uses the 1 MiB VFS chunk profile (mask 0xFFFFF)');
like($support, qr/VFS_MAX_CHUNK: usize = 4 \* 1024 \* 1024/, 'the scanner uses the 1 MiB VFS chunk profile (4 MiB max)');
like($support, qr/put_file_cas\(canonical, data, attrs, 0, machine, mtime_ms\)/, 'a differing hash at the same path commits a CAS conflict copy');
like($support, qr/shunned machine \{\}: import refused \(decision 21\)/, 'a shunned machine import is refused');
like($support, qr/save_checkpoint\(/, 'the scanner checkpoints its per-machine record');

isnt(length $crate_test, 0, 'the scanner crate test exists');
like($crate_test, qr/fn scan_walks_archive_dir_locations_creates_nodes_and_never_touches_sources/, 'a crate test pins the walk, node creation and read-only sources');
like($crate_test, qr/fn scan_dedupes_and_second_pass_is_idempotent/, 'a crate test pins dedupe and the idempotent second pass');
like($crate_test, qr/fn scan_conflict_copy_on_differing_hash_and_cas_revision_on_changed_file/, 'a crate test pins the conflict copy on a differing hash');
like($crate_test, qr/fn scan_checkpoint_resumes_lexicographically_and_rereads_at_most_one_file/, 'a crate test pins checkpoint/resume');
like($crate_test, qr/fn scan_refuses_shunned_machine_import/, 'a crate test pins shunned-machine refusal');
like($crate_test, qr/fn scan_handles_empty_location_and_zero_byte_files/, 'a crate test pins empty locations/zero-byte files');

# --- the Perl root resolver ------------------------------------------------
isnt(length $pl, 0, 'scripts/jawnql_vfs_import.pl exists');
like($pl, qr/jawnql-vfs-import-plan\/1/, 'the resolver prints its plan schema');
like($pl, qr/archive-dir/, 'the resolver accepts archive_dir machine roots');
like($pl, qr/remote_machines/, 'the resolver reads opted-in remote_machines rows');
like($pl, qr/shunned machine/, 'the resolver refuses a shunned machine');
like($pl, qr/PRAGMA query_only = ON/, 'the resolver reads --db read-only');
like($pl, qr/device-scoped misc file-location settings/i, 'the resolver reads device-scoped misc location settings from --db');
like($pl, qr/SELECT device, setting, value FROM settings WHERE app = 'misc'/, 'the resolver queries the misc settings rows read-only');
like($pl, qr/subs::folder_location\(/, 'the resolver resolves each location folder through subs::folder_location');
like($pl, qr/subs::archive_location_for\(/, 'the resolver picks the longest base through subs::archive_location_for');

{
	my $dir = tempdir(CLEANUP => 1);
	mkdir "$dir/archive" or die $!;
	mkdir "$dir/archive/photo" or die $!;
	mkdir "$dir/archive/music" or die $!;
	mkdir "$dir/Pictures" or die $!;
	my $out = `$^X $script --plan --json --archive-dir archive=$dir/archive --location photo=$dir/Pictures --shunned shunnedbox`;
	my $plan = eval { JSON::PP->new->decode($out) };
	ok($plan, 'the resolver plan is JSON') or diag($out);
	is($plan->{schema}, 'jawnql-vfs-import-plan/1', 'plan schema recorded');
	my @roots = map { "$_->{machine}:$_->{location}" } @{ $plan->{roots} };
	is_deeply(\@roots, ['archive:music', 'archive:photo', 'local:photo'],
		'archive_dir expands to its existing location subfolders; a location root stays fixed');
	is_deeply($plan->{shunned}, ['shunnedbox'], 'shunned machine listed in the plan');
	is($plan->{scanner_args}[0], '--archive-dir', 'scanner args carry the archive_dir root');
	like(join(' ', @{ $plan->{scanner_args} }), qr/--shunned shunnedbox/, 'scanner args carry the shunned machine');
	like(join(' ', @{ $plan->{scanner_args} }), qr{--location photo=\Q$dir/Pictures\E}, 'scanner args carry the location root');

	# A shunned archive_dir is refused in the plan and never expanded.
	my $out2 = `$^X $script --plan --json --archive-dir archive=$dir/archive --shunned archive`;
	my $plan2 = eval { JSON::PP->new->decode($out2) };
	ok($plan2, 'shunned plan is JSON');
	is(scalar(@{ $plan2->{refused} }), 1, 'the shunned archive_dir is refused');
	like($plan2->{refused}[0]{error}, qr/shunned machine archive: import refused \(decision 21\)/, 'refusal names decision 21');
	is(scalar(@{ $plan2->{roots} }), 0, 'no root reaches the scanner from a shunned machine');
}

# --db device-scoped misc location settings: the resolver reads the same
# *_location keys misc_setting_list resolves and adds roots without --location.
SKIP: {
	skip 'no DBD::SQLite on this machine', 9 unless eval { require DBI; require DBD::SQLite; 1 };
	my $dir = tempdir(CLEANUP => 1);
	mkdir "$dir/Pictures" or die $!;
	mkdir "$dir/Music" or die $!;
	mkdir "$dir/archive" or die $!;
	mkdir "$dir/archive/photo" or die $!;
	my $db = "$dir/house.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('CREATE TABLE settings (app TEXT, setting TEXT, device TEXT, value TEXT)');
	$dbh->do('CREATE TABLE remote_machines (hostname TEXT, signatorial TEXT, uuid TEXT, mac TEXT, archive_dir TEXT)');
	my $ins = $dbh->prepare('INSERT INTO settings VALUES (?,?,?,?)');
	$ins->execute('misc', 'photo_location', 'signatorial:dev', "$dir/Pictures");
	$ins->execute('misc', 'music_location', 'signatorial:dev', "$dir/Music");
	# A class row repeating the same path dedupes; a null value is skipped.
	$ins->execute('misc', 'photo_location', 'computers', "$dir/Pictures");
	$ins->execute('misc', 'video_location', 'signatorial:dev', 'null');
	$dbh->do("INSERT INTO remote_machines (hostname, signatorial, uuid, mac, archive_dir) VALUES ('archbox', 'sig-arch', 'u1', 'm1', " . $dbh->quote("$dir/archive") . ")");
	$dbh->disconnect;
	my $out = `$^X $script --plan --json --db '$db'`;
	my $plan = eval { JSON::PP->new->decode($out) };
	ok($plan, 'the --db plan is JSON') or diag($out);
	my @roots = sort map { "$_->{location}=$_->{path}" } grep { $_->{device} } @{ $plan->{roots} || [] };
	is_deeply(\@roots, [ "music=$dir/Music", "photo=$dir/Pictures" ],
		'device-scoped location settings resolve to roots (dedupe across devices, null skipped)');
	like(join(' ', @{ $plan->{scanner_args} || [] }), qr{--location photo=\Q$dir/Pictures\E}, 'scanner args carry the settings-derived photo root');
	like(join(' ', @{ $plan->{scanner_args} || [] }), qr{--location music=\Q$dir/Music\E}, 'scanner args carry the settings-derived music root');
	is(scalar(() = join(' ', @{ $plan->{scanner_args} || [] }) =~ /--location photo=/g), 1, 'a duplicated device path yields one --location arg');
	like(join(' ', @{ $plan->{scanner_args} || [] }), qr{--archive-dir archbox=\Q$dir/archive\E}, 'the resolver reads archive_dir machines by hostname');
	is_deeply([ map { "$_->{machine}:$_->{location}" } grep { !$_->{device} } @{ $plan->{roots} || [] } ], ['archbox:photo'], 'the archive machine expands from its real remote_machines columns');
	# Any strong identity (here signatorial) matching a shunned token refuses the row.
	my $out2 = `$^X $script --plan --json --db '$db' --shunned sig-arch`;
	my $plan2 = eval { JSON::PP->new->decode($out2) };
	is(scalar(@{ $plan2->{refused} || [] }), 1, 'a shunned signatorial refuses its archive_dir row');
	like(($plan2->{refused}[0]{error} // ''), qr/shunned machine sig-arch: import refused \(decision 21\)/, 'the refusal names the shunned identity and decision 21');
}

# --- docs / scorecard --------------------------------------------------------
like($doc, qr/Migration implementation part B - read-only import scanner \(2027-01-01, job 00001151\)/,
	'docs/jawnql.md records the migration scanner increment');
like($doc, qr/54\.5% saved/, 'docs/jawnql.md records the storage saved measurement');
like($doc, qr/second full pass.*0 new chunks.*0 new node revisions/s, 'docs/jawnql.md records the idempotent second pass');
like($scorecard, qr/Pooled VFS migration import scanner \(job 00001151\)/, 'docs/jawnql-scorecard.md records the scanner measurement');
like($scorecard, qr/54\.5% saved/, 'the scorecard records the storage saved percent');
like($scorecard, qr/shunned machine archive: import refused/, 'the scorecard records the shunned refusal');

# --- cargo test -----------------------------------------------------------------
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-chunk --test vfs_import_scan 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-chunk --test vfs_import_scan passes') or diag($out);
	like($out, qr/scan_dedupes_and_second_pass_is_idempotent \.\.\. ok/, 'the idempotent second pass crate test passed');
	like($out, qr/scan_refuses_shunned_machine_import \.\.\. ok/, 'the shunned refusal crate test passed');
}

done_testing();
