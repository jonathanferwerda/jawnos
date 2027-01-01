#!/usr/bin/perl
package subs;

# Backup: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $config;
our $database;
our $device;
our $gb;
our $log;
our %m;
our $sync_bucket_band;
our $sync_bucket_low;
our $sync_digest_cache;
our $sync_table_cache;
our $universal_splitter;

# The encrypted SQLite snapshot is the archive / migration / v2 path now. A normal
# delta between peers runs the v3 row stream (`Manager::sync_rows_pull` and the
# `/manager/sync_rows` route), which shares merge_table_rows/merge_finish and never
# builds this temporary database.
#
# A sealed backup is the ciphertext plus its split footer, never the footer
# alone. A failed `openssl enc` used to leave a 96-byte header, which leave()
# then treated as a backup and shredded the database behind it. The restore
# path already refuses a database under 5001 bytes; use the same floor here.
sub backup_sealed_ok($path) {
	return 0 unless defined $path && length $path;
	return 0 unless -e $path && -s $path > 5000;
	return 1;
}

# Backups build a plaintext scratch database in ~/.president/ (see backup_now).
# The normal exits shred it, but a worker killed mid-build - the tree restarts
# on memory pressure, and a full disk kills it the same way - leaves the copy
# behind for good. Sixteen of them (4.5G) had accumulated on the house server
# and filled its disk, which wedged the master: the app could not write its own
# log, so nothing told the person and no restart request could be answered.
# Sweep anything clearly abandoned before the next build. No live build is
# three hours old - a local one takes a minute and a peer export is bounded by
# the ten-minute lock - so this cannot touch a copy still in use.
sub backup_scratch_tidy {
	my $dir = &subs::home('~/.president/');
	return 0 unless -d $dir;
	my $cutoff = time - (3 * 60 * 60);
	my $gone = 0;
	foreach my $f ( glob($dir . '*.sql'), glob($dir . '*.sql-journal'), glob($dir . '*.sql.zst'), glob($dir . '*.sql.gz'), glob($dir . '*.coded'), glob($dir . '*.cipher') ) {
		my @st = stat $f;
		next unless @st && -f _;
		next unless $st[9] < $cutoff;
		unlink $f;
		$gone++ unless -e $f;
	}
	&subs::log_writer('backup scratch tidy: discarded ' . $gone . ' leftover copy(ies)') if $gone;
	return $gone;
}

# ---- compression ------------------------------------------------------------
#
# A snapshot is compressed before it is sealed. Daily snapshots use the fast
# setting; the first snapshot of a week, month or year is the one retention
# keeps, so it is sealed with the strongest setting. zstd is preferred when it
# is installed; gzip is the portable fallback. `none` is still a valid codec,
# so an old snapshot and a machine with neither tool stay readable.

# Find a program on PATH without a shell. Used for zstd/gzip so a path with a
# space can never become a second command.
sub backup_tool_path($name) {
	return undef unless defined $name && length $name;
	foreach my $dir ( split /:/, ($ENV{'PATH'} || '') ) {
		next unless length $dir;
		my $path = $dir . '/' . $name;
		return $path if -x $path;
	}
	return undef;
}

