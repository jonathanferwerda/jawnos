#!/usr/bin/perl
# tests-for: lib/JawnOS/Database/Bootstrap.pm lib/JawnOS/Domain/Key.pm
# covers: jawnql slice 0b (owner-approved sealed-SQLite stopgap). A plaintext
#         SQLite backup/copy is sealed to a house-key .enc artifact; the copied
#         sealed file reveals no SQLite header, schema or row text, the plaintext
#         intermediate is removed, and the artifact unseals with the house/test
#         key back to a readable database. The live WAL file is never sealed in
#         place; the Key.pm wrapper only seals a passed copy and stays opt-in
#         behind misc/database_seal_stopgap (default off).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use RepoSource;
use JawnOS::Database::Bootstrap qw(
    backup_database seal_backup_file unseal_backup_file openssl_path
);

my $root = repo_root();
my $tmp  = tempdir( 'jawnql-stopgap-XXXXXX', TMPDIR => 1, CLEANUP => 1 );

sub _slurp_raw {
    my ($p) = @_;
    open( my $fh, '<:raw', $p ) or return '';
    local $/;
    my $b = <$fh>;
    close $fh;
    return defined $b ? $b : '';
}

# --- a real plaintext SQLite source + backup --------------------------------
my $src = "$tmp/src.db";
require DBI;
my $dbh = DBI->connect( "dbi:SQLite:dbname=$src", '', '',
    { RaiseError => 1, PrintError => 0 } );
my $marker = 'JAWNQL_STOPGAP_PLAINTEXT_MARKER_9f3a2c7e1b';
$dbh->do('CREATE TABLE secrets (id INTEGER PRIMARY KEY, note TEXT)');
$dbh->do( 'INSERT INTO secrets (note) VALUES (?)', undef, $marker );
$dbh->disconnect;

my $copy = "$tmp/copy.db";
my ( $bok, $berr ) = backup_database( $src, $copy );
ok( $bok && -s $copy, 'backup_database writes a plaintext SQLite copy' ) or diag($berr);

my $plain = _slurp_raw($copy);
like( $plain, qr/SQLite format 3/, 'the pre-seal copy is a plaintext SQLite file' );
like( $plain, qr/\Q$marker\E/, 'the pre-seal copy carries the row text' );

SKIP: {
    skip 'POSIX permission bits', 1 if $^O eq 'MSWin32';
    my $mode = ( stat($copy) )[2] & 07777;
    is( $mode, 0600, 'plaintext backup copy is owner-only (0600)' );
}

# --- house-key sealed copy: no plaintext at rest, round-trip restore --------
my $openssl = openssl_path();
if ( !$openssl ) {
    note('openssl unavailable; seal/unseal assertions skipped on this host');
}
else {
    my $key = 'jawnql-stopgap-test-house-key-0123456789abcdef';
    my $enc = "$copy.enc";

    my ( $sok, $serr ) = seal_backup_file( $copy, $enc, $key, 'aes-256-ctr', 1 );
    ok( $sok && -s $enc, 'seal_backup_file writes an encrypted .enc artifact' )
        or diag($serr);
    ok( !-e $copy, 'the plaintext copy is shredded/unlinked after sealing' );

    my $cipher = _slurp_raw($enc);
    unlike( $cipher, qr/SQLite format 3/, 'sealed copy has no SQLite header' );
    unlike( $cipher, qr/\Q$marker\E/, 'sealed copy reveals no row marker text' );
    unlike( $cipher, qr/CREATE TABLE/i, 'sealed copy reveals no schema text' );

    my $restored = "$tmp/restored.db";
    my ( $uok, $uerr ) = unseal_backup_file( $enc, $restored, $key, 'aes-256-ctr' );
    ok( $uok && -s $restored, 'unseal_backup_file restores with the house/test key' )
        or diag($uerr);

    my $dbh2 = DBI->connect( "dbi:SQLite:dbname=$restored", '', '',
        { RaiseError => 1, PrintError => 0 } );
    my ($got) = $dbh2->selectrow_array('select note from secrets');
    is( $got, $marker, 'restored database reads back the sealed row' );
    my ($cnt) = $dbh2->selectrow_array('select count(*) from secrets');
    is( $cnt, 1, 'restored database has the sealed table and row' );
    $dbh2->disconnect;
}

# --- Key.pm house-key wrapper + opt-in setting contract (source-level) ------
# The Domain chunk needs the full subs/DB harness to load, so pin the contract
# the same way t/373-records-backup-shred.t does: against the landed source.
my $key_src = read_file("$root/lib/JawnOS/Domain/Key.pm");
like( $key_src, qr/sub database_stopgap_enabled/, 'Key.pm defines the stopgap setting gate' );
like( $key_src, qr/sub database_seal_copy_stopgap/, 'Key.pm defines the house-key copy seal wrapper' );
like( $key_src, qr/suds_grabber/, 'wrapper resolves the house key via suds_grabber' );
like( $key_src, qr/JawnOS::Database::Bootstrap::seal_backup_file/,
    'wrapper calls the Bootstrap seal primitive' );
like( $key_src, qr/database_seal_stopgap/, 'stopgap is behind the database_seal_stopgap setting' );
like( $key_src, qr/eq 'no'/, 'stopgap enabled by default; explicit 0/off/no opt-out accepted' );
like( $key_src, qr/eq 'off'/, 'stopgap enabled by default; 0/off/no opts out' );

my ($block) = $key_src =~ /(sub database_seal_copy_stopgap\s*\{.*?^\})/ms;
ok( defined $block && length $block, 'seal wrapper block is present' );
unlike( $block, qr/database_path|database_grabber|sqlite:/,
    'wrapper seals a passed copy, never the live database file in place' );

done_testing();
