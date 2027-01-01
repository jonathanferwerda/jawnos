# tests-for: lib/JawnOS/Domain/Archive.pm lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Backup.pm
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

like($archive_src, qr/our \$VFS_MIGRATION_ENABLED;/, 'the VFS migration seam is feature-gated');
like($archive_src, qr/our \$VFS_MIGRATION_BACKEND;/, 'the VFS migration backend is injectable');
like($archive_src, qr/vfs_migration_enabled/, 'the misc setting gates the Archive seams');
like($archive_src, qr/put_file/, 'the transfer-jobs put_file seam is wired');
like($archive_src, qr/resolve/, 'the archive_file_path resolve seam is wired');
like($archive_src, qr{namespace_path => "/archive/\$location/\$relative"}, 'the seams address /archive/<location>/<relative>');
like($backup_src, qr/vfs_migration_enabled/, 'Backup.pm carries the VFS list seam and setting gate');
like($backup_src, qr{/machines/}, 'Backup.pm lists local snapshots through /machines/<name>/Backups');
like($backup_src, qr{/archive/backup/Backups}, 'Backup.pm lists the card snapshots through /archive/<location>/Backups');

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

done_testing;
