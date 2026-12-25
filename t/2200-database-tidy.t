# tests-for: lib/JawnOS/Domain/Key.pm lib/JawnOS/Domain/Doctor.pm
# covers:    database_tidy keeps the doctor and retention safety copies for one
#            day, shreds expired ones and abandoned doctor scratch directories,
#            and still discards stray files; the doctor expires old copies before
#            making another

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Key.pm";

my $dir = tempdir(CLEANUP => 1);
my $backups = "$dir/backups";
make_path($backups);

sub write_one {
	my ($path, $age) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh "x";
	close $fh;
	my $when = time - $age;
	utime $when, $when, $path;
}

my $day = 24 * 60 * 60;
write_one("$dir/$_", 0 + int(rand(3600))) for qw(jawnos.db jawnos.db-shm jawnos.db-wal schema.sql initial.enc);

my @young = (
	'jawnos-before-doctor-1798000000.db',
	'jawnos-before-doctor-1798000000.db-journal',
	'jawnos.db.retention-1798000000000.db',
	'jawnos.db.retention-1798000000000.db-journal',
);
write_one("$dir/$_", 3600) for @young;

my @old = (
	'jawnos-before-doctor-1797000000.db',
	'jawnos.db.retention-1797000000000.db',
);
write_one("$dir/$_", $day + 60) for @old;

make_path("$dir/jawnos-doctor-Young1");
write_one("$dir/jawnos-doctor-Young1/new.db", 3600);
make_path("$dir/jawnos-doctor-Old123");
write_one("$dir/jawnos-doctor-Old123/new.db", $day + 60);
{
	my $old = time - ($day + 60);
	utime $old, $old, "$dir/jawnos-doctor-Old123";
}

write_one("$dir/stray.db", 0);
write_one("$backups/jawnos.enc", 0);
write_one("$backups/stray.enc", 0);

my @notes;
my $removed;
{
	local *subs::database_dir = sub { $dir };
	local *subs::backups_dir = sub { $backups };
	local *subs::log_writer = sub { push @notes, $_[0] };
	$removed = &subs::database_tidy();
}
is($removed, scalar(@old) + 3, 'the expired copies, stray files and old scratch dir are all counted');
ok(-e "$dir/$_", "kept inside the warranty: $_") for @young;
ok(!-e "$dir/$_", "swept past the warranty: $_") for @old;
ok(-d "$dir/jawnos-doctor-Young1" && -e "$dir/jawnos-doctor-Young1/new.db",
	'a young doctor scratch directory is left alone');
ok(!-e "$dir/jawnos-doctor-Old123", 'an abandoned doctor scratch directory past its warranty is removed');
ok(-e "$dir/jawnos.db" && -e "$dir/schema.sql" && -e "$dir/initial.enc" && -e "$dir/backups",
	'the working set is kept');
ok(!-e "$dir/stray.db", 'a stray database file is still shredded');
ok(-e "$backups/jawnos.enc", 'a sealed backup is kept');
ok(!-e "$backups/stray.enc", 'a stray file in backups is shredded');
like(join(' ', @notes), qr/discarded \d+ leftover/, 'the tidy reports what it removed');
like(read_file("$root/lib/JawnOS/Domain/Doctor.pm"), qr/database_safety_expire\(\$dir\)/,
	'the doctor expires old safety copies before making another');

done_testing();
