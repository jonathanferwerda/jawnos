# tests-for: lib/JawnOS/Controller/manager_office.pm public/js/manager/office/04_sheet.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Plain CSV/TSV on-disk export: the on_disk=1 path writes under
#            document_location/Office, returns its path, and the sheet bar has
#            Save to Office folder.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/my \$on_disk = \(\$c->param\('on_disk'\)/, 'the export route reads on_disk');
like($controller, qr/if \(\$on_disk\) \{/, 'and has an on-disk branch');
like($controller, qr/\$base = &subs::home\(\$base \|\| '~'\) \. '\/Office'/, 'writing under document_location/Office');
like($controller, qr/rename \$tmp, \$target/, 'through a temp file and rename');
like($controller, qr/chmod 0600, \$target/, 'with mode 0600');
like($controller, qr/on_disk\s*=>\s*1/, 'and returns the path with on_disk=1');

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/function officeSheetExport\(format, onDisk\)/, 'the sheet export takes an on-disk flag');
like($sheet, qr/if \(onDisk\) \{ payload\.on_disk = 1; \}/, 'and posts on_disk=1');
like($sheet, qr/jawnosT\('Save to Office folder'\)/, 'the sheet bar has Save to Office folder');
like($sheet, qr/officeSheetExport\(format, true\)/, 'which calls the on-disk export');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Save to Office folder'/, 'the help topic names Save to Office folder');
like($help, qr/writes the plain export under the Office folder beside the sealed exports/,
	'and explains where it writes');
like(slurp('docs/office-roadmap.md'), qr/Plain CSV\/TSV on disk \(2026-12-23\)/,
	'the roadmap records the on-disk export');

done_testing();
