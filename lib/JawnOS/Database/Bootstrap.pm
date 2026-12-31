#!/usr/bin/perl
package JawnOS::Database::Bootstrap;

# The two ways a house gets its first database, in one place so the setup
# wizard and the app's own first request cannot drift apart:
#
#   seed_from_factory   database/initial.enc -> jawnos.db, through openssl
#   build_from_schema   database/schema.sql  -> jawnos.db, through the
#                       JawnOS::DB adapter (SQLite behind it until cutover)
#
# Nothing here runs `sqlite3` or `tail`. A clean Windows box has neither, and
# the runtime already carries the SQLite driver behind the adapter. The seed's appended cipher note is
# read in Perl and cut off before openssl sees the file: openssl would otherwise
# try to decrypt the note as well.
#
# The domain layer (lib/JawnOS/Domain/Key.pm, subs::database_bootstrap) and
# scripts/jawnos_setup.pl both call these functions. The setup script loads
# before subroutines.pl, which is why the shared code lives in a module rather
# than in a domain sub.

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(
	seed_from_factory build_from_schema backup_database
	seal_backup_file unseal_backup_file
	read_seed seed_cipher openssl_path
);

# The splitter factory_seed.pl appends, and the code it seals the seed under.
# Both are also constants of the shipped seed, not secrets: the seed is an empty
# factory template. Callers may override them for a fixture.
our $DEFAULT_SPLITTER     = '--simple--split--and--whatnot--';
our $DEFAULT_FACTORY_CODE = 'JAWNOS-FACTORY-SEED-v1';

# The cipher the seed is sealed with when its note cannot be read.
our $DEFAULT_CIPHER = 'aes-256-cbc';

sub _splitter {
	my (%opt) = @_;
	my $splitter = $opt{'splitter'};
	return $splitter if defined $splitter && length $splitter;
	return $DEFAULT_SPLITTER;
}

sub _factory_code {
	my (%opt) = @_;
	my $code = $opt{'factory_code'};
	return $code if defined $code && length $code;
	return $DEFAULT_FACTORY_CODE;
}

# The seed is ciphertext followed by the splitter and an encrypted note naming
# the cipher. Read the lot in Perl and cut at the last splitter. Returns the
# ciphertext and the note; a seed with no note is all ciphertext.
sub read_seed {
	my ($seed, %opt) = @_;
	my $splitter = _splitter(%opt);
	open(my $in, '<:raw', $seed) or return;
	my $raw = do { local $/; <$in> };
	close $in;
	return unless defined $raw;
	my $cut = rindex($raw, $splitter);
	return ($raw, '') if $cut < 0;
	return (substr($raw, 0, $cut), substr($raw, $cut + length $splitter));
}

# The cipher named in the seed's note, or undef when the note is absent or
# unreadable. The note is one Crypt::Simple value; only something that looks
# like a cipher name is trusted.
sub _note_cipher {
	my ($note, %opt) = @_;
	return undef unless defined $note && length $note;
	my $plain = eval { _decrypt(_factory_code(%opt), $note) };
	return undef unless defined $plain;
	$plain =~ s/^\s+|\s+$//g;
	return undef unless $plain =~ /^[a-z0-9-]+$/i;
	return $plain;
}

sub seed_cipher {
	my ($seed, %opt) = @_;
	my (undef, $note) = read_seed($seed, %opt);
	return _note_cipher($note, %opt);
}

sub _decrypt {
	my ($secret, $content) = @_;
	require Crypt::Simple;
	no warnings 'once';
	local *encrypt;
	local *decrypt;
	Crypt::Simple->import(passphrase => $secret);
	return decrypt($content);
}

# openssl from PATH, or the copy beside Strawberry Perl on Windows. Returns
# undef rather than dying: the caller falls back to the schema.
sub openssl_path {
	require JawnOS::Platform;
	my $path = JawnOS::Platform::tool_path('openssl');
	return $path if $path;
	my $perl = $^X;
	if ($perl =~ m{^(.*?)[/\\]perl[/\\]bin[/\\]perl(?:\.exe)?$}i) {
		my $candidate = "$1/c/bin/openssl.exe";
		return $candidate if -f $candidate;
	}
	return undef;
}

