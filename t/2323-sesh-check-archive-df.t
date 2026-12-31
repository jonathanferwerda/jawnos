# tests-for: lib/JawnOS/Controller/sesh_check.pm
# covers:    the archive payload's `df -h` parse: a header longer than its data
#            line and a failed df (no output) must not read past the header; the
#            QA box logged "Use of uninitialized value $first_line[7] in hash
#            element at lib/JawnOS/Controller/sesh_check.pm:285" on v0.1.8328
#            (job 00001042).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $src = read_file("$root/lib/JawnOS/Controller/sesh_check.pm");

unlike($src, qr/\$n <= scalar \@first_line/, 'the df loop no longer walks one slot past the header');
like($src, qr/&archive_df_columns\(\$df\)/, 'the archive payload builds the disk map with archive_df_columns');

# the parse lives in one small helper under package Manager (the file pulls in
# the whole manager stack), so lift just that sub and run it here
my ($sub_src) = $src =~ /(^sub archive_df_columns \{.*?^\})/ms;
ok(defined $sub_src, 'sesh_check.pm defines archive_df_columns');
eval "package SeshCheckDfTest; $sub_src; 1" or die $@;

my $warned = '';
{
	local $SIG{__WARN__} = sub { $warned .= join '', @_ };
	is_deeply(SeshCheckDfTest::archive_df_columns(''), {}, 'an empty df output gives no columns');
	is_deeply(
		SeshCheckDfTest::archive_df_columns("Filesystem Size Used Avail Use% Mounted on\n/dev/sda1 100G 20G 80G 20% /mnt/x\n"),
		{ Filesystem => '/dev/sda1', Size => '100G', Used => '20G', Avail => '80G', 'Use%' => '20%', Mounted => '/mnt/x', on => '' },
		'a seven-column header maps onto the six-column data line, the extra header column empty');
	is_deeply(
		SeshCheckDfTest::archive_df_columns("Filesystem Size Used Avail Use% Mounted on\n/dev/sda1 100G\n"),
		{ Filesystem => '/dev/sda1', Size => '100G', Used => '', Avail => '', 'Use%' => '', Mounted => '', on => '' },
		'a short data line leaves the missing columns empty');
	is_deeply(
		SeshCheckDfTest::archive_df_columns("Filesystem Size Used Avail Use% Mounted on\n/dev/sda1 100G 20G 80G 20% /mnt/x\nextra junk\n"),
		{ Filesystem => '/dev/sda1', Size => '100G', Used => '20G', Avail => '80G', 'Use%' => '20%', Mounted => '/mnt/x', on => '' },
		'only the header and the first data line are read');
}
is($warned, '', 'no uninitialized-value warning from the df parse');

done_testing();
