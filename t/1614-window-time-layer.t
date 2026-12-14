# tests-for: public/css/manager.css
# covers:    A running appointment's clock and "Running:" preview get their own
#            compositor layer, so a once-a-second text update does not repaint
#            the whole window gradient and table.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $css = read_file("$root/public/css/manager.css");

like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*will-change:\s*transform/s,
	'a running appointment clock takes its own layer');
like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*contain:\s*layout paint/s,
	'so its text cannot invalidate the window around it');
like($css, qr/\.wind \.duration_preview\s*\{[^}]*will-change:\s*transform/s,
	'the running preview does too');
like($css, qr/\.wind \.duration_preview\s*\{[^}]*contain:\s*layout paint/s,
	'and keeps its update inside its own box');
like($css, qr/\.wind \[id\$="_time"\]\s*\{[^}]*font-variant-numeric:\s*tabular-nums/s,
	'the clock does not change width as the digits roll');
unlike($css, qr/\.wind \.time\s*[,{][^}]*will-change:\s*transform/s,
	'static times in a table are not given layers');

done_testing();
