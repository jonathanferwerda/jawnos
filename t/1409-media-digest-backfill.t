# tests-for: scripts/media_digest_backfill.pl
# covers: the historic-play digest backfill merges the server's content
# digest into appointment data (preserving other keys), is a dry run by
# default, is idempotent, and leaves rows with no bytes or no file alone.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use DBI;
use Digest::SHA qw(sha1_hex);
use JSON::PP ();

use RepoSource;

my $root = repo_root();
my $script = "$root/scripts/media_digest_backfill.pl";
my $dir = tempdir(CLEANUP => 1);

# a media file with known bytes, in the shape a play would name
my $media = "$dir/track one.mp4";
write_file($media, ('x' x 700000) . 'tail');

# the temp database: the appointments columns the script reads and writes
my $db_file = "$dir/test.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do('create table appointments (uuid text, app text, timestamp text, type text, source text, file text, data text, server_time text)');
my $insert = $dbh->prepare('insert into appointments (uuid, app, timestamp, type, source, file, data, server_time) values (?,?,?,?,?,?,?,?)');
$insert->execute('u1', 'some_track', '1000', 'stop', 'music', $media, '', '111');
$insert->execute('u2', 'some_track', '2000', 'stop', 'music', $media, '{"pos_s":42}', '222');
$insert->execute('u3', 'gone_track', '3000', 'stop', 'music', "$dir/nope.mp4", '', '333');
$insert->execute('u4', 'fileless_track', '4000', 'stop', 'music', '[]', '', '444');
$insert->execute('u5', 'already_track', '5000', 'stop', 'music', $media, '{"digest":"keptdigestkeptdigest12"}', '555');
$insert->execute('u6', 'manual_track', '6000', 'stop', '', $media, '', '666');
$dbh->disconnect;

sub run_script {
	my (@args) = @_;
	my $out = `perl "$script" --db "$db_file" @args 2>&1`;
	return ($out, $? >> 8);
}

sub row_data {
	my ($uuid) = @_;
	my $dbh2 = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1 });
	my ($data, $stamp) = $dbh2->selectrow_array('select data, server_time from appointments where uuid = ?', undef, $uuid);
	$dbh2->disconnect;
	return ($data, $stamp);
}

# the server's digest arithmetic, recomputed here (Domain/Intro.pm)
sub expected_digest {
	my ($file) = @_;
	my @stat = stat($file);
	my $span = 256 * 1024;
	my $size = $stat[7] + 0;
	open(my $fh, '<:raw', $file) or die $!;
	my $head = '';
	read($fh, $head, $span);
	my $tail = '';
	if (seek($fh, $size > $span ? $size - $span : 0, 0)) { read($fh, $tail, $span); }
	close $fh;
	return substr(sha1_hex(join("\0", 'm2', $size, sha1_hex($head), sha1_hex($tail))), 0, 25);
}

my $json = JSON::PP->new;

# --- dry run changes nothing ------------------------------------------------
my ($out, $code) = run_script();
is($code, 0, 'the dry run exits cleanly');
like($out, qr/rows: 2 to file, 1 already filed, 1 with no bytes, 1 with no file/,
	'the dry run counts filed, already, missing, fileless (the manual row is not a music row)');
my ($data1, $stamp1) = row_data('u1');
is($data1, '', 'the dry run writes no data');
is($stamp1, '111', 'the dry run stamps nothing');

# --- apply merges the digest, preserves keys --------------------------------
($out, $code) = run_script('--apply', '--no-backup');
is($code, 0, 'the apply run exits cleanly');
my $want = expected_digest($media);
like($want, qr/\A[0-9a-f]{25}\z/, 'the expected digest is the server-truncated sha1');
($data1, $stamp1) = row_data('u1');
is($json->decode($data1)->{'digest'}, $want, 'an empty-data row gains the digest');
ok(length $stamp1 && $stamp1 ne '111', 'a filed row gets a fresh server_time so it syncs');
my ($data2, undef) = row_data('u2');
is($json->decode($data2)->{'digest'}, $want, 'a row with data gains the same digest (a moved file still groups)');
is($json->decode($data2)->{'pos_s'}, 42, 'existing data keys are preserved');
my ($data3, $stamp3) = row_data('u3');
is($data3, '', 'a row whose file is gone is left alone');
is($stamp3, '333', 'a skipped row keeps its server_time');
my ($data5, $stamp5) = row_data('u5');
is($json->decode($data5)->{'digest'}, 'keptdigestkeptdigest12', 'a row already carrying a digest is untouched');
is($stamp5, '555', 'an already-filed row keeps its server_time');
my ($data6, undef) = row_data('u6');
is($data6, '', 'a non-music row is never touched');

# --- a second run is idempotent ---------------------------------------------
my (undef, $stamp1b) = row_data('u1');
($out, $code) = run_script('--apply', '--no-backup');
is($code, 0, 'the second run exits cleanly');
like($out, qr/rows: 0 to file, 3 already filed/, 'the second run files nothing new');
my (undef, $stamp1c) = row_data('u1');
is($stamp1c, $stamp1b, 'the second run restamps nothing');

# --- the digest arithmetic stays the server's --------------------------------
my $src = read_file($script);
like($src, qr/sub media_digest_backfill_digest/, 'the script carries its own digest sub');
like($src, qr/substr\(sha1_hex\(join\("\\0", 'm2', \$size, sha1_hex\(\$head\), sha1_hex\(\$tail\)\)\), 0, 25\)/,
	'the script repeats music_media_digest arithmetic (m2, size, head, tail, 25)');

done_testing();
