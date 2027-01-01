# tests-for: lib/JawnOS/Domain/Archive.pm lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part24.pm lib/JawnOS/Controller/manager_misc10.pm
# covers:    jawnql VFS migration Perl seam replacements part A (job 00001149):
#            $subs::VFS_MIGRATION_ENABLED / $subs::VFS_MIGRATION_BACKEND
#            (put_file/resolve/list) feature-gated ON; off by default so the
#            direct-folder/manifest paths are unchanged; archive_send_file
#            put_file seam, archive_file_path resolve seam with -e fast path
#            and manifest fallback, Backup.pm list seam source pins.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use JawnOSTest;

subs::preload($_) for qw(
	archive_file_path archive_location_for archive_send_file archive_file_lookup
	misc_setting_list device_setter setting_grabber machine_name
	backup_mirror_archive backup_archive_dir backup_archive_owner backup_quota_percent backup_sealed_ok
	backup_vfs_client backup_vfs_list_snapshots ide_vfs_client ide_file_vfs_read ide_file_vfs_write
);

my $root = "$FindBin::Bin/..";
sub slurp {
	my ($rel) = @_;
	open my $fh, '<:encoding(UTF-8)', "$root/$rel" or die "cannot read $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $archive_src = slurp('lib/JawnOS/Domain/Archive.pm');
my $backup_src = slurp('lib/JawnOS/Domain/Backup.pm');
my $file_src = slurp('lib/JawnOS/Domain/File.pm');
my $part24_src = slurp('lib/JawnOS/Manager/Part24.pm');
my $misc10_src = slurp('lib/JawnOS/Controller/manager_misc10.pm');

like($archive_src, qr/our \$VFS_MIGRATION_ENABLED;/, 'the VFS migration seam is feature-gated');
like($archive_src, qr/our \$VFS_MIGRATION_BACKEND;/, 'the VFS migration backend is injectable');
like($archive_src, qr/vfs_migration_enabled/, 'the misc setting gates the Archive seams');
like($archive_src, qr/put_file/, 'the transfer-jobs put_file seam is wired');
like($archive_src, qr/resolve/, 'the archive_file_path resolve seam is wired');
like($archive_src, qr{namespace_path => "/archive/\$location/\$relative"}, 'the seams address /archive/<location>/<relative>');
like($backup_src, qr/vfs_migration_enabled/, 'Backup.pm carries the VFS list seam and setting gate');
like($backup_src, qr{/machines/}, 'Backup.pm lists local snapshots through /machines/<name>/Backups');
like($backup_src, qr{/archive/backup/Backups}, 'Backup.pm lists the card snapshots through /archive/<location>/Backups');
like($backup_src, qr/sub backup_vfs_list_snapshots\(/, 'the Backup list seam is a named helper');
like($backup_src, qr/backup_vfs_list_snapshots\('\/archive\/backup\/Backups'\)/, 'the card prune lists through the VFS seam');
like($backup_src, qr/\$vfs_client->\{'read_file'\}->\(\{ namespace_path => '\/machines\//, 'the mirror reads the local snapshot through the seam');
like($backup_src, qr/\$vfs_client->\{'write_file'\}->\(\{ namespace_path => '\/archive\/backup\/Backups\//, 'the mirror writes the card copy through the seam');
like($file_src, qr/vfs_migration_enabled/, 'File.pm gates the IDE seam by the same misc setting');
like($file_src, qr/sub ide_file_vfs_read\(/, 'the IDE read seam exists');
like($file_src, qr/sub ide_file_vfs_write\(/, 'the IDE write seam exists');
like($part24_src, qr/&subs::ide_file_vfs_read\(\$file\)/, 'the IDE open reads through the seam');
like($misc10_src, qr/&subs::ide_file_vfs_write\(\$file, \$content\)/, 'the IDE save writes through the seam');

my $tmp = tempdir(CLEANUP => 1);
my $base = "$tmp/Music";
make_path($base);
my $existing = "$base/here.mp3";
my $moved = "$base/moved.mp3";
my $materialized = "$tmp/materialized.mp3";
write_file($existing, 'x');
write_file($materialized, 'x');

my $resolve_calls = 0;
my @resolve_requests;
my $backend = {
	resolve => sub {
		my ($req) = @_;
		$resolve_calls++;
		push @resolve_requests, $req;
		return { path => $materialized };
	},
};

sub stub_path_helpers {
	local *subs::device_setter = sub { return 'computer' };
	local *subs::misc_setting_list = sub { return {} };
	local *subs::setting_grabber = sub { return 0 };
	local *subs::archive_location_for = sub {
		my ($path, $settings) = @_;
		return ($path =~ m{^\Q$base\E} ? ('music', $base) : ());
	};
	local *subs::archive_file_lookup = sub {
		return { locate => sub { return undef } };
	};
	subs::archive_file_path(@_);
}

{
	local $subs::VFS_MIGRATION_ENABLED = 0;
	local $subs::VFS_MIGRATION_BACKEND = $backend;
	is(stub_path_helpers($existing), $existing, 'an existing file answers from the -e fast path');
	is(stub_path_helpers($moved), $moved, 'VFS off keeps the manifest fallback');
	is($resolve_calls, 0, 'the VFS backend is never called while the seam is off');
}

{
	local $subs::VFS_MIGRATION_ENABLED = 1;
	local $subs::VFS_MIGRATION_BACKEND = $backend;
	is(stub_path_helpers($existing), $existing, 'the -e fast path wins even with VFS on');
	is($resolve_calls, 0, 'the fast path does not call resolve');
	is(stub_path_helpers($moved), $materialized, 'the resolve seam returns the materialized VFS path');
	is($resolve_calls, 1, 'resolve is called once for the missing file');
	is($resolve_requests[0]{'namespace_path'}, '/archive/music/moved.mp3', 'resolve receives the /archive namespace path');
	is($resolve_requests[0]{'location'}, 'music', 'resolve receives the location');
	is($resolve_requests[0]{'relative'}, 'moved.mp3', 'resolve receives the relative path');
}

{
	local $subs::VFS_MIGRATION_ENABLED = 1;
	my @puts;
	local $subs::VFS_MIGRATION_BACKEND = {
		put_file => sub {
			my ($req) = @_;
			push @puts, $req;
			return { bytes => 12, sha256 => 'abc123', chunks => 3, node => 'node:1' };
		},
	};
	my $progress = 0;
	my ($bytes, $err, $detail) = subs::archive_send_file({
		file => $existing, relative => 'a/b.mp3', location => 'photo',
		source => 'a/b.mp3', mtime => 123,
		progress => sub { $progress++; return 0 },
	});
	is($bytes, 12, 'the put_file seam returns the stored bytes');
	is($err, undef, 'a successful VFS put has no error');
	ok(ref $detail eq 'HASH' && $detail->{'vfs'}, 'the detail marks the VFS path');
	is($detail->{'chunks'}, 3, 'the detail carries the chunk count');
	is($puts[0]{'namespace_path'}, '/archive/photo/a/b.mp3', 'the put receives the /archive namespace path');
	is($puts[0]{'location'}, 'photo', 'the put receives the location');
	ok($progress > 0, 'progress moved during the put');

	local $subs::VFS_MIGRATION_BACKEND = {
		put_file => sub { return { error => 'hub unreachable' } },
	};
	my ($b2, $e2, $d2) = subs::archive_send_file({ file => $existing, relative => 'x.mp3', location => 'photo' });
	is($b2, 0, 'a refused VFS put reports zero bytes');
	like($e2, qr/hub unreachable/, 'a refused VFS put returns the error');
	ok(ref $d2 eq 'HASH' && $d2->{'vfs'}, 'the refusal detail marks the VFS path');
}

{
	local $subs::VFS_MIGRATION_ENABLED = 1;
	local $subs::VFS_MIGRATION_BACKEND = {
		put_file => sub { die "backend died\n" },
	};
	my ($b3, $e3) = subs::archive_send_file({ file => $existing, relative => 'die.mp3', location => 'photo' });
	is($b3, 0, 'a dying VFS backend reports zero bytes');
	like($e3, qr/backend died/, 'a dying VFS backend surfaces its error');
}

# --- Backup list/mirror seam (job 00001195) ---------------------------------
{
	my $local_dir = "$tmp/backups";
	my $card_dir = "$tmp/card";
	make_path($local_dir, $card_dir);
	local *subs::machine_name = sub { return 'laptop' };
	local *subs::signatorial_designer = sub { return 'lap-top' };
	local *subs::backup_archive_dir = sub { return $card_dir };
	local *subs::backup_archive_owner = sub { return '' };
	local *subs::backup_quota_percent = sub { return 100 };

	my $off_source = "$local_dir/jawnos_2000.enc";
	write_file($off_source, 'a' x 6000);
	{
		local $subs::VFS_MIGRATION_ENABLED = 0;
		local $subs::VFS_MIGRATION_BACKEND = {
			read_file => sub { die 'the seam is off' },
			write_file => sub { die 'the seam is off' },
			list => sub { die 'the seam is off' },
		};
		is(subs::backup_vfs_list_snapshots('/archive/backup/Backups'), undef, 'the list seam is off by default');
		ok(subs::backup_mirror_archive($off_source), 'VFS off mirrors the snapshot with File::Copy');
		ok(-e "$card_dir/jawnos_2000.enc", 'the card copy is on disk when the seam is off');
	}

	my $snap_name = 'jawnos_3000.enc';
	my $on_source = "$local_dir/$snap_name";
	write_file($on_source, 'b' x 6000);
	my @mirror_reads;
	my @mirror_writes;
	my @list_requests;
	my $seam_bytes = 'sealed-card-bytes';
	{
		local $subs::VFS_MIGRATION_ENABLED = 1;
		local $subs::VFS_MIGRATION_BACKEND = {
			list => sub { my ($req) = @_; push @list_requests, $req; return [ { path => $on_source }, { path => "$local_dir/missing.enc" } ] },
			read_file => sub { my ($req) = @_; push @mirror_reads, $req; return $seam_bytes },
			write_file => sub { my ($req) = @_; push @mirror_writes, $req; return 1 },
		};
		my $listed = subs::backup_vfs_list_snapshots('/archive/backup/Backups');
		ok(ref $listed eq 'ARRAY', 'the list seam answers the namespace listing');
		is(scalar @$listed, 1, 'the list seam keeps only existing snapshot paths');
		is($list_requests[0]{'namespace_path'}, '/archive/backup/Backups', 'the list seam receives the card namespace');
		is($list_requests[0]{'kind'}, 'backup', 'the list seam asks for backup snapshots');
		ok(subs::backup_mirror_archive($on_source), 'VFS on mirrors the snapshot through the seam');
		is(scalar @mirror_reads, 1, 'the mirror reads once through the seam');
		is(
			$mirror_reads[0]{'namespace_path'},
			'/machines/laptop/Backups/' . $snap_name,
			'the mirror reads the local snapshot namespace path'
		);
		is($mirror_reads[0]{'path'}, $on_source, 'the mirror read carries the local snapshot path');
		is(scalar @mirror_writes, 1, 'the mirror writes once through the seam');
		is(
			$mirror_writes[0]{'namespace_path'},
			'/archive/backup/Backups/' . $snap_name,
			'the mirror writes the card namespace path'
		);
		is($mirror_writes[0]{'content'}, $seam_bytes, 'the mirror writes the bytes it read');
		is($mirror_writes[0]{'path'}, "$card_dir/$snap_name", 'the mirror write carries the card path');
		ok(!-e "$card_dir/$snap_name", 'the seam mirror does not copy locally');
	}

	# A refused seam write falls back to the File::Copy path.
	my $fallback_name = 'jawnos_4000.enc';
	my $fallback_source = "$local_dir/$fallback_name";
	write_file($fallback_source, 'c' x 6000);
	{
		local $subs::VFS_MIGRATION_ENABLED = 1;
		local $subs::VFS_MIGRATION_BACKEND = {
			read_file => sub { return 'still-unwritten' },
			write_file => sub { return 0 },
		};
		ok(subs::backup_mirror_archive($fallback_source), 'a refused seam write falls back to the copy');
		ok(-e "$card_dir/$fallback_name", 'the fallback copy is on disk');
	}
}

# --- IDE text read/write seam (job 00001195) --------------------------------
{
	my $ide_file = "$tmp/notes.txt";
	write_file($ide_file, 'local text');
	{
		local $subs::VFS_MIGRATION_ENABLED = 0;
		local $subs::VFS_MIGRATION_BACKEND = {
			read_file => sub { die 'the seam is off' },
			write_file => sub { die 'the seam is off' },
		};
		is(subs::ide_file_vfs_read($ide_file), undef, 'the IDE read seam is off by default');
		is(subs::ide_file_vfs_write($ide_file, 'x'), 0, 'the IDE write seam is off by default');
	}
	my @ide_reads;
	my @ide_writes;
	{
		local $subs::VFS_MIGRATION_ENABLED = 1;
		local $subs::VFS_MIGRATION_BACKEND = {
			read_file => sub { my ($req) = @_; push @ide_reads, $req; return 'vfs text' },
			write_file => sub { my ($req) = @_; push @ide_writes, $req; return 1 },
		};
		is(subs::ide_file_vfs_read($ide_file), 'vfs text', 'the IDE read rides the seam when on');
		is($ide_reads[0]{'path'}, $ide_file, 'the IDE read carries the file path');
		is($ide_reads[0]{'app'}, 'ide', 'the IDE read carries the ide app');
		is($ide_reads[0]{'kind'}, 'text', 'the IDE read carries the text kind');
		is(subs::ide_file_vfs_write($ide_file, 'new text'), 1, 'the IDE write rides the seam when on');
		is($ide_writes[0]{'path'}, $ide_file, 'the IDE write carries the file path');
		is($ide_writes[0]{'content'}, 'new text', 'the IDE write carries the saved content');
		is($ide_writes[0]{'app'}, 'ide', 'the IDE write carries the ide app');
	}
	{
		local $subs::VFS_MIGRATION_ENABLED = 1;
		local $subs::VFS_MIGRATION_BACKEND = {
			read_file => sub { die "backend down\n" },
			write_file => sub { return 0 },
		};
		is(subs::ide_file_vfs_read($ide_file), undef, 'a dying IDE read backend falls back to the local read');
		is(subs::ide_file_vfs_write($ide_file, 'x'), 0, 'a refused IDE write backend falls back to the local write');
	}
}

done_testing;