# Compress $in and return ($path, $codec). On any failure return ($in, 'none').
# The caller keeps $in until the sealed archive is written, then shreds both.
sub backup_compress($in, $tier) {
	return ($in, 'none') unless defined $in && length $in && -e $in;
	my $tool = &backup_tool_path('zstd') ? 'zstd' : (&backup_tool_path('gzip') ? 'gzip' : '');
	return ($in, 'none') unless length $tool;
	my $best = (($tier // '') eq 'best') ? 1 : 0;
	my $level = $tool eq 'zstd' ? ($best ? 19 : 1) : ($best ? 9 : 1);
	my $out = $in . ($tool eq 'zstd' ? '.zst' : '.gz');
	unlink $out if -e $out;
	my $ok = 0;
	if ($tool eq 'zstd') {
		$ok = (system('zstd', '-q', '-f', '-T2', '-' . $level, '-o', $out, $in) == 0) ? 1 : 0;
	}
	elsif (open(my $fh, '-|', 'gzip', '-' . $level, '-c', $in)) {
		if (open(my $oh, '>', $out)) {
			binmode $oh;
			my $buffer;
			my $wrote = 0;
			while (read($fh, $buffer, 1048576)) {
				print $oh $buffer or last;
				$wrote += length $buffer;
			}
			close $oh;
			$ok = $wrote > 0 ? 1 : 0;
		}
		my $closed = close $fh;
		$ok = 0 unless $closed;
	}
	$ok = 0 unless $ok && -e $out && -s $out > 0;
	unless ($ok) {
		unlink $out if -e $out;
		return ($in, 'none');
	}
	chmod 0600, $out;
	return ($out, $tool . '-' . $level);
}

# Reverse backup_compress into $out. Returns 1 only when $out holds bytes.
sub backup_decompress($codec, $in, $out) {
	return 0 unless defined $in && length $in && -e $in;
	return 0 unless defined $out && length $out;
	my $tool = ($codec // '') =~ /^([a-z0-9]+)/ ? $1 : 'none';
	if ($tool eq 'none') {
		unlink $out if -e $out && $out ne $in;
		if ($out ne $in) {
			File::Copy::copy($in, $out) or return 0;
		}
		chmod 0600, $out;
		return (-e $out && -s $out > 0) ? 1 : 0;
	}
	unlink $out if -e $out;
	if ($tool eq 'zstd') {
		return 0 unless &backup_tool_path('zstd');
		my $ok = (system('zstd', '-q', '-d', '-f', '-o', $out, $in) == 0) ? 1 : 0;
		chmod 0600, $out if $ok && -e $out;
		return ($ok && -e $out && -s $out > 0) ? 1 : 0;
	}
	if ($tool eq 'gzip') {
		return 0 unless &backup_tool_path('gzip');
		open(my $fh, '-|', 'gzip', '-d', '-c', $in) or return 0;
		open(my $oh, '>', $out) or do { close $fh; return 0; };
		binmode $oh;
		my $buffer;
		my $wrote = 0;
		while (read($fh, $buffer, 1048576)) {
			print $oh $buffer or last;
			$wrote += length $buffer;
		}
		my $closed = close $fh;
		close $oh;
		chmod 0600, $out;
		return ($closed && $wrote > 0 && -e $out) ? 1 : 0;
	}
	return 0;
}

# The codec names in the backup footer. The footer is attacker-controlled when
# it arrives with a peer's snapshot, so only the codecs this build knows are
# accepted. A missing third part is an older, uncompressed backup.
sub backup_codec($secret, $content) {
	return 'none' unless defined $content && length $content;
	$content =~ s/\s+\z//;
	my $codec = &subs::decrypter(undef, $content);
	$codec = &subs::decrypter($secret, $content) unless defined $codec && length $codec;
	return undef unless defined $codec && length $codec;
	return undef unless $codec =~ /\A(?:none|(?:zstd|gzip)-\d{1,2})\z/;
	return $codec;
}

# Shred a temporary that held plaintext or a compressed snapshot.
sub backup_sensitive_remove($path) {
	return 0 unless defined $path && length $path && -e $path;
	my $shred = &backup_shred_tool();
	system($shred, '-u', $path) if $shred ne '';
	unlink $path if -e $path;
	return -e $path ? 0 : 1;
}

# Decrypt and decompress a sealed snapshot into $dest. $legacy_nopad keeps the
# old decrypt flag for an uncompressed archive; a compressed archive was always
# sealed without -nopad, so it decrypts without it.
sub backup_open_sealed($path, $secret, $dest, $legacy_nopad) {
	return 0 unless defined $path && length $path && -e $path;
	return 0 unless defined $dest && length $dest;
	# A failed credential must not leave the previous attempt's database under
	# the destination, where the caller's size check would accept it.
	unlink $dest if $dest ne $path && -e $dest;
	my $tail_command = 'tail -c 1600 ' . &subs::shell_quote($path);
	my $tail = `$tail_command`;
	my @parts = split /\Q$gb::universal_splitter\E/, ($tail // '');
	return 0 unless scalar @parts > 1;
	my $standard_blob = $parts[1] // '';
	$standard_blob =~ s/\s+\z//;
	my $standard = &subs::backup_standard($secret, $standard_blob);
	return 0 unless defined $standard && length $standard;
	my $codec = &backup_codec($secret, $parts[2]);
	return 0 unless defined $codec;
	my $nopad = ($codec eq 'none') ? (($legacy_nopad // 0) ? 1 : 0) : 0;
	# The footer is appended after the ciphertext. Decrypting it as if it were
	# more ciphertext left trailing garbage that SQLite happened to ignore, but
	# a zstd frame does not. Find the footer's start in the tail and copy only
	# the ciphertext before it. The new footer has two separators; an older one
	# has one.
	my @split_at;
	while ($tail =~ /\Q$gb::universal_splitter\E/g) { push @split_at, $-[0]; }
	return 0 unless scalar @split_at;
	my $footer_start = scalar(@split_at) >= 2 ? $split_at[-2] : $split_at[-1];
	my $footer_len = length($tail) - $footer_start;
	my $file_size = -s $path;
	my $cipher_len = $file_size - $footer_len;
	return 0 unless defined $cipher_len && $cipher_len > 0;
	my $dir = &subs::home('~/.president/');
	File::Path::make_path($dir) unless -d $dir;
	my $cipher = $dir . &subs::random_string_creator(20) . '.cipher';
	my $coded = $dir . &subs::random_string_creator(20) . '.coded';
	open(my $cguard, '>>', $cipher) or return 0;
	close $cguard;
	chmod 0600, $cipher;
	open(my $in, '<', $path) or do { unlink $cipher; return 0; };
	binmode $in;
	open(my $out, '>', $cipher) or do { close $in; unlink $cipher; return 0; };
	binmode $out;
	my $left = $cipher_len;
	my $buffer;
	while ($left > 0) {
		my $want = $left > 1048576 ? 1048576 : $left;
		my $read = read($in, $buffer, $want);
		last unless defined $read && $read > 0;
		print $out $buffer or last;
		$left -= $read;
	}
	close $out;
	close $in;
	unless ($left == 0) {
		unlink $cipher;
		return 0;
	}
	open(my $guard, '>>', $coded) or do { unlink $cipher; return 0; };
	close $guard;
	chmod 0600, $coded;
	my $ok = &subs::openssl_file_crypt('d', $standard, $secret, $cipher, $coded, $nopad, 1);
	unlink $cipher;
	unless ($ok && -e $coded && -s $coded > 0) {
		&backup_sensitive_remove($coded);
		return 0;
	}
	my $opened = &backup_decompress($codec, $coded, $dest);
	&backup_sensitive_remove($coded);
	return $opened;
}

# ---- retention --------------------------------------------------------------
#
# The daily tier keeps the newest snapshot of each of the last N days. The
# weekly, monthly and yearly tiers keep the first snapshot of each period: that
# is the one backup_compression_tier sealed with the strongest setting, and it
# gives a stable archive for the period rather than a moving choice.

sub backup_file_stamp($file) {
	return 0 unless defined $file;
	my ($stamp) = $file =~ /_(\d{10,16})\.enc\z/;
	return $stamp + 0 if defined $stamp;
	my @st = stat $file;
	return @st ? $st[9] * 1000 : 0;
}

sub backup_period_keys($stamp) {
	my $ms = (defined $stamp && $stamp =~ /^\d+$/) ? $stamp + 0 : &subs::rightNow();
	my $t = Time::Piece->new(int($ms / 1000));
	my $week = eval { $t->strftime('%G-%V') };
	$week = $t->strftime('%Y-%W') unless defined $week && length $week;
	return {
		day => $t->strftime('%Y-%m-%d'),
		week => $week,
		month => $t->strftime('%Y-%m'),
		year => $t->strftime('%Y')
	};
}

# The first snapshot of a period is the one worth the slow compressor. A backup
# taken later in the same week/month/year is a daily.
sub backup_compression_tier($stamp, $reason) {
	return 'fast' if defined $reason && $reason eq 'remote_update';
	my $keys = &backup_period_keys($stamp);
	my $dir = &subs::backups_dir();
	my ($saw_week, $saw_month, $saw_year) = (0, 0, 0);
	foreach my $file ( glob($dir . '/jawnos_*.enc') ) {
		my $k = &backup_period_keys(&backup_file_stamp($file));
		$saw_week = 1 if $k->{'week'} eq $keys->{'week'};
		$saw_month = 1 if $k->{'month'} eq $keys->{'month'};
		$saw_year = 1 if $k->{'year'} eq $keys->{'year'};
		last if $saw_week && $saw_month && $saw_year;
	}
	return ($saw_week && $saw_month && $saw_year) ? 'fast' : 'best';
}

# Return { keep => [paths], newest => path, daily => n, plan => {...} } for a
# list of dated archives. $tiers is either a number (the daily tier, for older
# callers) or a hash of days/weeks/months/years. The weekly, monthly and yearly
# tiers keep the first snapshot of each period; 0 turns a tier off.
sub backup_retention_keep {
	my ($files, $tiers) = @_;
	my @files = grep { defined $_ && length $_ && -f $_ } @{ $files || [] };
	return { keep => [], newest => undef, daily => 0 } unless @files;
	my $plan = ref $tiers eq 'HASH' ? $tiers : { days => $tiers };
	my $count = sub {
		my ($key, $default) = @_;
		my $value = $plan->{$key};
		return (defined $value && $value =~ /^\d+$/) ? $value + 0 : $default;
	};
	my $limit = $count->('days', 7);
	my $week_limit = $count->('weeks', 4);
	my $month_limit = $count->('months', 12);
	my $year_limit = $count->('years', 3);
	my @newest_first = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) } @files;
	my $newest = $newest_first[0];
	my (%day_seen, @daily);
	if ($limit > 0) {
		foreach my $file (@newest_first) {
			my $k = &backup_period_keys(&backup_file_stamp($file));
			next if $day_seen{ $k->{'day'} }++;
			push @daily, $file;
			last if scalar @daily >= $limit;
		}
	}
	my (@week_order, %week_oldest, @month_order, %month_oldest, @year_order, %year_oldest);
	foreach my $file (reverse @newest_first) {
		my $k = &backup_period_keys(&backup_file_stamp($file));
		if (!exists $week_oldest{ $k->{'week'} }) { $week_oldest{ $k->{'week'} } = $file; push @week_order, $k->{'week'}; }
		if (!exists $month_oldest{ $k->{'month'} }) { $month_oldest{ $k->{'month'} } = $file; push @month_order, $k->{'month'}; }
		if (!exists $year_oldest{ $k->{'year'} }) { $year_oldest{ $k->{'year'} } = $file; push @year_order, $k->{'year'}; }
	}
	my @week_keys = $week_limit > 0
		? (scalar(@week_order) > $week_limit ? @week_order[-$week_limit .. -1] : @week_order)
		: ();
	my @month_keys = $month_limit > 0
		? (scalar(@month_order) > $month_limit ? @month_order[-$month_limit .. -1] : @month_order)
		: ();
	my @year_keys = $year_limit > 0
		? (scalar(@year_order) > $year_limit ? @year_order[-$year_limit .. -1] : @year_order)
		: ();
	my @weekly = map { $week_oldest{$_} } @week_keys;
	my @monthly = map { $month_oldest{$_} } @month_keys;
	my @yearly = map { $year_oldest{$_} } @year_keys;
	my @ordered = ($newest, @yearly, @monthly, @weekly, @daily);
	my %seen;
	@ordered = grep { defined $_ && !$seen{$_}++ } @ordered;
	return {
		keep => \@ordered,
		newest => $newest,
		daily => scalar @daily,
		plan => { days => $limit, weeks => $week_limit, months => $month_limit, years => $year_limit }
	};
}

# ---- the archive card's Backups folder --------------------------------------
#
# The archive root is the mounted drive the person chose in Configure. Backups
# live in <root>/Backups and the controller row allocates a percentage of the
# card to them. The local database/backups set stays the primary; this folder
# is a second medium for the same sealed files.

sub backup_archive_dir {
	# The Controllers storage card writes archive_dir on this machine's
	# remote_machines row, so that row is the first answer. A machine that has no
	# row yet (or a blank cell) falls back to the misc/config archive root.
	my $root;
	my $sig = &subs::signatorial_designer() || '';
	if (length $sig) {
		my $row = eval { &subs::db_select('remote_machines', undef, { signatorial => $sig })->hash };
		$row ||= eval { &subs::db_select('remote_machines', undef, { uuid => $sig })->hash };
		$root = $row->{'archive_dir'} if $row && defined $row->{'archive_dir'} && length $row->{'archive_dir'} && lc($row->{'archive_dir'}) ne 'null';
	}
	$root = eval { &subs::archive_root() } unless defined $root && length $root;
	return undef unless defined $root && length $root && lc($root) ne 'null';
	$root = &subs::home($root);
	$root =~ s{/+$}{} unless $root eq '/';
	return undef unless -d $root;
	return undef unless &subs::archive_card_mounted($root);
	my $dir = $root . '/Backups';
	unless (-d $dir) {
		File::Path::make_path($dir, { mode => 0700 });
	}
	return -d $dir ? $dir : undef;
}

# The percentage of the archive card backups may use. The controller row wins,
# then a misc setting, then ten percent. Zero means no copies on the card; the
# local backups still run.
# The card folder names the machine that wrote it. A card moved from another
# machine must not be offered as a local restore, whatever its path says.
sub backup_archive_owner($dir) {
	return undef unless defined $dir && length $dir;
	my $file = $dir . '/.jawnos_signatorial';
	return undef unless -e $file;
	my $owner = eval { &subs::read_file($file) };
	return undef unless defined $owner && length $owner;
	$owner =~ s/\s+//g;
	return length $owner ? $owner : undef;
}

sub backup_quota_percent {
	my $quota;
	my $sig = &subs::signatorial_designer() || '';
	if (length $sig) {
		my $row = eval { &subs::db_select('remote_machines', undef, { signatorial => $sig })->hash };
		$row ||= eval { &subs::db_select('remote_machines', undef, { uuid => $sig })->hash };
		$quota = $row->{'backup_quota'} if $row;
	}
	unless (defined $quota && length $quota) {
		$quota = eval { &subs::setting_grabber({ app => 'misc', setting => 'backup_quota' }) };
	}
	return 10 unless defined $quota && $quota =~ /^\d{1,3}$/ && $quota <= 100;
	return $quota + 0;
}

sub backup_archive_capacity($dir) {
	return undef unless defined $dir && length $dir && -d $dir;
	open(my $df, '-|', 'df', '-Pk', $dir) or return undef;
	my @lines = <$df>;
	close $df;
	my $line = $lines[1] // '';
	my @fields = split ' ', $line;
	return undef unless scalar @fields >= 2 && $fields[1] =~ /^\d+$/;
	return $fields[1] * 1024;
}

sub backup_archive_usage($dir) {
	return 0 unless defined $dir && length $dir && -d $dir;
	my $sum = 0;
	foreach my $file ( glob($dir . '/jawnos*.enc') ) {
		next unless $file =~ m{/jawnos(?:_\d+)?\.enc\z};
		next unless -f $file;
		$sum += -s $file;
	}
	return $sum;
}

# A short human size for the Enc storage readout.
sub backup_human_bytes($bytes) {
	my $n = (defined $bytes && $bytes =~ /^\d+$/) ? $bytes + 0 : 0;
	my @units = qw/B KB MB GB TB PB/;
	my $i = 0;
	while ($n >= 1024 && $i < $#units) { $n /= 1024; $i++; }
	return $i == 0 ? sprintf('%d B', $n) : sprintf('%.1f %s', $n, $units[$i]);
}

# What the Enc Storage card shows: local snapshot bytes and the card's usage
# against the controller's quota. The owner is included so the panel can say
# when the mounted card belongs to another machine.
sub backup_storage_summary {
	my $local_dir = &subs::backups_dir();
	my $local = 0;
	foreach my $file ( glob($local_dir . '/jawnos*.enc') ) {
		next unless $file =~ m{/jawnos(?:_\d+)?\.enc\z};
		next unless -f $file;
		$local += -s $file;
	}
	my $summary = { local => $local, local_dir => $local_dir, card => undef };
	my $card_dir = &backup_archive_dir();
	return $summary unless $card_dir;
	my $owner = &backup_archive_owner($card_dir);
	my $mine = &subs::signatorial_designer() || '';
	my $foreign = (defined $owner && length $owner && length $mine && $owner ne $mine) ? 1 : 0;
	my $usage = &backup_archive_usage($card_dir);
	my $capacity = &backup_archive_capacity($card_dir);
	my $quota = &backup_quota_percent();
	my $cap = defined $capacity ? int($capacity * $quota / 100) : undef;
	$summary->{'card'} = {
		dir => $card_dir,
		usage => $usage,
		capacity => $capacity,
		quota => $quota,
		cap => $cap,
		owner => $owner,
		foreign => $foreign
	};
	return $summary;
}

# VFS seam for the Backup snapshot paths (list seam job 00001149; mirror
# read/write seam job 00001195): feature-gated off by default. With
# $subs::VFS_MIGRATION_ENABLED (or the misc setting vfs_migration_enabled) and
# a phase-3 VfsClient backend hash in $subs::VFS_MIGRATION_BACKEND carrying
# list/read_file/write_file coderefs, snapshots list from the namespace and a
# card mirror reads/writes through the seam; the direct folder glob and
# File::Copy stay the fallback while VFS is off or the backend fails.
sub backup_vfs_client {
	my $vfs_on = $subs::VFS_MIGRATION_ENABLED;
	$vfs_on = eval { &subs::setting_grabber({ app => 'misc', setting => 'vfs_migration_enabled' }) } || 0 unless defined $vfs_on;
	my $vfs_client = ref($subs::VFS_MIGRATION_BACKEND) eq 'HASH' ? $subs::VFS_MIGRATION_BACKEND : undef;
	return ($vfs_on && $vfs_client ? 1 : 0, $vfs_client);
}

# List snapshots in one namespace through the seam: returns an arrayref of
# existing paths, or undef when the seam is off or answered nothing so the
# caller falls back to the direct folder glob.
sub backup_vfs_list_snapshots($namespace) {
	my ($vfs_on, $vfs_client) = &backup_vfs_client();
	return undef unless $vfs_on && $vfs_client && ref($vfs_client->{'list'}) eq 'CODE';
	my $listed = eval { $vfs_client->{'list'}->({ namespace_path => $namespace, kind => 'backup' }) };
	return undef unless ref $listed eq 'ARRAY';
	my @paths = map { ref $_ eq 'HASH' && defined $_->{'path'} && length $_->{'path'} ? $_->{'path'} : () } @$listed;
	@paths = grep { -f $_ } @paths;
	return @paths ? \@paths : undef;
}

# Copy one sealed archive to the card. Returns 1 when the sealed bytes are in
# place; a missing card or a zero quota is a quiet skip, never a failed backup.
sub backup_mirror_archive($path) {
	return 0 unless defined $path && length $path && -e $path;
	return 0 unless &backup_sealed_ok($path);
	return 0 if &backup_quota_percent() <= 0;
	my $dir = &backup_archive_dir();
	return 0 unless $dir;
	my $owner = &backup_archive_owner($dir);
	my $mine = &subs::signatorial_designer() || '';
	return 0 if defined $owner && length $owner && length $mine && $owner ne $mine;
	my ($name) = $path =~ m{([^/]+)\z};
	return 0 unless defined $name && $name =~ /^jawnos(?:_\d+)?\.enc\z/;
	my $dest = $dir . '/' . $name;
	return 1 if -e $dest && -s $dest == -s $path;
	# Mirror through the VFS seam when it is on: the sealed snapshot is read
	# from the local snapshots namespace and written to the card namespace; the
	# staged File::Copy below stays the fallback (job 00001195).
	my ($vfs_on, $vfs_client) = &backup_vfs_client();
	if ($vfs_on && $vfs_client && ref($vfs_client->{'read_file'}) eq 'CODE' && ref($vfs_client->{'write_file'}) eq 'CODE') {
		my $machine = &subs::machine_name() || 'this';
		my $bytes = eval { $vfs_client->{'read_file'}->({ namespace_path => '/machines/' . $machine . '/Backups/' . $name, path => $path, kind => 'backup' }) };
		if (!$@ && defined $bytes && !ref $bytes) {
			my $wrote = eval { $vfs_client->{'write_file'}->({ namespace_path => '/archive/backup/Backups/' . $name, path => $dest, kind => 'backup', content => $bytes }) };
			return 1 if !$@ && $wrote;
		}
	}
	my $staged = $dest . '.new.' . $$;
	File::Copy::copy($path, $staged) or do { unlink $staged if -e $staged; return 0; };
	chmod 0600, $staged;
	unless (-e $staged && -s $staged == -s $path) {
		unlink $staged;
		return 0;
	}
	unlink $dest if -e $dest;
	unless (rename $staged, $dest) {
		unlink $staged;
		return 0;
	}
	chmod 0600, $dest;
	# Leave the machine's name beside the copies. A card that moves to another
	# machine is refused by backup_path_allowed rather than restored under the
	# wrong identity.
	my $sig = &subs::signatorial_designer() || '';
	my $owner_file = $dir . '/.jawnos_signatorial';
	if (length $sig) {
		my $current = -e $owner_file ? eval { &subs::read_file($owner_file) } : undef;
		$current =~ s/\s+//g if defined $current;
		unless (defined $current && $current eq $sig) {
			&subs::write_file($owner_file, $sig . "\n");
			chmod 0600, $owner_file;
		}
	}
	return 1;
}

# Apply the same GFS plan to the card, then cap the folder at the controller's
# quota. The card copies are mirrors: deleting one never deletes a registry row.
sub backup_archive_prune {
	my $dir = &backup_archive_dir();
	return { enabled => 0, reason => 'no archive folder' } unless $dir;
	my $owner = &backup_archive_owner($dir);
	my $mine = &subs::signatorial_designer() || '';
	return { enabled => 0, reason => 'card belongs to another machine' }
		if defined $owner && length $owner && length $mine && $owner ne $mine;
	my $quota = &backup_quota_percent();
	return { enabled => 0, reason => 'backup quota is off', quota => $quota } if $quota <= 0;
	my $card_list = &backup_vfs_list_snapshots('/archive/backup/Backups');
	my @backups = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) }
		grep { -f $_ } (defined $card_list ? @$card_list : glob($dir . '/jawnos_*.enc'));
	my $tiers = &backup_retention_settings();
	my $plan = &backup_retention_keep(\@backups, $tiers);
	my %keep = map { $_ => 1 } @{ $plan->{'keep'} || [] };
	my $removed = 0;
	foreach my $file (@backups) {
		next if $keep{$file};
		$removed++ if &backup_prune_remove($file);
	}
	my $capacity = &backup_archive_capacity($dir);
	my $cap = defined $capacity ? int($capacity * $quota / 100) : undef;
	my $usage = &backup_archive_usage($dir);
	my $newest = @backups ? $backups[0] : undef;
	if (defined $cap && $usage > $cap) {
		my @oldest = sort { &backup_file_stamp($a) <=> &backup_file_stamp($b) } @backups;
		foreach my $file (@oldest) {
			last if $usage <= $cap;
			next if defined $newest && $file eq $newest;
			next if $file =~ m{/jawnos\.enc\z};
			next unless -e $file;
			my $size = -s $file;
			if (&backup_prune_remove($file)) {
				$usage -= $size;
				$removed++;
			}
		}
	}
	if (defined $cap && $usage > $cap) {
		&subs::log_writer('backup archive: still over quota after pruning (' . $usage . ' > ' . $cap . ')') if $log;
	}
	return {
		enabled => 1,
		quota => $quota,
		capacity => $capacity,
		cap => $cap,
		usage => $usage,
		seen => scalar @backups,
		kept => scalar(grep { -e $_ } keys %keep),
		removed => $removed
	};
}

# ---- a second host or external medium ---------------------------------------
#
# The archive card is one second medium. A machine may also name a folder on a
# second host or a removable disk; the newest sealed file is copied there after
# each local backup, verified by SHA-256, and pruned with the same GFS plan.

sub backup_sha256($path) {
	return undef unless defined $path && length $path && -f $path;
	require Digest::SHA;
	return Digest::SHA->new(256)->addfile($path)->hexdigest;
}

sub backup_offsite_dir {
	my $dir = eval { &subs::setting_grabber({ app => 'misc', setting => 'backup_offsite' }) };
	return undef unless defined $dir && length $dir && lc($dir) ne 'null';
	$dir = &subs::home($dir);
	$dir =~ s{/+$}{} unless $dir eq '/';
	return undef unless -d $dir;
	return $dir;
}

sub backup_offsite_copy($path) {
	return 0 unless defined $path && length $path && -e $path;
	return 0 unless &backup_sealed_ok($path);
	my $dir = &backup_offsite_dir();
	return 0 unless $dir;
	my $archive = &backup_archive_dir();
	return 0 if defined $archive && length $archive && $dir eq $archive;
	my ($name) = $path =~ m{([^/]+)\z};
	return 0 unless defined $name && $name =~ /^jawnos(?:_\d+)?\.enc\z/;
	my $dest = $dir . '/' . $name;
	my $wanted = &backup_sha256($path);
	return 0 unless defined $wanted;
	return 1 if -e $dest && (&backup_sha256($dest) // '') eq $wanted;
	my $staged = $dest . '.new.' . $$;
	File::Copy::copy($path, $staged) or do { unlink $staged if -e $staged; return 0; };
	chmod 0600, $staged;
	unless (-e $staged && (&backup_sha256($staged) // '') eq $wanted) {
		unlink $staged;
		return 0;
	}
	unlink $dest if -e $dest;
	unless (rename $staged, $dest) {
		unlink $staged;
		return 0;
	}
	chmod 0600, $dest;
	return 1;
}

sub backup_offsite_prune {
	my $dir = &backup_offsite_dir();
	return { enabled => 0, reason => 'no offsite folder' } unless $dir;
	my @files = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) }
		grep { -f $_ } glob($dir . '/jawnos_*.enc');
	my $plan = &backup_retention_keep(\@files, &backup_retention_settings());
	my %keep = map { $_ => 1 } @{ $plan->{'keep'} || [] };
	my $removed = 0;
	foreach my $file (@files) {
		next if $keep{$file};
		$removed++ if &backup_prune_remove($file);
	}
	return { enabled => 1, seen => scalar @files, kept => scalar(keys %keep), removed => $removed };
}

# The two folders a restore or merge may name: the local backups and this
# machine's archive card. A path outside both is refused before it is opened.
sub backup_path_allowed($path) {
	return 0 unless defined $path && length $path;
	return 1 if &subs::path_is_within($path, &subs::backups_dir());
	my $archive = &backup_archive_dir();
	if (defined $archive && length $archive && &subs::path_is_within($path, $archive)) {
		my $owner = &backup_archive_owner($archive);
		my $mine = &subs::signatorial_designer() || '';
		return 0 if defined $owner && length $owner && length $mine && $owner ne $mine;
		return 1;
	}
	return 0;
}

# ---- the monthly proof -------------------------------------------------------
#
# A sealed archive is only a backup if it still opens and the database inside
# passes its integrity check. This decrypts to a scratch file, asks the Doctor
# to check it, and removes the scratch. The caller decides how often.

sub backup_verify_file($path, $secret) {
	return { ok => 0, path => $path, error => 'no snapshot' } unless defined $path && length $path && -e $path;
	return { ok => 0, path => $path, error => 'no credential' } unless defined $secret && length $secret;
	my $dir = &subs::home('~/.president/');
	File::Path::make_path($dir) unless -d $dir;
	my $dest = $dir . &subs::random_string_creator(20) . '.verify.db';
	my $opened = &backup_open_sealed($path, $secret, $dest, 0);
	unless ($opened) {
		&backup_sensitive_remove($dest);
		return { ok => 0, path => $path, error => 'could not open the sealed snapshot' };
	}
	my $scan = eval { &subs::doctor_scan($dest) } || {};
	&backup_sensitive_remove($dest);
	&backup_sensitive_remove($dest . '-wal');
	&backup_sensitive_remove($dest . '-shm');
	my $ok = ($scan->{'ok'} && !$scan->{'error'}) ? 1 : 0;
	return {
		ok => $ok,
		path => $path,
		size => (-s $path || 0),
		integrity => $scan->{'integrity'},
		error => $scan->{'error'} || ($ok ? undef : 'integrity check failed')
	};
}

# The newest and the oldest local snapshot, plus the newest card copy. That
# proves both ends of the retained history and the second medium without
# decrypting every monthly archive on a phone.
sub backup_verify_retained {
	my $secret = eval { &subs::suds_grabber() } || '';
	# VFS list seam (job 00001149, mirror seam job 00001195): feature-gated off
	# by default; the direct-folder glob below is the fallback while VFS is off.
	# Snapshots list from the namespace and the card mirror reads/writes through
	# the seam; sealed verification and retention stay.
	my $local_list = &backup_vfs_list_snapshots('/machines/' . (&subs::machine_name() || 'this') . '/Backups');
	my @local = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) }
		grep { -f $_ } (defined $local_list ? @$local_list : glob(&subs::backups_dir() . '/jawnos_*.enc'));
	my @pick;
	push @pick, $local[0] if scalar @local;
	push @pick, $local[-1] if scalar @local > 1;
	my $card = &backup_archive_dir();
	if ($card) {
		my $owner = &backup_archive_owner($card);
		my $mine = &subs::signatorial_designer() || '';
		undef $card if defined $owner && length $owner && length $mine && $owner ne $mine;
	}
	if ($card) {
		my $card_list = &backup_vfs_list_snapshots('/archive/backup/Backups');
		my @copies = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) }
			grep { -f $_ } (defined $card_list ? @$card_list : glob($card . '/jawnos_*.enc'));
		push @pick, $copies[0] if scalar @copies;
	}
	my %seen;
	@pick = grep { defined $_ && !$seen{$_}++ } @pick;
	return { ok => 0, checked => 0, error => 'no snapshots to verify' } unless scalar @pick;
	my @reports = map { &backup_verify_file($_, $secret) } @pick;
	my $ok = scalar(grep { !$_->{'ok'} } @reports) ? 0 : 1;
	return {
		ok => $ok,
		checked => scalar @reports,
		reports => \@reports,
		time => &subs::rightNow()
	};
}