# Decrypt the factory seed into $db. Returns (1) on success, (0, reason) on a
# failure worth reporting. The note wins over %opt{'standard'} when it names a
# cipher, which is how the setup wizard selected a seed's cipher before.
sub seed_from_factory {
	my ($seed, $db, %opt) = @_;
	return (0, "the seed $seed is missing") unless defined $seed && -e $seed;

	my $openssl = $opt{'openssl'} || openssl_path();
	return (0, 'openssl is not available') unless $openssl;

	my ($ciphertext, $note) = read_seed($seed, %opt);
	return (0, "the seed $seed is unreadable") unless defined $ciphertext && length $ciphertext;

	my $standard = $opt{'standard'} || $DEFAULT_CIPHER;
	my $named = _note_cipher($note, %opt);
	$standard = $named if defined $named && length $named;

	my $tmp = "$db.seed.$$";
	open(my $out, '>:raw', $tmp) or return (0, "cannot write $tmp: $!");
	my $written = print {$out} $ciphertext;
	close $out;
	return (0, "cannot write $tmp") unless $written;

	my $rc = system($openssl, 'enc', '-d',
		'-k', _factory_code(%opt), "-$standard", '-pbkdf2',
		'-in', $tmp, '-out', $db);
	unlink $tmp;
	eval { chmod 0600, $db };
	return (1) if $rc == 0 && -e $db && -s $db > 5000;
	return (0, "openssl could not decrypt the seed with $standard");
}

# Build $db from the shipped schema through the JawnOS::DB adapter (the
# SQLite engine stays behind the adapter until the slice-10 cutover). The
# schema is many statements and has no triggers, which is exactly what
# sqlite_allow_multiple_statements is for. Returns (1) or (0, reason).
sub build_from_schema {
	my ($schema, $db) = @_;
	return (0, "$schema is missing") unless defined $schema && -e $schema;
	open(my $in, '<', $schema) or return (0, "cannot read $schema: $!");
	my $sql_text = do { local $/; <$in> };
	close $in;
	return (0, "$schema is empty") unless defined $sql_text && length $sql_text;

	require JawnOS::DB;
	my $adapter = eval { JawnOS::DB->new(dbfile => $db) };
	return (0, $@ || "cannot open $db") unless $adapter;
	my $dbh = $adapter->dbh;
	return (0, "cannot open $db") unless $dbh;
	eval { $dbh->{RaiseError} = 1 };

	my $ok = eval {
		$dbh->{'sqlite_allow_multiple_statements'} = 1;
		$dbh->do($sql_text);
		1;
	};
	my $error = $@ || '';
	eval { $dbh->disconnect };
	eval { chmod 0600, $db };
	return (1) if $ok && -e $db && -s $db > 5000;
	return (0, $error || 'the schema produced no database');
}

# Copy $source into $dest atomically through SQLite's own backup API, which is
# what `sqlite3 .backup` did. Returns (1) or (0, reason).
sub backup_database {
	my ($source, $dest) = @_;
	return (0, "$source is missing") unless defined $source && -e $source;
	return (0, 'no backup destination') unless defined $dest && length $dest;
	unlink $dest if -e $dest;

	require JawnOS::DB;
	my $adapter = eval { JawnOS::DB->new(dbfile => $source) };
	return (0, $@ || "cannot open $source") unless $adapter;
	my $dbh = $adapter->dbh;
	return (0, "cannot open $source") unless $dbh;
	eval { $dbh->{RaiseError} = 1 };
	my $ok = eval { $dbh->sqlite_backup_to_file($dest); 1 };
	my $error = $@ || '';
	eval { $dbh->disconnect };
	# Plaintext backup copies stay owner-only, like the seed and schema DB.
	eval { chmod 0600, $dest } if $ok;
	return (1) if $ok && -e $dest;
	return (0, $error || "the backup produced no file at $dest");
}

