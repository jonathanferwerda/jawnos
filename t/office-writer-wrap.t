# tests-for: public/js/manager/office/08_writer.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Writer PDF text wrapping around a floating image: a left/right
#            picture opens a wrap band for its height, following paragraphs,
#            lists, code and placeholders draw in the narrow box beside it, and
#            full-width blocks (tables, another picture, a new page) clear the
#            band first.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $writer = slurp('public/js/manager/office/08_writer.js');
like($writer, qr/var wrapBand = null;/, 'PDF export keeps a wrap band');
like($writer, qr/var currentBox = function\(indent\) \{/, 'a narrow box sits beside the float');
like($writer, qr/var clearWrap = function\(\) \{/, 'and a helper puts full-width blocks below it');
like($writer, qr/wrapBand = \{ side: imgAlign, size: iw, bottom: y - ih \};/,
	'a left/right picture opens the wrap band');
like($writer, qr/var floatX = imgAlign === 'left' \? mLeft : \(mLeft \+ bodyW - iw\);/,
	'the floating picture is placed on its side');
like($writer, qr/var paraBox = currentBox\(0\);/, 'paragraphs wrap beside the picture');
like($writer, qr/var listBox = currentBox\(indent\);/, 'lists wrap beside it too');
like($writer, qr/var codeBox = currentBox\(0\);/, 'code blocks wrap too');
like($writer, qr/var drawTable = function\(block\) \{\n\t\t\t\t\tclearWrap\(\);/, 'a table clears the wrap first');
like($writer, qr/wrapBand = null;\n\t\t\t\t\ty = bodyTopY\(\);/, 'a new page clears the wrap');
like($writer, qr/if \(y > wrapBand\.bottom\) \{ y = wrapBand\.bottom - 4; \}/,
	'clearing moves below the picture when needed');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/text wraps beside a left or right floating picture in the page and the PDF export/,
	'the help topic explains the wrapping');
like(slurp('docs/office-roadmap.md'), qr/text wrapping beside a floating Writer/i,
	'the roadmap records the slice');

done_testing();
