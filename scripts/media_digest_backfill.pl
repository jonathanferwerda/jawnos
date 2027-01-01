#!/usr/bin/env perl
# media_digest_backfill.pl - file historic music appointments by content digest.
#
#   perl scripts/media_digest_backfill.pl                 dry run: list what would change
#   perl scripts/media_digest_backfill.pl --apply         merge the digest into each row
#   perl scripts/media_digest_backfill.pl --db PATH       another database file
#
# Why: play statistics (the Search app's Media tab) group plays by the
# content digest stored in the appointment's data JSON, so a track's count
# follows it across moves. Plays recorded before the digest existed carry
# none, so they group by the path they were played at. This pass computes
# the digest of the file each historic source='music' row names - while it
# still sits there - and merges it into data, preserving any keys already
# there. Rows whose file is gone, empty or '[]' are reported and left
# alone: no bytes, no digest.
#
# The digest arithmetic is music_media_digest's (lib/JawnOS/Domain/Intro.pm):
# size plus the hashes of the first and last quarter-megabyte, truncated.
# It is repeated here because this is a standalone script, like
# thumbs_hidden.pl, and must produce exactly the server's digests.
#
# Changed rows get a fresh server_time so the merge reaches the other
# machines on the next sync instead of sitting under the old row version.
# A backup of the database is taken first (--no-backup skips it).
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JawnOS::DB;
use Digest::SHA qw(sha1_hex);
use JSON::PP ();

my ($apply, $no_backup, $db_file) = (0, 0, 'database/jawnos.db');
for (my $i = 0; $i < @ARGV; $i++) {
	my $a = $ARGV[$i];
	$apply = 1 if $a eq '--apply';
	$no_backup = 1 if $a eq '--no-backup';
	$db_file = $ARGV[++$i] if $a eq '--db' && defined $ARGV[$i + 1];
	if ($a eq '--help' || $a eq '-h') {
		print "usage: perl scripts/media_digest_backfill.pl [--apply] [--no-backup] [--db PATH]\n";
		exit 0;
	}
}
die "no database at $db_file\n" unless -f $db_file;

sub media_digest_backfill_digest {
	my ($file) = @_;
	return '' unless defined $file && length $file && !ref $file;
	my @stat = stat($file);
	return '' unless @stat && -f _;
	my $span = 256 * 1024;
	my $size = $stat[7] + 0;
	open(my $fh, '<:raw', $file) or return '';
	my $head = '';
	my $n = read($fh, $head, $span);
	$head = '' unless defined $n && $n > 0;
	my $tail = '';
	my $offset = $size > $span ? $size - $span : 0;
	if (seek($fh, $offset, 0)) {
		my $m = read($fh, $tail, $span);
		$tail = '' unless defined $m && $m > 0;
	}
	close $fh;
	return substr(sha1_hex(join("\0", 'm2', $size, sha1_hex($head), sha1_hex($tail))), 0, 25);
}

my $adapter = eval { JawnOS::DB->new(dbfile => $db_file) };
die "cannot open $db_file: " . ($@ || 'unknown error') . "\n" unless $adapter;
my $dbh = $adapter->dbh;
$dbh->do('PRAGMA busy_timeout = 30000');

if ($apply && !$no_backup) {
	my $stamp = time;
	my $backup = ($ENV{'HOME'} || '.') . "/jawnos-media-digest-backfill-$stamp.db";
	my $ok = eval { $dbh->sqlite_backup_to_file($backup); 1 };
	# Fallback without the sqlite3 binary (slice 9): VACUUM INTO writes
	# the same copy through this handle.
	if (!$ok) { eval { $dbh->do('VACUUM INTO ' . $dbh->quote($backup)); 1 } }
	die "could not take a database backup at $backup\n" unless -s $backup;
	print "backup: $backup\n";
}

my $json = JSON::PP->new->canonical(1);
my $rows = $dbh->selectall_arrayref(
	"select uuid, app, file, data from appointments where source = 'music' order by timestamp",
	{ Slice => {} },
);

my (%digest_for, $changed, $already, $missing, $unfiled, $undecodable) = ((), 0, 0, 0, 0, 0);
my $now = int(time * 1000);
$dbh->begin_work if $apply;
my $update = $dbh->prepare('update appointments set data = ?, server_time = ? where uuid = ?');
foreach my $row (@{$rows}) {
	my $data = {};
	if (defined $row->{'data'} && length $row->{'data'}) {
		my $decoded = eval { $json->decode($row->{'data'}) };
		if ($@ || ref $decoded ne 'HASH') {
			$undecodable++;
			print "skip  undecodable data: $row->{'app'} ($row->{'uuid'})\n";
			next;
		}
		$data = $decoded;
	}
	if (length($data->{'digest'} // '')) {
		$already++;
		next;
	}
	my $file = $row->{'file'} // '';
	if (!length $file || $file eq '[]') {
		$unfiled++;
		next;
	}
	$digest_for{$file} = media_digest_backfill_digest($file) unless exists $digest_for{$file};
	my $digest = $digest_for{$file};
	if (!length $digest) {
		$missing++;
		print "skip  no bytes at $file: $row->{'app'}\n";
		next;
	}
	$data->{'digest'} = $digest;
	printf "%s %s  %s\n", ($apply ? 'file ' : 'would file'), $digest, $file;
	$changed++;
	$update->execute($json->encode($data), $now, $row->{'uuid'}) if $apply;
}
$dbh->commit if $apply;
$dbh->disconnect;

printf "rows: %d to file, %d already filed, %d with no bytes, %d with no file, %d undecodable\n",
	$changed, $already, $missing, $unfiled, $undecodable;
print "\ndry run - nothing changed; add --apply\n" unless $apply;
