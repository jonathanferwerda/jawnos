# tests-for: lib/JawnOS/Manager/Part24.pm lib/JawnOS/Domain/Coding.pm perl/help.pl
# covers:    the Files side opens this repo when no folder is chosen (not the
#           home, where the state folders and the old checkout's name sit), and
#           the live line's save/push is throttled so a streaming run does not
#           rewrite the whole step list twice a second.

use strict;
use warnings;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use utf8;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

my $part24 = read_file("$root/lib/JawnOS/Manager/Part24.pm");
like($part24, qr/home\('~\/jawnos'\)/, 'the IDE falls back to the repo, not the home');

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/\$now - \$last_live\) < 2000/, 'the live save/push is held to two seconds');

done_testing();
