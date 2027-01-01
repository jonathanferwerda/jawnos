#!/usr/bin/perl
# tests-for: scripts/jawn_utility_audit.pl docs/rust-utility-controller.md
# covers:    Slice F5 - the read-only live parity audit (Perl controller vs
#            jawn-utility) over a temp SQLite fixture: ok/mismatch rows, --json
#            shape, --row filter, exit codes, the absent-binary skip and the
#            database staying byte-for-byte unchanged (plus the real binary
#            when it is built).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use DBI;
use Digest::SHA qw(sha256_hex);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP qw(decode_json encode_json);
use Symbol qw(gensym);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JawnOSTest;

my $root = root();
my $script = "$root/scripts/jawn_utility_audit.pl";
plan skip_all => 'needs the local config.json (seed a worktree with scripts/worktree_seed.pl)'
	unless -f "$root/config.json";
ok(-f $script, 'the audit script exists');

sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $sel = IO::Select->new( $out, $err );
	my ( $stdout, $stderr ) = ( '', '' );
	while ( $sel->count ) {
		my @ready = $sel->can_read(60);
		last unless @ready;
		for my $h (@ready) {
			my $r = sysread( $h, my $chunk, 65536 );
			if ( !defined $r || $r == 0 ) { $sel->remove($h); next }
			if ( fileno($h) == fileno($out) ) { $stdout .= $chunk }
			else { $stderr .= $chunk }
		}
	}
	close $out;
	close $err;
	waitpid( $pid, 0 );
	return ( $? >> 8, $stdout, $stderr );
}

sub run_audit {
	my (@args) = @_;
	return capture( $^X, $script, @args );
}