sub backup_now {
	my $c = shift;
	# A shunned identity cannot pull or receive this machine's replication snapshot.
	my $caller_sig = eval { defined $c && ref $c ? ($c->param('signatorial') // '') : '' } // '';
	if (length $caller_sig) {
		my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $caller_sig })->hashes->[0] };
		my %ids = (signatorial => $caller_sig);
		if ($rm) {
			$ids{'uuid'} = $rm->{'uuid'};
			$ids{'peer_uuid'} = $rm->{'uuid'};
			$ids{'machine_uuid'} = $rm->{'uuid'};
			$ids{'mac'} = $rm->{'mac'};
		}
		if (&subs::device_identity_shunned(%ids)) {
			eval { &subs::log_writer('backup export refused: shunned ' . substr($caller_sig, 0, 8)) };
			return { status => 'refused', reason => 'shunned' };
		}
	}
	my $start_time = &subs::rightNow();
	my $uuid = &subs::random_string_creator(25);
	my $auuid = &subs::random_string_creator(12);
	my $reason = $c->param('reason') || 'unknown';
	# A busy or crashed run must not leave its copy to the next one; this is
	# also the only place an abandoned copy is ever reached on a live machine.
	&backup_scratch_tidy();
	unless ($reason eq 'remote_update') {
		my $html = '<h2>Doing backup</h2>';
		&Websocket::send('tab', { yellow => $html, uuid => $auuid });
	}
	return unless $reason ne 'unknown';
	# A puller that can wait for a slow build asks for it asynchronously (async=1).
	# The request returns as soon as the snapshot row exists, and the puller polls
	# backup_status while the build runs. Older pullers never send the flag and
	# keep the synchronous reply, so a mixed house still syncs.
	my $async = ($reason eq 'remote_update' && ($c->param('async') || '') eq '1') ? 1 : 0;
	my $async_child = $gb::backup_async_child ? 1 : 0;
	if ($async && !$async_child) {
		my $snapshot = &subs::random_string_creator(24);
		my $now = &subs::rightNow();
		&subs::db_query('delete from sync_snapshots where cast(updated as integer) < ?', $now - (6 * 60 * 60 * 1000));
		&subs::db_insert('sync_snapshots', {
			uuid => $snapshot,
			caller => ($c->param('signatorial') || ''),
			state => 'building',
			timestamp => $now,
			server_time => $now,
			updated => $now
		}) or return { status => 'failed', error => 'could not record the snapshot' };
		&subs::subprocessor(sub {
			$gb::backup_async_child = 1;
			$gb::backup_async_snapshot = $snapshot;
			my $result = eval { &subs::backup_now($c) };
			my $err = $@;
			if ($err) {
				$err =~ s/\s+/ /g;
				eval { &subs::db_update('sync_snapshots', { state => 'failed', error => substr($err, 0, 500), updated => &subs::rightNow() }, { uuid => $snapshot }) };
				return;
			}
			if (ref $result eq 'HASH' && ($result->{'status'} || '') eq 'busy') {
				eval { &subs::db_update('sync_snapshots', { state => 'busy', error => 'peer was already exporting', updated => &subs::rightNow() }, { uuid => $snapshot }) };
				return;
			}
			if (ref $result eq 'HASH' && $result->{'archive_path'}) {
				# The puller fetches the file, so the inline copy is not needed - and
				# binary bytes through JSON do not survive the trip.
				delete $result->{'raw_data'};
				my $sha = eval { require Digest::SHA; Digest::SHA->new(256)->addfile($result->{'archive_path'})->hexdigest };
				eval { &subs::db_update('sync_snapshots', {
					state => 'ready',
					job => ($result->{'sync_job'} || ''),
					archive_path => $result->{'archive_path'},
					size => $result->{'size'},
					sha256 => $sha,
					result => encode_json($result),
					updated => &subs::rightNow()
				}, { uuid => $snapshot }) };
				return;
			}
			eval { &subs::db_update('sync_snapshots', { state => 'failed', error => 'no snapshot', updated => &subs::rightNow() }, { uuid => $snapshot }) };
		}, { name => 'remote snapshot', fork => 1 });
		return { status => 'building', job => $snapshot, signatorial => ($c->param('signatorial') || '') };
	}
	# A nightly reconciliation makes every peer ask this machine for its last few
	# days at the same moment; each request builds a windowed copy of every table
	# in memory and vacuums it, so a phone gets several of those at once and the
	# OOM killer takes the tree. One remote export at a time, here on the target:
	# a second caller is told to come back on its next tick instead.
	my $backup_lock;
	my $backup_lock_guard;
	if ($reason eq 'remote_update') {
		# Order by the newest row: a snapshot merge can bring another machine's
		# `remote_backup_lock` row (it is not in the durable settings subset, but a
		# full merge copies every table), and a bare scan returns the oldest one.
		# The claim was written to the newest row, so the confirm below must read
		# that same row or every export loses to a phantom rival and answers busy.
		my $held = &subs::db_query('select value,server_time from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', '__president', 'remote_backup_lock')->hashes->[0];
		# The lock value carries the holding worker's pid. This tree restarts every
		# few minutes under memory pressure, so an export's worker is often gone
		# before the export finishes; a lock whose owner is dead is recovered at
		# once instead of wedging every peer's sync for the full age bound. The age
		# bound stays as the fallback for an owner that is alive but hung.
		my ($held_uuid, $held_pid) = split /:/, ($held->{'value'} || ''), 2;
		my $owner_dead = 0;
		$owner_dead = 1 if ($held_pid && $held_pid =~ /^\d+$/ && $held_pid > 1 && !kill(0, $held_pid));
		my $stale = !$held->{'server_time'} || $held->{'server_time'} + (10 * 60 * 1000) < &subs::rightNow() || $owner_dead;
		if (($held->{'value'} || '') ne '' && ($held->{'value'} || '') ne '0' && !$stale) {
			$log->info('remote backup busy; told ' . $c->tx->remote_address . ' to retry') if $log;
			return { status => 'busy', reason => $reason };
		}
		$backup_lock = $auuid . ':' . $$;
		&subs::setting_setter({ app => '__president', setting => 'remote_backup_lock', value => $backup_lock });
		# two workers can pass the check above in the same instant; the last writer
		# keeps the lock and the loser steps aside rather than run a second export
		my $confirm = &subs::db_query('select value from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', '__president', 'remote_backup_lock')->hashes->[0];
		if (($confirm->{'value'} || '') ne $backup_lock) {
			$log->info('remote backup claim lost to another worker; told ' . $c->tx->remote_address . ' to retry') if $log;
			return { status => 'busy', reason => $reason };
		}
		$backup_lock_guard = Jawn::BackupLock->new($backup_lock);
	}
	# The peer's yellow dot watches this export from the other side, but this
	# machine's own dot should say what it is doing too: a serve job and one step
	# per table.
	my ($sync, $job);
	if ($reason eq 'remote_update') {
		$job = &subs::sync_job_start({
			direction => 'serve',
			peer => $c->tx->remote_address,
			phase => 'export',
			note => 'building a snapshot for a peer'
		});
		$sync = Jawn::SyncJob->new($job);
		&subs::sync_job_step($job, 'export', { label => 'export', state => 'running' });
	}
	# Per-table cuts: a table the caller already holds up to a point is exported
	# only above it. No cuts (an older caller) falls back to the legacy window.
	my $cuts = &subs::sync_map_decode($c->param('cuts'));
	# The timestamp names the archive beside the database, so anything but an
	# epoch in digits would move that name - or ride into a shell through it.
	# A missing or malformed value is simply now.
	my $timestamp = $c->param('timestamp') // '';
	$timestamp = &subs::rightNow() unless $timestamp =~ /\A\d{10,16}\z/;
	my $server_time = &subs::rightNow();
	my ($db,$database,$sql) = &subs::database_grabber();
	my $t = localtime;
	my $databaser = $database;
	$databaser =~ s/.db$//gi;
	my $filename = &subs::unformat_name( $databaser );
	$databaser =~ s/_\d+$//;
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";
	my $suds = &subs::session_suds($c) || &subs::suds_grabber();

	my $path = &subs::backups_dir() . '/' . (do { my $n = $databaser; $n =~ s{.*/}{}; $n });
	my $temporary_path = &subs::home('~/.president/') . &subs::random_string_creator() . '.sql';
	# Private from the instant it exists. sqlite3's .backup and the shell's `>`
	# create at 0666 minus the umask, which left a full plaintext copy of the
	# database readable by any local user for the length of the export, and a crash
	# before the shred left it behind. Creating it here fixes the mode, and the
	# chmod also catches a file left by an interrupted run.
	open(my $backup_guard, '>>', $temporary_path);
	close $backup_guard if $backup_guard;
	chmod 0600, $temporary_path;
	my $enc_file = $path . '.enc';
	my $signatorial = &subs::signatorial_designer();
	my $initializer = 1;

	my $size = -s $database;

	my $duration = &subs::rightNow() - $start_time;
