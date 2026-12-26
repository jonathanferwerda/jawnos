# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm perl/gb/coding_tools.jawncode
# covers:    A compile check of a module that loads its siblings needs -Ilib.
#           The run tool refuses the flag when the model adds it, so a plain
#           `perl -c <file>` is rewritten to carry -Ilib in the executor; an
#           explicit -I is left alone, and scripts/prove are untouched.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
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
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";
sub source { my ($p) = @_; open(my $fh, '<', "$root/$p") or die "$p: $!"; local $/; my $s = <$fh>; close $fh; return $s; }

is(&subs::coding_run_command('perl -c lib/JawnOS/Domain/Coding.pm'),
	'perl -Ilib -c lib/JawnOS/Domain/Coding.pm',
	'a plain compile check gains -Ilib');
is(&subs::coding_run_command('perl -c perl/Manager.pl'),
	'perl -Ilib -c perl/Manager.pl',
	'and a script under perl/');
is(&subs::coding_run_command('  perl -c lib/x.pm  '),
	'perl -Ilib -c lib/x.pm', 'with the spaces trimmed');
is(&subs::coding_run_command('perl -Ilib -c lib/x.pm'),
	'perl -Ilib -c lib/x.pm', 'an explicit -Ilib is left alone');
is(&subs::coding_run_command('perl -c -Ilib lib/x.pm'),
	'perl -c -Ilib lib/x.pm', 'and one after -c');
is(&subs::coding_run_command('perl scripts/tests_for.pl lib/x.pm'),
	'perl scripts/tests_for.pl lib/x.pm', 'a script is untouched');
is(&subs::coding_run_command('prove -l t/1371-coding-run-compile.t'),
	'prove -l t/1371-coding-run-compile.t', 'prove is untouched');

my $part29 = source('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/coding_run_command\(\$cmd\)/, 'the run executor carries the rewrite');
like($part29, qr/perl\\s\+\(\?:-I\[\\w\.\/-\]\+\\s\+\)\*-c/,
	'and its whitelist accepts an explicit -I');

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/the executor adds -Ilib/, 'the refusal names the rewrite');
like(source('perl/gb/coding_tools.jawncode'), qr/the executor adds -Ilib/,
	'and the run tool description says so');

done_testing();