sub slurp_raw {
	my $path = shift;
	open my $fh, '<:raw', $path or die "open $path: $!";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

my $dir = tempdir( CLEANUP => 1 );
my $db_path = "$dir/audit.db";

sub db_sig {
	my @st = stat($db_path);
	return join( '|', $st[7], $st[9], sha256_hex( slurp_raw($db_path) ) );
}

# --- static promises ----------------------------------------------------------
{
	my $src = read_file($script);
	like( $src, qr/PRAGMA query_only\s*=\s*1/, 'the audit opens the database read-only' );
	like( $src, qr/JAWNOS_UTILITY_BIN/, 'binary resolution honours JAWNOS_UTILITY_BIN' );
	like( $src, qr{perl/jawn-utility/jawn-utility}, 'and names the staged binary path' );
	like( $src, qr/no jawn-utility binary/, 'and prints a clear skip when absent' );
	like( scalar read_file("$root/docs/rust-utility-controller.md"), qr/Live parity audit \(F5\)/,
		'the controller doc carries the F5 section' );
}

# --- the fixture: golden controls in a temp SQLite DB -------------------------
my $golden = decode_json( scalar read_file("$root/engine/crates/jawn-utility/fixtures/golden.json") );
my $controls = $golden->{'controls'};       # { sig1 => row }
my $expected = $golden->{'expected'};
my $now = $golden->{'now'};
my $row2 = decode_json( encode_json( $controls->{'sig1'} ) );
my $all_controls = { sig1 => $controls->{'sig1'}, sig2 => $row2 };

my $dbh = DBI->connect( "dbi:SQLite:dbname=$db_path", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
$dbh->do(q{CREATE TABLE settings (setting VARCHAR(50), value TEXT, timestamp VARCHAR(25), id INTEGER PRIMARY KEY AUTOINCREMENT, app VARCHAR(50), server_time VARCHAR(500), device VARCHAR(255))});
$dbh->do( q{INSERT INTO settings (app, setting, device, value) VALUES (?,?,?,?)},
	undef, '__president', 'utility_controller', 'computer', encode_json($all_controls) );
$dbh->disconnect;

# --- the stub jawn-utility: serves per-machine fingerprint/plan fixture files --
make_path("$dir/stub");
my $stub = "$dir/stub/jawn-utility";
write_file( $stub, <<'STUB' );
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP qw(decode_json encode_json);
my $dir = $ENV{'JAWNOS_AUDIT_STUB_DIR'} or exit 3;
my $mode = $ARGV[0] // 'plan';
local $/;
my $text = <STDIN>;
my $req = ( defined $text && length $text ) ? decode_json($text) : {};
sub safe { my $s = shift; $s =~ s/[^A-Za-z0-9_-]/_/g; return $s }
my $file;
if ( $mode eq 'fingerprint' ) {
	my $controls = ( ref $req eq 'HASH' && ref $req->{'controls'} eq 'HASH' ) ? $req->{'controls'} : $req;
	my ($sig) = sort keys %{$controls};
	$file = "$dir/fp-" . safe( $sig // '' ) . ".json";
	$file = "$dir/fp.json" unless -f $file;
}
elsif ( $mode eq 'plan' ) {
	my $machine = ref $req eq 'HASH' ? ( $req->{'machine'} // '' ) : '';
	$file = "$dir/plan-" . safe($machine) . ".json";
	$file = "$dir/plan.json" unless -f $file;
}
else { exit 2 }
open my $fh, '<', $file or exit 4;
my $out = do { local $/; <$fh> };
close $fh;
print $out;
exit 0;
STUB
chmod( 0755, $stub ) or die "chmod $stub: $!";

my $fp1 = subs::utility_controller_fingerprint( { sig1 => $controls->{'sig1'} } );
my $fp2 = subs::utility_controller_fingerprint( { sig2 => $row2 } );
write_file( "$dir/stub/fp-sig1.json", encode_json( { fingerprint => $fp1 } ) );
write_file( "$dir/stub/fp-sig2.json", encode_json( { fingerprint => $fp2 } ) );

my %plan1 = (
	machine     => 'sig1',
	now         => $now,
	pass_cap    => $golden->{'pass_cap'},
	pools       => $expected->{'pools'},
	jobs        => $expected->{'jobs'},
	selected    => $expected->{'selected'},
	pending     => $expected->{'pending'},
	fingerprint => $expected->{'fingerprint'},
);
write_file( "$dir/stub/plan-sig1.json", encode_json( \%plan1 ) );
my %plan2 = %plan1;
$plan2{'machine'} = 'sig2';
$plan2{'jobs'} = decode_json( encode_json( $expected->{'jobs'} ) );
for my $job ( @{ $plan2{'jobs'} } ) {
	$job->{'due_ms'} = 999999 if $job->{'name'} eq 'beta';
}
write_file( "$dir/stub/plan-sig2.json", encode_json( \%plan2 ) );

my $before = db_sig();

# --- absent binary: skip, exit 0, nothing written -----------------------------
{
	local $ENV{'JAWNOS_UTILITY_BIN'} = "$dir/no-such-jawn-utility";
	my ( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now );
	is( $rc, 0, 'a missing binary exits 0' );
	like( $out, qr/^skip: no jawn-utility binary/m, 'and prints the skip message' );
}
is( db_sig(), $before, 'the absent-binary skip leaves the database unchanged' );

# --- the stub run: sig1 clean, sig2 with one changed field --------------------
{
	local $ENV{'JAWNOS_AUDIT_STUB_DIR'} = "$dir/stub";
	local $ENV{'JAWNOS_UTILITY_BIN'} = $stub;

	# --row sig1 is clean: exit 0, one ok row, five jobs.
	my ( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now, '--row', 'sig1' );
	is( $rc, 0, 'a clean row exits 0' ) or diag( $out . $err );
	like( $out, qr/^row sig1: ok \(5 job\(s\)\)$/m, 'and reports the row ok with its job count' );
	like( $out, qr/^totals: rows=1 ok=1 mismatch=0 jobs=5$/m, 'and the totals' );

	# --row sig2 names the first differing job and field, exit 1.
	( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now, '--row', 'sig2' );
	is( $rc, 1, 'a mismatched row exits 1' );
	like( $out, qr/^row sig2: mismatch - first beta\.due_ms perl=150000 rust=999999/m,
		'and names the first differing job and field' );
	like( $out, qr/^totals: rows=1 ok=0 mismatch=1 jobs=5$/m, 'and counts the mismatch' );

	# Full run: both rows, exit 1.
	( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now );
	is( $rc, 1, 'both rows with one mismatch exit 1' );
	like( $out, qr/^row sig1: ok \(5 job\(s\)\)$/m, 'sig1 is ok in the full run' );
	like( $out, qr/^row sig2: mismatch - first beta\.due_ms/m, 'and sig2 is the mismatch' );
	like( $out, qr/^totals: rows=2 ok=1 mismatch=1 jobs=10$/m, 'with both rows counted' );

	# --json machine form.
	( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now, '--json' );
	is( $rc, 1, '--json keeps the mismatch exit code' );
	my $j = eval { decode_json($out) };
	ok( ref $j eq 'HASH', '--json emits an object' ) or diag( $out . $err );
	is( $j->{'db'}, $db_path, 'the report names the database' );
	is( $j->{'now'}, $now, 'and the now it audited at' );
	is( scalar @{ $j->{'rows'} || [] }, 2, 'with one row entry per machine' );
	my %by_row = map { $_->{'row'} => $_ } @{ $j->{'rows'} || [] };
	ok( $by_row{'sig1'}{'ok'}, 'sig1 is ok in the JSON report' );
	is_deeply( $by_row{'sig1'}{'mismatches'}, [], 'with no mismatches' );
	is( $by_row{'sig1'}{'jobs'}, 5, 'and five jobs audited' );
	ok( !$by_row{'sig2'}{'ok'}, 'sig2 is not ok' );
	is( $by_row{'sig2'}{'mismatches'}[0]{'job'}, 'beta', 'and its first mismatch is beta' );
	is( $by_row{'sig2'}{'mismatches'}[0]{'field'}, 'due_ms', 'on due_ms' );
	is( $by_row{'sig2'}{'mismatches'}[0]{'perl'}, 150000, 'perl due_ms is reported' );
	is( $by_row{'sig2'}{'mismatches'}[0]{'rust'}, 999999, 'and the rust due_ms' );
	is_deeply( $j->{'totals'},
		{ rows => 2, ok => 1, mismatch => 1, jobs => 10 },
		'the totals count rows, ok, mismatch and jobs' );

	# --row for a row the blob does not hold is an empty clean report.
	( $rc, $out, $err ) = run_audit( '--db', $db_path, '--now', $now, '--row', 'nope', '--json' );
	is( $rc, 0, 'an unknown --row exits 0' );
	my $e = eval { decode_json($out) };
	is_deeply( $e->{'totals'}, { rows => 0, ok => 0, mismatch => 0, jobs => 0 },
		'and audits no rows' );
}

is( db_sig(), $before, 'every audit run leaves the database byte-for-byte unchanged' );

# --- the real binary, when it is built ---------------------------------------
my ($real) = grep { -f $_ && -x $_ } (
	"$root/perl/jawn-utility/jawn-utility",
	"$root/engine/target/release/jawn-utility",
	"$root/engine/target/debug/jawn-utility",
);
if ($real) {
	my $clean_db = "$dir/clean.db";
	my $cdbh = DBI->connect( "dbi:SQLite:dbname=$clean_db", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
	$cdbh->do(q{CREATE TABLE settings (setting VARCHAR(50), value TEXT, timestamp VARCHAR(25), id INTEGER PRIMARY KEY AUTOINCREMENT, app VARCHAR(50), server_time VARCHAR(500), device VARCHAR(255))});
	$cdbh->do( q{INSERT INTO settings (app, setting, device, value) VALUES (?,?,?,?)},
		undef, '__president', 'utility_controller', 'computer',
		encode_json( { sig1 => $controls->{'sig1'} } ) );
	$cdbh->disconnect;

	local $ENV{'JAWNOS_UTILITY_BIN'} = $real;
	local $ENV{'JAWNOS_AUDIT_STUB_DIR'};
	delete $ENV{'JAWNOS_AUDIT_STUB_DIR'};
	my ( $rc, $out, $err ) = run_audit( '--db', $clean_db, '--now', $now, '--json' );
	is( $rc, 0, 'the real binary reports the golden fixture clean' ) or diag( $out . $err );
	my $j = eval { decode_json($out) };
	ok( ref $j eq 'HASH', 'the real-binary report is JSON' ) or diag($out);
	is( $j->{'totals'}{'rows'}, 1, 'one row audited against the real binary' );
	is( $j->{'totals'}{'ok'}, 1, 'and it matches' );
	is( $j->{'totals'}{'mismatch'}, 0, 'with no mismatches' );
}
else {
	SKIP: { skip 'real jawn-utility binary not built', 5 }
}

done_testing();