#	&appointment_writer($c,{
#		app => 'customs',
#		type => 'backup',
#		timestamp => $timestamp,
#		duration => $duration,
#		file => $path
#	});
	my $warranty = $reason eq 'remote_update' ? &subs::ago_calc('-20m', $timestamp) : &subs::ago_calc(&subs::setting_grabber({ app => 'customs', setting => 'warranty' }) || &subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d', $timestamp);

	my $secret = &subs::decrypter($suds,&subs::db_select('security', ['credential'], { level => 1 })->hash->{credential});

	my $ld_server_time = 0;
	my ($rm,$colour);

	if ($reason eq 'remote_update') {
		$path = &subs::home('~/.president/') . &subs::random_string_creator(21);
		$enc_file = $path . '.enc';

		$rm = &subs::db_select('remote_machines', undef, { signatorial => $c->param('signatorial') })->hashes->[0];
		$rm = &subs::remote_useragent_maker({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}, rm => $rm });
		$colour = $rm->{'data'}->{'manager_colour'};
		my $html = '<h2>Being synced by ' . $rm->{'ip'} || $c->tx->remote_address . '</h2>';
		&Websocket::send('tab', { yellow => $html, uuid => $auuid, colour => $colour });
		# The completed watermark is `remote_upgraded` (remote_update is the
		# in-flight row), and `server_time` is a millisecond stamp: order it as a
		# number. The old string ordering plus the wrong reason left the window at
		# the 20 s fallback, so a peer that had been away re-pulled a tiny slice
		# while one that was up to date looked behind.
		my $last_updated = &subs::db_query('select * from backups where reason=? and recipient = ? and signatorial = ? order by cast(server_time as integer) DESC limit 1', 'remote_upgraded',$c->param('signatorial'), $signatorial)->hashes->[0];
		my $last_update = 10;
		if (($c->param('full') || '') eq '1') {
			# A migration: read the whole table, not a window. Unlike a gimme this
			# is a real reconciliation, so the caller confirms and advances the
			# watermark (remote_upgrade keeps gimme false for full).
			$last_update = 0;
			$ld_server_time = 0;
		}
		elsif (($c->param('gimme') || '') =~ /^\d{10,}$/) {
			# gimme is a millisecond stamp by the time remote_upgrade sends it
			# (ago_calc on this side). A duration string here is a caller bug, and
			# treating it as a timestamp exported the whole table once; ignore it
			# and let the watermark/cold branch decide.
			$last_update = $c->param('gimme');
			$ld_server_time = $last_update;
		}
		elsif ($last_updated->{'server_time'}) {
			$last_update = $last_updated->{'server_time'};
			$ld_server_time = $last_update;
		}
		else {
			# A peer with no watermark is cold. Exporting every table in full is
			# what let one slow tablet hold this machine's single export lock for
			# minutes at a time (appointments and continent are ~110k rows each),
			# while every other peer was told "already exporting". Bound the first
			# pull to the last day: the nightly three-day reconciliation and a
			# manual gimme are how older rows are reached. Every machine already
			# holds the older history; the rows it is missing are recent.
			$last_update = &subs::rightNow() - (24 * 60 * 60 * 1000);
			$ld_server_time = $last_update;
		}
		$ld_server_time = $ld_server_time - 20000;
		my $tables = join ' ', map { $_->[0] } @{ $db->query(q{select name from sqlite_master where type='table' and name not like 'sqlite_%' order by name})->arrays };
		my @tables = sort split ' ', $tables;
		my $schema_file = $temporary_path . '.schema.sql';
		# the statistics and sequence tables are internal: replaying their CREATE is
		# a parse error ("object name reserved for internal use: sqlite_sequence"),
		# and SQLite builds them again where they are wanted
		my @schema_statements;
		foreach my $row ( @{ $db->query(q{select name, sql from sqlite_master where sql is not null order by case type when 'table' then 0 when 'index' then 1 when 'view' then 2 when 'trigger' then 3 else 4 end, rowid})->arrays } ) {
			my ($name, $statement) = @{$row};
			next unless defined $statement && length $statement;
			next if defined $name && $name =~ /^(?:sqlite_stat|sqlite_sequence)/;
			push @schema_statements, $statement;
		}
		my $schema_sql = join(";\n", @schema_statements) . ";\n";
		open(my $schema_fh, '>', $schema_file) or die "schema $schema_file: $!";
		print $schema_fh $schema_sql;
		close $schema_fh;
		chmod 0600, $schema_file;
		# Replay the schema into the private snapshot; DBD::SQLite runs the whole
		# script when multiple statements are allowed (slice 9: no sqlite3 binary).
		{
			require DBI;
			my $import_dbh = DBI->connect('dbi:SQLite:dbname=' . $temporary_path, '', '', {
				RaiseError => 1, PrintError => 0, AutoCommit => 1,
				sqlite_allow_multiple_statements => 1,
			});
			$import_dbh->do($schema_sql) if length $schema_sql;
			$import_dbh->disconnect;
		}
		system('shred', '-u', $schema_file);
#		my $backup = `sqlite3 $database .schema $temporary_path`;
		require JawnOS::DB;
		my $tsql = JawnOS::DB->new(dbfile => $temporary_path);
		my $tdb = $tsql->db;

		# The snapshot is a row copy, not a live database: its triggers are index
		# furniture. A source whose sqlite3 cannot create the FTS5 virtual tables
		# still imports their triggers, and the first insert into appointments
		# then dies on "no such table: appointments_fts" - the same failure that
		# kept a photo on the phone. Drop every trigger from the snapshot; the
		# tables and rows are what the peer reads.
		my $snapshot_triggers = eval { $tdb->query("select name from sqlite_master where type = 'trigger'")->hashes } || [];
		foreach my $tr ( @{$snapshot_triggers} ) {
			eval { $tdb->query('DROP TRIGGER ' . $tr->{'name'}) };
		}

		foreach my $t ( @{$gb::forbidden->{'tables'}} ) {
			@tables = grep { $_ ne $t } @tables;
			# A source whose schema dump could not recreate a virtual table (an
			# Android sqlite3 without FTS5 is the live case) still lists it in
			# `.tables`, so the snapshot has no such table to drop. The unguarded
			# drop killed the whole export there, which is why a photo on that
			# phone never reached the peers. A missing table is already absent from
			# the snapshot; leave it out and carry the tables that did load.
			eval { $tdb->query('DROP TABLE ' . $t) };
		}
		# The snapshot is read once, in bounded rowid batches. Its indexes are
		# pure weight: leaving them on made a few hundred changed rows download
		# as megabytes of B-tree pages.
		my $snapshot_indexes = eval { $tdb->query("select name from sqlite_master where type='index' and name not like 'sqlite_autoindex%'")->hashes } || [];
		foreach my $si ( @{$snapshot_indexes} ) {
			eval { $tdb->query('DROP INDEX ' . $si->{'name'}) };
		}

		my $table_total = scalar @tables;
		my $table_n = 0;
		# One transaction for the whole snapshot. Each row used to commit on its
		# own, so a table the size of settings cost tens of thousands of fsyncs;
		# on a phone that ran past the prefork heartbeat and the worker was
		# restarted in the middle of settings, leaving the export and its lock
		# behind. One commit makes the same copy a fraction of the time.
		my $export_tx = $tdb->begin;
		foreach my $d ( @tables ) {
			next if grep { $_ eq $d } @{$gb::forbidden->{'tables'}};
			$table_n++;
			# A table without a server_time column cannot be windowed, and the query
			# below would die -- which killed the export, left its lock held, and
			# wedged every peer's sync until the ten-minute stale re-claim, over and
			# over. sync_cursors is such a table; guard generically rather than trust
			# every CREATE to carry the column.
			my $has_server_time = &subs::db_query('select name from pragma_table_info(?) where name = ?', $d, 'server_time')->hashes->[0];
			unless ($has_server_time) {
				eval { $tdb->query('DROP TABLE ' . $d) };
				next;
			}
			# An explicit cut is the caller's own newest row, so `>` is exact; the
			# legacy window keeps its inclusive 20 s overlap.
			my $has_cut = exists $cuts->{$d};
			my $cut = $has_cut ? $cuts->{$d} : $ld_server_time;
			my $op = $has_cut ? '>' : '>=';
			# Count cheaply, then stream the rows: a full pull of appointments or
			# continent used to materialise the whole table with ->hashes, and the
			# worker died under that allocation (the export then restarted every
			# tick and never finished). One row at a time keeps the memory flat.
			# Window/tab state belongs to the machine that drew it. Carrying it in a
			# snapshot made one machine's Libro Chequing window open on every other
			# machine; the digest already ignores these settings, and the export must
			# too. Everything durable still rides along.
			my $window_state = ($d eq 'settings') ? " and (setting is null or setting not in ('open_tabs','scrollTop','jopen','dimensions'))" : '';
			my $row_total = (&subs::db_query('select count(*) as c from ' . $d . ' where server_time ' . $op . ' ?' . $window_state, $cut)->hashes->[0]->{'c'} || 0) + 0;
			if ($job) {
				&subs::sync_job_step($job, 'export:' . $d, {
					label => 'export ' . $d, state => 'running', current => 0, total => $row_total,
					note => $row_total . ' row' . ($row_total == 1 ? '' : 's')
				});
			}
			if ($row_total > 0) {
	#			$tdb->query('delete from ' . $d . ' where server_time < ?', $ld_server_time);
				my $cursor = &subs::db_query('select * from ' . $d . ' where server_time ' . $op . ' ?' . $window_state, $cut);
				my $copied = 0;
				while (my $nd = $cursor->hash) {
					$tdb->insert($d, $nd);
					$copied++;
					# Keep the job's liveness stamp fresh, but do not go back through
					# database_grabber: its abandoned-statement sweep visits every open
					# handle and finishes THIS still-reading cursor, which ended the copy
					# at exactly 2000 rows no matter how many were left.
					if ($job && ($copied % 2000) == 0) {
						eval { $db->query('update sync_jobs set updated = ? where uuid = ?', &subs::rightNow(), $job) };
						# Keep the export lease young too: a very large table on a slow
						# machine can outlive the ten-minute stale bound, and the lock
						# must not be re-claimed while this worker is still copying.
						eval { $db->query('update settings set server_time = ? where app = ? and setting = ? and value = ?', &subs::rightNow(), '__president', 'remote_backup_lock', $backup_lock) } if $backup_lock;
					}
				}
				$cursor->finish if $cursor && $cursor->can('finish');
			} else {
				eval { $tdb->query('DROP TABLE ' . $d) };
			}
			&subs::sync_job_step($job, 'export:' . $d, {
				state => 'done', current => $row_total, total => $row_total
			}) if $job;
			&Websocket::send('tab', {
				yellow => '<h2>Being synced by ' . ($rm->{'ip'} || $c->tx->remote_address) . '</h2>' . &subs::sync_offline_state_html(),
				uuid => $auuid, colour => $colour,
				progress => ($table_total > 0 ? int($table_n / $table_total * 100) : 0),
				state => 'running'
			}) if $job;
		}
		$export_tx->commit if $export_tx;
		$tdb->query('VACUUM');

	}
	else {


		&subs::db_query('VACUUM');
		# SQLite's backup API through the live handle (slice 9: no sqlite3 binary).
		eval { $db->dbh->sqlite_backup_to_file($temporary_path) };
		require JawnOS::DB;
		my $tsql = JawnOS::DB->new(dbfile => $temporary_path);
		my $tdb = $tsql->db;
		my $indexes = $tdb->query('select * from sqlite_master where name not like ? and type=?', '%autoindex%', 'index')->hashes;
		foreach my $index ( @{$indexes} ) {
			$tdb->query('DROP INDEX ' .  $index->{'name'});
		}
		$tdb->delete('cache', { context => 'template' });
		$tdb->delete('cache', { context => 'header' });
		$tdb->query('VACUUM');
		# Delete this machine's dated archives beyond its limit. The prune lives
		# beside the limit and the remover so a manual run deletes exactly what
		# the next scheduled backup would.
		&backup_prune();

	}

	# drop this machine's dead references and anyone's stale ones (see
	# backup_registry_prune); the file prune above only knew local paths
	&subs::backup_registry_prune();

	my $archive_path = $path . '_' . $timestamp;
	my $archive_enc = $archive_path . '.enc';
	# The first snapshot of a week, month or year is the one retention keeps, so
	# it is compressed with the slow, strongest setting. A daily uses the fast
	# setting. The temporary is compressed before it is sealed; the shredder
	# below removes both the .sql and its .zst/.gz sibling.
	my $tier = &backup_compression_tier($timestamp, $reason);
	# A peer export is only compressed when the puller says it can read one.
	# An older puller keeps the old uncompressed container and its old footer.
	my $may_compress = ($reason ne 'remote_update' || (($c->param('compress') || '') eq '1')) ? 1 : 0;
	my ($coded_path, $codec) = $may_compress
		? &backup_compress($temporary_path, $tier)
		: ($temporary_path, 'none');
	# The appended standard and codec name the cipher and the compression, never
	# a secret, so they are sealed with the public empty key. The standard must
	# stay in the legacy Crypt::Simple shape every build can read: encrypter()
	# writes JS1 now, and decrypter() refuses a JS1 blob under a different key, so
	# a real credential - and an older peer - could no longer open the footer.
	# v0.1.2691 made exactly that mistake and broke every snapshot merge and
	# restore; backup_standard() reads the first part, backup_codec() the second.
	my $appendage = $gb::universal_splitter . &subs::encrypter_legacy(undef,$encryption_standard);
	$appendage .= $gb::universal_splitter . &subs::encrypter_legacy(undef,$codec) if $may_compress;
	my $encrypt = &openssl_file_crypt('e', $encryption_standard, $secret, $coded_path, $archive_enc, 0, 1);
	# Do not append the split footer to a ciphertext that is not there. A bare
	# footer is 96 bytes, which the old code then copied over jawnos.enc and
	# treated as a backup - leave() shredded the only copy of the house behind
	# it. A failed seal keeps the plaintext temporary database until the shred
	# below, and the caller is told not to destroy the live database.
	unless ($encrypt && &backup_sealed_ok($archive_enc)) {
		unlink $archive_enc;
		my $shred_command = 'shred -u ' . &subs::shell_quote($temporary_path) . '*';
		`$shred_command`;
		$log->error('backup: could not seal ' . ($databaser || $database || 'the database') . '; nothing was archived') if $log;
		return { status => 'failed', error => 'could not seal the database' };
	}
	chmod 0600, $archive_enc;
	`echo "$appendage" >> $archive_enc`;

	unless ($reason eq 'remote_update') {
		# Stage the stable copy and rename it into place only after its size
		# matches the archive, so a failed copy cannot leave an older
		# jawnos.enc looking like the backup this leave just made.
		my $staged = $enc_file . '.new.' . $$;
		`cp -v $archive_enc $staged`;
		unless (-e $staged && (stat($staged))[7] == (stat($archive_enc))[7]) {
			unlink $staged;
			my $shred_command = 'shred -u ' . &subs::shell_quote($temporary_path) . '*';
			`$shred_command`;
			$log->error('backup: could not stage the sealed copy at ' . $enc_file) if $log;
			return { status => 'failed', error => 'could not copy the sealed backup' };
		}
		chmod 0600, $staged;
		unless (rename $staged, $enc_file) {
			unlink $staged;
			my $shred_command = 'shred -u ' . &subs::shell_quote($temporary_path) . '*';
			`$shred_command`;
			$log->error('backup: could not replace the sealed copy at ' . $enc_file) if $log;
			return { status => 'failed', error => 'could not copy the sealed backup' };
		}
		chmod 0600, $enc_file if -e $enc_file;
	}
	# Leave calls the backup, and its answer is rendered after this: an inline
	# run would reset the request worker's loop and take the gate reply with it.
	&subs::subprocessor(sub {
	    Mojo::IOLoop->reset;
		my $shred_command = 'shred -u ' . &subs::shell_quote($temporary_path) . '*';
		`$shred_command`;
	}, { name => 'backup shredder', fork => 1 });


	&Websocket::send('tab', { type => 'event', timestamp => $timestamp });
	my @folder = split '/', $archive_path;
	my $archive_name = pop @folder;
	my $folder = join '/', @folder;
	@folder = split '/', $path;
	my $current_name = pop @folder;
	my $backup_data = {
		timestamp => $timestamp,
		server_time => $server_time,
		size => $size,
		signatorial => $signatorial,
		destination => $database,
		reason => $reason,
		enc_file => $archive_path . ".enc",
		recipient => $c->param('signatorial'),
		warranty => $warranty,
		uuid => $uuid
	};
	&subs::db_insert('backups',$backup_data) unless $reason eq 'remote_update';
	# The number the person sees is the bytes of the snapshot that actually moved,
	# not this machine's whole database. The row was built before the archive
	# existed and used to record `-s $database` (~180 MB) for every sync, windowed
	# or not; write the encrypted archive's size over it once it is known.
	$size = -s $archive_path . '.enc';
	$backup_data->{'size'} = $size;
	unless ($reason eq 'remote_update') {
		&subs::db_update('backups', { size => $size }, { uuid => $uuid });
		# The new archive is on disk now, so the prune can include it. Mirror the
		# files the GFS plan keeps to the archive card, then apply the card's quota.
		my $pruned = &backup_prune($archive_enc);
		foreach my $keep ( @{ $pruned->{'keep'} || [] } ) {
			&backup_mirror_archive($keep);
		}
		&backup_archive_prune();
		# The second host or removable disk gets the newest sealed file; its
		# own GFS plan keeps the history it has received.
		if (&backup_offsite_copy($archive_enc)) {
			&backup_offsite_prune();
		}
	}
	my $raw_data;
	if ($size < 2000000) {
		$raw_data = read_file($archive_path . ".enc");
	}
	# A small remote snapshot rides back inside the JSON body itself, so the file
	# under ~/.president is already redundant: sweep it here rather than leave it
	# for the next boot's ~/.president wipe. A large one is pulled over http, and
	# backup_serve deletes it once it has been served.
	if ($reason eq 'remote_update' && defined $raw_data && $archive_path =~ m{/\.president/} && !$gb::backup_async_child) {
		my $sweep = $archive_path . '.enc';
		`shred -u "$sweep"`;
	}


	my $returner = {
		database => $database,
		signatorial => $signatorial,
		folder => $folder,
		current => $current_name . ".enc",
		archive => $archive_name . ".enc",
		archive_path => $archive_path . ".enc",
		path => $enc_file,
		backup_data => $backup_data,
		misc_settings => &subs::misc_setting_list(),
		home => &subs::home('~/'),
		device => $device,
		server_time => $server_time,
		uuid => $uuid,
		size => $size,
		ld_server_time => $ld_server_time,
		raw_data => $raw_data,
		sync_job => ($job || ''),
	};
	if ($reason eq 'remote_update') {
		$returner->{'update_commands'} = &subs::update_database({ duty => 'list' });
	}
	if ($backup_lock) {
		my $lock_row = &subs::db_query('select value from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', '__president', 'remote_backup_lock')->hashes->[0];
		&subs::setting_setter({ app => '__president', setting => 'remote_backup_lock', value => '' }) if ($lock_row->{'value'} || '') eq $backup_lock;
	}
	&subs::sync_job_step($job, 'export', { state => 'done', current => 1, total => 1 }) if $job;
	$sync->done('done', 'snapshot served') if $sync;
	&Websocket::send('tab', { yellow => 'close', 'close' => 'yes', uuid => $auuid, colour => $colour, state => 'done', progress => 100 });
	return $returner;
}

