# tests-for: docs/install.md
# covers:    slice 10 SQLite runtime entries kept by design stay in step with the
#            live installer/CI/docs sites: the section exists, lists every file
#            that still carries a sqlite runtime entry, and drops a file once its
#            entries are gone; it records the completed cutover pieces (default
#            flip, lazy handle, Perl seed) and the reasons the SQLite rollback
#            engine and maintenance CLI are kept.
use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($path) = @_;
	open my $fh, '<:encoding(UTF-8)', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $doc = slurp("$root/docs/install.md");
like($doc, qr/^## SQLite runtime dependencies kept by design \(slice 10\)/m,
	'install doc carries the kept-dependencies section');
unlike($doc, qr/^## SQLite runtime-dependency removal prep/m,
	'the old removal-prep heading is gone');
my ($section) = $doc =~ /(## SQLite runtime dependencies kept by design \(slice 10\).*?)(?=\n## |\z)/s;
ok($section, 'the kept-dependencies section is extractable');

my @sites = qw(
	.github/workflows/platform-p0.yml
	.github/workflows/test-suite.yml
	.github/workflows/windows-release.yml
	installer/windows/install.ps1
	docs/install.md
	docs/runtime-parts.md
);

my %listed;
while ($section =~ /^\|\s*[^|\n]+\|\s*`([^`]+)`(?:\s*\([^)]*\))?\s*\|/mg) {
	$listed{$1} = 1;
}

my %expected;
for my $file (@sites) {
	my $text = slurp("$root/$file");
	my $hits = () = $text =~ /sqlite/gi;
	if ($hits) {
		$expected{$file} = 1;
		like($section, qr/\Q$file\E/,
			"$file still carries a sqlite runtime entry and is listed in the prep inventory");
	}
	else {
		unlike($section, qr/\Q$file\E/,
			"$file no longer mentions sqlite; remove it from the prep inventory");
	}
}

is_deeply([ sort keys %listed ], [ sort keys %expected ],
	'the inventory file list is exactly the files that still carry sqlite entries');

like($section, qr/--require-jawnql/, 'the section names the cutover gate command');
like($section, qr/--rollback-drill/, 'the section names the rollback drill gate');
like($section, qr/scorecard budgets/, 'the section names the scorecard budget gate');
like($section, qr/JawnOS::Database::Bootstrap::build_from_schema/,
	'the section records the Perl schema seed replacing the sqlite3 CLI seed');
like($section, qr/rollback engine/, 'the section names the SQLite rollback engine reason');
like($section, qr/kept:/, 'every listed file says it is kept and why');
like($section, qr/00001105/, 'the section records the default flip job');
like($section, qr/00001111/, 'the section records the lazy handle / Perl seed job');

done_testing();
