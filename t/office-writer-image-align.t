# tests-for: public/js/manager/office/08_writer.js public/js/manager/office/09_docx.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Writer image alignment: a DOCX floating anchor's align/wrapText/
#            posOffset becomes the image block's align, the Writer page floats
#            left/right or centres, PDF export places the picture and DOCX
#            export writes <w:jc> on the picture paragraph.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $docx = slurp('public/js/manager/office/09_docx.js');
like($docx, qr/function officeDocxImpImageAlign\(node, floating\)/,
	'the floating image alignment helper exists');
like($docx, qr/officeDocxFindFirst\(scope, 'align'\)/, 'it reads the anchor align element');
like($docx, qr/wrapText === 'left'[\s\S]*return 'right'/,
	'wrapText left puts the picture on the right');
like($docx, qr/wrapText === 'right'[\s\S]*return 'left'/,
	'wrapText right puts the picture on the left');
like($docx, qr/officeDocxFindFirst\(posH, 'posOffset'\)/, 'it reads the horizontal offset');
like($docx, qr/imageAlign = officeDocxImpImageAlign\(node, floating\)/,
	'the importer records the alignment on the block');
like($docx, qr/if \(imageAlign\) \{ imageBlock\.align = imageAlign; \}/,
	'as imageBlock.align');
like($docx, qr/var alignPr = [\s\S]{0,120}w:jc w:val=/,
	'DOCX export writes the alignment on the picture paragraph');

my $writer = slurp('public/js/manager/office/08_writer.js');
like($writer, qr/var imageAlign = \(entry\.align === 'left'/, 'the Writer page reads the image alignment');
like($writer, qr/el\.style\.cssFloat = 'left'/, 'a left picture floats left');
like($writer, qr/el\.style\.cssFloat = 'right'/, 'a right picture floats right');
like($writer, qr/else \{ el\.style\.textAlign = 'center'; \}/, 'a centred picture is centred');
like($writer, qr/var floatX = imgAlign === 'left' \? mLeft : \(mLeft \+ bodyW - iw\);/, 'PDF export places a left/right floating picture by alignment');
like($writer, qr/var imgX = mLeft \+ \(bodyW - iw\) \/ 2;/, 'and centres a centred picture');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/A picture imported from Word keeps its left, centre or right alignment/,
	'the help topic explains the kept alignment');
like(slurp('docs/office-roadmap.md'), qr/Writer image alignment \(2026-12-23\)/,
	'the roadmap records the alignment slice');

done_testing();