# --- sealed-SQLite stopgap (jawnql slice 0b, owner go-ahead 2026-12-29) ------
# Runtime recovery snapshots already seal to backups/jawnos_<ms>.enc under the
# house key (records_backup_now / openssl_file_crypt). These standalone file
# primitives give the early/no-subs and low-level copy path the same seal: the
# caller supplies the secret (the house key at runtime, the factory code for
# the early seed), so this module never fetches a key itself. The raw openssl
# enc -pbkdf2 layer is the one backup_open_sealed/openssl_file_crypt decrypt, so
# a sealed copy restores with `openssl enc -d -<cipher> -pbkdf2`.
our $STOPGAP_DEFAULT_CIPHER = 'aes-256-ctr';
our %STOPGAP_CIPHER_ALLOWED = map { $_ => 1 } qw(
	aes-256-ctr aes-192-ctr aes-128-ctr
	aes-256-cbc aes-192-cbc aes-128-cbc
);

sub _stopgap_cipher {
	my ($standard) = @_;
	$standard = $STOPGAP_DEFAULT_CIPHER unless defined $standard && length $standard;
	$standard =~ s/^-+//;
	return $STOPGAP_CIPHER_ALLOWED{$standard} ? $standard : undef;
}

# Seal $in_path to $out_path with $secret. Returns (1) or (0, reason). With
# $shred_in, the plaintext input is shredded (then unlinked as a fallback).
sub seal_backup_file {
	my ($in_path, $out_path, $secret, $standard, $shred_in) = @_;
	return (0, "$in_path is missing") unless defined $in_path && -e $in_path;
	return (0, 'no seal destination') unless defined $out_path && length $out_path;
	return (0, 'no seal secret') unless defined $secret && length $secret;
	my $cipher = _stopgap_cipher($standard);
	return (0, "cipher not allowed: $standard") unless $cipher;
	my $openssl = openssl_path();
	return (0, 'openssl is not available') unless $openssl;

	require File::Temp;
	require File::Spec;
	my ($pfh, $ppath) = File::Temp::tempfile('jawnos-seal-pass-XXXXXX',
		DIR => File::Spec->tmpdir, UNLINK => 0);
	return (0, "cannot write passphrase temp: $!") unless $pfh && defined $ppath;
	binmode $pfh;
	print {$pfh} $secret;
	close $pfh;

	# List form (no shell); the passphrase rides a 0600 temp file, never argv.
	my $rc = system($openssl, 'enc', '-e', '-pbkdf2',
		'-pass', 'file:' . $ppath, '-' . $cipher,
		'-in', $in_path, '-out', $out_path);
	unlink $ppath;
	if ($rc != 0 || !-e $out_path || -s $out_path <= 0) {
		unlink $out_path if -e $out_path;
		return (0, 'openssl could not seal the backup');
	}
	eval { chmod 0600, $out_path };
	if ($shred_in) {
		system('shred', '-u', $in_path) if -e $in_path;
		unlink $in_path if -e $in_path;
	}
	return (1);
}

# Unseal a seal_backup_file / openssl_file_crypt artifact to $out_path.
# Returns (1) or (0, reason); a wrong key or cipher fails openssl.
sub unseal_backup_file {
	my ($in_path, $out_path, $secret, $standard) = @_;
	return (0, "$in_path is missing") unless defined $in_path && -e $in_path;
	return (0, 'no unseal destination') unless defined $out_path && length $out_path;
	return (0, 'no unseal secret') unless defined $secret && length $secret;
	my $cipher = _stopgap_cipher($standard);
	return (0, "cipher not allowed: $standard") unless $cipher;
	my $openssl = openssl_path();
	return (0, 'openssl is not available') unless $openssl;

	require File::Temp;
	require File::Spec;
	my ($pfh, $ppath) = File::Temp::tempfile('jawnos-seal-pass-XXXXXX',
		DIR => File::Spec->tmpdir, UNLINK => 0);
	return (0, "cannot write passphrase temp: $!") unless $pfh && defined $ppath;
	binmode $pfh;
	print {$pfh} $secret;
	close $pfh;

	my $rc = system($openssl, 'enc', '-d', '-pbkdf2',
		'-pass', 'file:' . $ppath, '-' . $cipher,
		'-in', $in_path, '-out', $out_path);
	unlink $ppath;
	if ($rc != 0 || !-e $out_path || -s $out_path <= 0) {
		unlink $out_path if -e $out_path;
		return (0, 'openssl could not unseal the backup (wrong key or cipher?)');
	}
	eval { chmod 0600, $out_path };
	return (1);
}

1;