# A cheap, truthful picture of what this machine's appointments hold, so a peer
# can tell whether it already has everything instead of pulling the window every
# tick. Appointments are only inserted or re-stamped, so if the count and the
# newest server_time are both unchanged there is nothing new to send.
sub appointment_watermark {
	my $row = &db_query('select count(*) as c, coalesce(max(server_time),0) as m from appointments')->hashes->[0];
	return { count => ($row->{'c'} || 0) + 0, max_server_time => ($row->{'m'} || 0) + 0 };
}

# What this machine holds above the watermark a peer already has (its ?since=):
# appointments with a newer server_time. A count, not the rows, so the check
# stays cheap on the two-minute tick; the reconciliation is what moves data.
sub appointments_since {
	my $since = shift;
	return undef unless defined $since && $since =~ /^[0-9]+$/;
	# A NULL or empty status is the common case for a freshly written appointment,
	# and `status != 'deleting'` is NULL (not true) for those rows - so the count
	# came back 0 while the peer plainly held newer appointments, and the caller
	# then skipped the pull and never synced. Include them explicitly.
	my $row = &db_query('select count(*) as c, coalesce(max(server_time),0) as m from appointments where server_time > ? and (status is null or status != ?)', $since, 'deleting')->hashes->[0];
	return { count => ($row->{'c'} || 0) + 0, max_server_time => ($row->{'m'} || 0) + 0, since => $since + 0 };
}

