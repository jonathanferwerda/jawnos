# tests-for: public/js/manager/office/06_grid.js public/js/manager/office/04_sheet.js templates/apps/office_app.html.ep lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Spreadsheet cell comments: the bounded sheet.comments list is
#            sanitized and shape-checked, the cell menu adds/edits/removes one,
#            the cell carries the marker, and the sheet bar Comments panel lists
#            and selects them.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $grid = slurp('public/js/manager/office/06_grid.js');
like($grid, qr/function officeGridSanitizeComments\(sheet\)/,
	'the grid sanitizes sheet comments');
like($grid, qr/officeGridSanitizeComments\(sheet\);/, 'from the sheet sanitizer');
like($grid, qr/if \(clean\.length >= 1000\)/, 'bounded to 1000 comments');
like($grid, qr/function officeGridCommentSet\(r, c, text\)/, 'one setter adds/removes a comment');
like($grid, qr/function officeGridCommentPrompt\(r, c\)/, 'and the cell prompt opens it');
like($grid, qr/officeGridCellAddress\(r, c\)/, 'the prompt and panel name the cell');
like($grid, qr/'Add comment'[\s\S]*'Remove comment'/, 'the cell menu offers Add/Remove');
like($grid, qr/'Edit comment'/, 'or Edit when one exists');
like($grid, qr/office_grid_has_comment/, 'the rendered cell carries the marker class');
like($grid, qr/function officeGridCommentsPopulate\(\)/, 'the Comments panel lists the sheet comments');
like($grid, qr/officeGridSelect\(r, c\);/, 'and a row selects its cell');

my $sheet = slurp('public/js/manager/office/04_sheet.js');
like($sheet, qr/office_sheet_comments/, 'the sheet bar carries the Comments control');
like($sheet, qr/officeGridCommentsPopulate\(\)/, 'which populates the comments panel');

my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/office_grid_has_comment::after/, 'a red corner marks a commented cell');
like($template, qr/office_sheet_comments_panel/, 'and the comments panel has its style');

my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/sheet comments must be a list/, 'the save route refuses non-list comments');
like($controller, qr/a cell comment needs r, c and text/, 'and validates each comment');
like($controller, qr/qw\(r c text\)/, 'with only r, c and text keys');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Comments'/, 'the help topic names the Comments control');
like($help, qr/In a spreadsheet the cell menu Comment adds, edits or removes a cell comment/,
	'and explains the cell comment flow');
like(slurp('docs/office-roadmap.md'), qr/Spreadsheet comments \(2026-12-23\)/,
	'the roadmap records the comments slice');

done_testing();
