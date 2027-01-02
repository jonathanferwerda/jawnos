# tests-for: perl/President.pl
# covers:    the boot-time browser open passed a stray `1` as the program
#            (`system(1, ...)`), so every boot logged `Can't exec "1"` and no
#            browser opened; the three platform calls now name the program.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

my $root = root();
my $src = do {
	open(my $fh, '<', "$root/perl/President.pl") or die "read perl/President.pl: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	defined $text ? $text : '';
};

my ($open_block) = $src =~ /(if \(\$config->\{'open_browser'\} eq 'yes'\) \{.*?\n\})/s;
ok($open_block, 'the boot-time browser open block is found');

unlike($open_block, qr/\bsystem\s*\(\s*1\s*,/,
	'no system(1, ...) is left: the first argument of system() is the program');
like($open_block, qr/\bsystem\s*\(\s*'cmd\.exe'\s*,\s*'\/c'\s*,\s*'start'/,
	'Windows starts cmd.exe with the url');
like($open_block, qr/\bsystem\s*\(\s*'open'\s*,\s*\$url\s*\)/,
	'macOS runs open with the url');
like($open_block, qr/\bsystem\s*\(\s*'sh'\s*,\s*'-c'\s*,\s*'chromium "\$0" >\/dev\/null 2>&1 &'\s*,\s*\$url\s*\)/,
	'the Linux open runs sh -c chromium with the url as $0');
unlike($src, qr/\bsystem\s*\(\s*1\s*,/,
	'and no system(1, ...) remains anywhere in perl/President.pl');

done_testing();