# The settings that churn on this machine and are never house data: window
# geometry, open tabs, per-machine timers and remote_* state. One list, so the
# durable WHERE and the merge agree on exactly which named rows are local.
# A key rotation is this machine's own work: each machine re-seals its own files.
# Sharing the marker, its cursor and the last-completed record let a peer hand a
# finished rotation back, and every boot restarted the walk - on 2026-12-16 table
# decrypted and shredded 3528 sealed files to re-seal none of them.
our @house_local_settings = qw(open_tabs scrollTop jopen dimensions utility_controller remote_connect_timer remote_upgrade remote_backup_lock remote_auth_probe_timer ws_pa chip_chyea settings_sync_timer remote_sync_state log schema_version toggle ci errors email_config rotation_pending rotation_progress rotation_last);

# True when a setting is this machine's own churn, by name or by the remote_
# family.
sub setting_house_local($setting) {
	my $name = defined $setting ? $setting : '';
	return 1 if grep { $_ eq $name } @house_local_settings;
	return 1 if $name =~ /^remote_/;
	return 0;
}

# True when a settings row is a house fact even for a protected app: it names
# the whole house (`device = 'all'`), is not local churn, is not a folder
# location, and is not the junderground handle. The durable WHERE admits exactly
# these rows; the merge must accept the same ones, or the digest moves while the
# row never lands.
sub setting_house_row_shared($app, $setting, $device) {
	return 0 unless defined $device && $device eq 'all';
	return 0 if &setting_house_local($setting);
	return 0 if &subs::folder_location_setting($setting);
	return 0 if (($app // '') eq 'junderground' && ($setting // '') eq 'handle');
	return 1;
}

# --- the House digest -------------------------------------------------------
# `server_time` is the write time of every replicated row, so a per-table
# {count, sum(server_time), max} is a cheap fingerprint of the whole table. Two
# machines that hold the same rows have the same fingerprint even when the rows
# arrived by different paths; a machine that was offline and is missing an old
# row has a different count (or sum) and is caught. /remote_auth_test exchanges
# this map, and the caller plans a per-table pull from the difference.
sub durable_settings_where {
	# Settings churn constantly (window geometry, open tabs, timers, remote_*
	# state). Only app configuration may trigger a sync; the export still carries
	# every settings row when a pull happens.
	#
	# `@gb::protected` is the same list merge_database refuses to merge (me, misc,
	# terminal, config, security, ...). Those rows are deliberately local, so a
	# digest over them could never match a peer's: every tick would look like a
	# change and pull the whole settings table forever. Leave them out of the
	# trigger; they still ride along in a snapshot.
	#
	# The exception is a house-wide row (`device = 'all'`). It is not local by
	# definition - every machine reads the same row - and the QA nightly choice is
	# exactly that: a phone saves where the night runs and the table must hear it
	# before 06:00. Without the exception a `__president` house row never moved
	# the digest, so a quiet house could keep the old choice until some unrelated
	# appointment or app setting happened to pull a snapshot.
	#
	# The cards app is protected for its banks and file-browser state, but the
	# tarot mode and variant are house choices a person makes once. They are the
	# app's only per-device rows allowed to start a pull; the draw lists are house
	# rows and already pass above.
	#
	# The Studio app is protected for its local working state, but its saved
	# pedalboard and mastering-rack libraries are one library each for the house:
	# a board or rack saved on one machine must reach the others, so those rows
	# are triggers even before they have been migrated onto the house row. Every
	# other studio setting stays out.
	my @apps = ('__president', 'cache', 'websocket_messages', 'ai_budget', 'ai_jobs', 'staged_fixes', 'staged_records', 'staged_appointments', 'sync_log', 'backups', 'sync_jobs', @gb::protected);
	my %seen;
	@apps = grep { !$seen{$_}++ } @apps;
	my $app_list = join ',', map { "'$_'" } @apps;
	# `operator_door` is a trigger on purpose. It carries the embedded device's
	# rotated Now Me pair, and a device that has to fall back to another House
	# machine probes it with that pair. Excluding the row left the fallback
	# holding the previous rotation (or none) until some unrelated setting moved
	# the digest, so a deck whose pair had just been re-issued was denied by a
	# peer that was otherwise live. Including it makes every Now Me rotate the
	# digest and the peers pull the new row on the next tick.
	# The named local rows come from the one list the merge also consults.
	my $local_list = join ',', map { "'$_'" } @house_local_settings;
	return "(app not in ($app_list) or device = 'all' or (app = 'cards' and setting in ('mode','variant'))"
		. " or (app = 'studio' and setting = 'pedalboards')"
		. " or (app = 'studio' and setting = 'master_racks'))"
		. " and not (app = '__president' and setting = 'clothesline')"
		# A folder location is this machine's own, even if a restore left it
		# wearing a house row. It must never start a pull toward a peer whose
		# filesystem is not this one.
		. " and not (app = 'misc' and setting in ('photo_location','video_location','rec_location','music_location','document_location','scan_location','download_location'))"
		# The `junderground` handle names this house at the switch, so it must not
		# start a pull toward a peer of another house (same device class, different
		# handle); merging that row would make us sign as a handle we do not own.
		. " and not (app = 'junderground' and setting = 'handle')"
		. " and setting not in ($local_list)"
		. " and setting not like 'remote\\_%' escape '\\'";
}

# One resolved retention plan for this machine: days, weeks, months, years.
# The Misc setting is stored per device class and may carry a signatorial
# override; a missing or non-numeric value falls through to the class and then
# to the default. `max_backups` is the historical key for the daily tier.
sub backup_retention_value($misc, $key, $default) {
	foreach my $who ( &subs::signatorial_designer(), &subs::device_setter() ) {
		next unless defined $who && length $who;
		my $row = $misc->{$who};
		next unless ref $row eq 'HASH';
		my $value = $row->{$key};
		return $value + 0 if defined $value && $value =~ /^\d+$/;
	}
	return $default;
}

sub backup_retention_settings {
	my $misc = &subs::misc_setting_list();
	return {
		days => &backup_retention_value($misc, 'max_backups', 7),
		weeks => &backup_retention_value($misc, 'backup_weeks', 4),
		months => &backup_retention_value($misc, 'backup_months', 12),
		years => &backup_retention_value($misc, 'backup_years', 3)
	};
}

sub backup_limit { return &backup_retention_settings()->{'days'}; }

# Delete dated archives the GFS plan does not keep. Shared by backup_now (after
# the new archive is built) and by an operator run, so the panel, the schedule
# and a manual prune agree on the retention and on what is removed.
#
# The plan keeps the newest snapshot of each of the daily days, plus the first
# snapshot of each recent week, month and year. Everything else goes with its
# registry row (and a tombstone, so the deletion syncs). Read in Perl rather
# than through `ls -t`, which word-splits a path with a space and used to leave
# the archive list empty.
sub backup_prune {
	my $protect = shift;
	my $database = ( &subs::database_grabber() )[1];
	my $databaser = $database || '';
	$databaser =~ s{.*/}{};
	$databaser =~ s/\.db$//i;
	$databaser =~ s/_\d+$//;
	my $path = &subs::backups_dir() . '/' . $databaser;
	my $enc_file = $path . '.enc';
	my $tiers = &backup_retention_settings();
	my $limit = $tiers->{'days'};
	my @backups = sort { &backup_file_stamp($b) <=> &backup_file_stamp($a) }
		grep { $_ ne $enc_file } glob($path . '_*.enc');
	my $plan = &backup_retention_keep(\@backups, $tiers);
	my @keep = @{ $plan->{'keep'} || [] };
	# The archive just written is protected even when a caller named an older
	# timestamp: the post-write prune must never delete the backup it is part of.
	if (defined $protect && length $protect && -e $protect && !grep { $_ eq $protect } @keep) {
		push @keep, $protect;
	}
	my %keep = map { $_ => 1 } @keep;
	my $seen = scalar @backups;
	my $removed = 0;
	foreach my $file (@backups) {
		next if $keep{$file};
		my $backs = &subs::db_select('backups', undef, { enc_file => $file })->hashes || [];
		foreach my $ba ( @{$backs} ) {
			&subs::deletion_registration({ table => 'backups', uuid => $ba->{'uuid'}, scope => 'single', server_time => $ba->{'server_time'} });
		}
		&subs::db_delete('backups', { enc_file => $file });
		$removed++ if &backup_prune_remove($file);
	}
	return {
		limit => $limit,
		seen => $seen,
		kept => scalar(keys %keep),
		removed => $removed,
		keep => \@keep,
		tiers => $plan
	};
}

# Delete one dated archive.
#
# `shred -u` is the right tool where the platform has it; Termux does not, and
# the prune used to trust it anyway. The rows were already deleted, so the
# deletion looked done while the file stayed on disk - the phone reached 108
# archives against a limit of 20, 17GB in database/backups. The unlink is the
# answer that always works; shred is only the extra pass.
# The secure-delete tool this platform has, or '' when it has none (Termux).
# Resolved once per call: a prune is rare, and a path that exists is cheaper
# than a PATH search.
sub backup_shred_tool {
	foreach my $candidate ( '/usr/bin/shred', '/bin/shred' ) {
		return $candidate if -x $candidate;
	}
	my $found = `command -v shred 2>/dev/null`;
	chomp $found if defined $found;
	return (defined $found && length $found) ? $found : '';
}

sub backup_prune_remove {
	my ($file) = @_;
	return 0 unless defined $file && length $file;
	my $shred = &backup_shred_tool();
	system($shred, '-u', $file) if $shred ne '';
	unlink $file if -e $file;
	return (-e $file) ? 0 : 1;
}

sub sync_table_list {
	return $sync_table_cache if $sync_table_cache;
	my @tables;
	my %forbidden = map { $_ => 1 } @{ $gb::forbidden->{'tables'} || [] };
	foreach my $row ( @{ &db_query('select name from sqlite_master where type = ?', 'table')->hashes || [] } ) {
		my $t = $row->{'name'} || '';
		next if $t eq '' || $t =~ /^sqlite_/ || $forbidden{$t} || $t eq 'sync_jobs';
		my $has = &db_query('select name from pragma_table_info(?) where name = ?', $t, 'server_time')->hashes->[0];
		push @tables, $t if $has;
	}
	$sync_table_cache = \@tables;
	return $sync_table_cache;
}

sub sync_table_digest {
	my ($table, $durable) = @_;
	my $sql_table = $table eq 'settings_durable' ? 'settings' : $table;
	my $where = '';
	if ($sql_table eq 'appointments') { $where = " where (status is null or status != 'deleting')"; }
	elsif ($table eq 'settings_durable') { $where = ' where ' . &durable_settings_where(); }
	my $row = &db_query("select count(*) as c, coalesce(sum(cast(server_time as integer)),0) as s, coalesce(max(server_time),0) as m from $sql_table$where")->hashes->[0] || {};
	return { count => ($row->{'c'} || 0) + 0, sum => ($row->{'s'} || 0) + 0, max => ($row->{'m'} || 0) + 0 };
}

# The band a table's map is measured at. Settings carry a per-device copy of
# every value, so their durable count can never match a peer's and the planner
# keeps offering them; appointments are re-stamped in bulk and then move with
# every use. At the weekly band one write moved the whole week's ~29k settings
# or ~37k appointments. Both localise by the hour instead (a peer refuses any
# band under one hour), so a change reads its own hour rather than the week.
# appointment_log is a change log: its rows span about a day, so at the weekly
# band the whole log was one bucket and a single new line re-read every row;
# at the hourly band a line reads only its hour.
sub sync_bucket_band_for {
	my ($table) = @_;
	return ($subs::sync_bucket_band_narrow || 3600000)
		if defined $table && $table =~ /^(?:settings|settings_durable|appointments|appointment_log)$/;
	return $subs::sync_bucket_band || (7 * 24 * 60 * 60 * 1000);
}

sub sync_bucket_normalize {
	my ($band) = @_;
	return $sync_bucket_band unless defined $band && $band =~ /^\d+$/ && $band > 0;
	return $band + 0;
}

# The write times the 2026-11-21 backfill collapsed ~25k settings rows onto.
# They are newer than the true times, so a peer that still carries one would
# re-stamp a repaired machine on every pull and keep a 25k-row hour in motion.
# A live write cannot honestly wear these; the merge refuses them. Remove this
# list when no machine carries them any more.
our $settings_backfill_stamps = {
	1795299504000 => 1, 1795299699000 => 1,
	1795304127000 => 1, 1795304385765 => 1,
};
sub settings_time_backfilled {
	my ($time) = @_;
	return 0 unless defined $time && $time =~ /^\d+$/;
	return $settings_backfill_stamps->{ $time + 0 } ? 1 : 0;
}

# The write times the 2026-11 appointment repair left on ~36k rows. They are
# newer than each row's own `ost`, so a peer still carrying one wins every
# newest-wins merge and overwrites the `ost` a repair restores - the same rows
# flip back and every peer re-reads them (2026-11-23). A live write cannot
# honestly wear these; the merge rewrites them to `ost`. Remove this list when
# no machine carries them any more.
our $appointment_bulk_stamps = {
	1795304127000 => 1, 1782489834918 => 1,
	1794239786305 => 1, 1792389814015 => 1,
};
sub appointment_time_bulk {
	my ($time) = @_;
	return 0 unless defined $time && $time =~ /^\d+$/;
	return $appointment_bulk_stamps->{ $time + 0 } ? 1 : 0;
}

sub sync_table_buckets {
	my ($table, $band) = @_;
	$band = &sync_bucket_normalize($band);
	my $sql_table = $table eq 'settings_durable' ? 'settings' : $table;
	my $where = '';
	if ($sql_table eq 'appointments') { $where = " where (status is null or status != 'deleting')"; }
	elsif ($table eq 'settings_durable') { $where = ' where ' . &durable_settings_where(); }
	my $rows = &db_query("select case when cast(server_time as integer) < 0 then 0 else cast(cast(server_time as integer) / $band as integer) end as b, count(*) as c, coalesce(sum(cast(server_time as integer)),0) as s, coalesce(max(server_time),0) as m from $sql_table$where group by b order by b")->hashes || [];
	my %buckets;
	foreach my $r (@{$rows}) {
		my $b = defined $r->{'b'} ? ($r->{'b'} + 0) : 0;
		$buckets{$b} = { count => ($r->{'c'} || 0) + 0, sum => ($r->{'s'} || 0) + 0, max => ($r->{'m'} || 0) + 0 };
	}
	return { band => $band, buckets => \%buckets };
}

sub sync_bucket_diff {
	my ($base, $now) = @_;
	return [] unless ref $base eq 'HASH' && ref $now eq 'HASH';
	my @moved;
	foreach my $b (keys %{$now}) {
		my $old = $base->{$b};
		unless (ref $old eq 'HASH') { push @moved, $b; next; }
		my $new = $now->{$b};
		next if (($old->{'count'} || 0) == ($new->{'count'} || 0)
			&& ($old->{'sum'} || 0) == ($new->{'sum'} || 0)
			&& ($old->{'max'} || 0) == ($new->{'max'} || 0));
		push @moved, $b;
	}
	return [ sort { $b <=> $a } @moved ];
}

# Bands of the peer's map this machine does not already hold. The direction is
# the one that matters for a pull: the local band must have at least the peer's
# rows, at least its newest, and at least its sum. A peer that is merely behind
# has nothing to read - the union already landed here. Without this filter a
# local appointment write came back through a peer's merge, the current week's
# band looked changed, and its whole 42k-row block was read back every few
# minutes; the peer never caught up, so the same read repeated forever.
sub sync_bucket_gaps {
	my ($local, $peer, $bands) = @_;
	return [] unless ref $peer eq 'HASH';
	my @candidates = ref $bands eq 'ARRAY' ? @{$bands} : sort { $b <=> $a } keys %{$peer};
	my @gaps;
	foreach my $b (@candidates) {
		my $p = $peer->{$b};
		next unless ref $p eq 'HASH';
		my $l = (ref $local eq 'HASH') ? $local->{$b} : undef;
		my $covers = ref $l eq 'HASH' ? 1 : 0;
		if ($covers) {
			foreach my $k (qw(count sum max)) {
				if ((($p->{$k} || 0) + 0) > (($l->{$k} || 0) + 0)) {
					$covers = 0;
					last;
				}
			}
		}
		push @gaps, $b unless $covers;
	}
	return \@gaps;
}

sub sync_bands_peer {
	my ($version, $flag) = @_;
	return 1 if $flag;
	return 0 unless defined $version && $version =~ /^\d+(?:\.\d+)*$/;
	return &version_cmp($version, '0.1.1036') >= 0 ? 1 : 0;
}

sub sync_bucket_range {
	my ($band, $b) = @_;
	$band = &sync_bucket_normalize($band);
	$b = 0 unless defined $b && $b =~ /^-?\d+$/;
	$b += 0;
	my $from = ($b <= 0) ? $sync_bucket_low : $b * $band;
	my $to = ($b + 1) * $band;
	return ($from, $to);
}

sub sync_digest_map {
	my ($force) = @_;
	# The digest is a count/sum/max scan per table, and the reconnector asks for
	# it every tick. A short process cache keeps that from becoming a full scan
	# of appointments on every handshake; 30s is well inside one sync window, so
	# a change still starts a pull on the next tick after it lands.
	my $now = &rightNow();
	return $sync_digest_cache->{'map'}
		if (!$force && $sync_digest_cache && ($now - $sync_digest_cache->{'at'}) < 30000);
	# Not every column of every table is a reason to sync. `backups` is the sync's
	# own bookkeeping (a pull writes a row on both sides, so including it would
	# trigger the next pull forever), the AI day's purse is small bookkeeping, and
	# the location/notification streams move constantly without being a person's
	# change. Those still ride along inside any snapshot; they just cannot start
	# one by themselves. Appointments and durable settings are the triggers, and
	# so is the AI ledger: ai_jobs carries the evaluation dispatch and ai_house the
	# liveness it is addressed by, so a quiet house must still pull them when they
	# move (they are a few small rows).
	my %skip = map { $_ => 1 } qw(backups ai_budget ai_spend ai_spend_daily continent notifications);
	my %map;
	foreach my $t ( @{ &sync_table_list() } ) {
		next if $t eq 'settings' || $skip{$t};
		$map{$t} = &sync_table_digest($t);
	}
	$map{'settings_durable'} = &sync_table_digest('settings_durable');
	$sync_digest_cache = { at => $now, map => \%map };
	return \%map;
}

sub sync_table_above {
	my ($table, $cut) = @_;
	return undef unless defined $cut && $cut =~ /^[0-9]+$/;
	my $sql_table = $table eq 'settings_durable' ? 'settings' : $table;
	my $where = ' where server_time > ?';
	if ($sql_table eq 'appointments') { $where .= " and (status is null or status != 'deleting')"; }
	elsif ($table eq 'settings_durable') { $where .= ' and ' . &durable_settings_where(); }
	my $row = &db_query("select count(*) as c, coalesce(sum(cast(server_time as integer)),0) as s, coalesce(max(server_time),0) as m from $sql_table$where", $cut)->hashes->[0] || {};
	return { count => ($row->{'c'} || 0) + 0, sum => ($row->{'s'} || 0) + 0, max => ($row->{'m'} || 0) + 0 };
}

# Held for the life of a remote export. Releasing in DESTROY means the lock is
# cleared even when backup_now dies part-way, not only on its normal return.
#
# It lives here, beside the backup_now that blesses it, and must not be moved
# to another domain module: the Loader loads Backup.pm for `backup_now` alone,
# so a worker serving a peer's export has never seen those other files. The
# class used to sit in Domain/Ble2.pm, which only a Bluetooth/embedded call
# loads, and the export then died with "Can't locate object method \"new\" via
# package \"Jawn::BackupLock\"" at the line below - the tablet hit that on
# 2026-11-01 and every snapshot pull (the Upgrade button, a nightly deep sync)
# failed while the v3 row stream carried on. A package one call needs must be
# defined in the file the Loader names for that call.
{
	package Jawn::BackupLock;
	sub new { my ($class,$val) = @_; return bless { val => $val }, $class; }
	sub release {
		my $self = shift;
		return unless $self->{'val'};
		my $val = $self->{'val'};
		$self->{'val'} = undef;
		eval {
			my $row = &subs::db_query('select value from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', '__president', 'remote_backup_lock')->hashes->[0];
			&subs::setting_setter({ app => '__president', setting => 'remote_backup_lock', value => '' }) if (($row->{'value'} || '') eq $val);
		};
	}
	sub DESTROY { my $self = shift; $self->release; }
}

1;
