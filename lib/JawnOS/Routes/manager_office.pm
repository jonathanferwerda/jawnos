package JawnOS::Routes::manager_office;

use strict;
use warnings;

# The Office app: previews of Word, spreadsheet, slide and PDF files. The window
# and the file list are read-only; the preview route serves the bytes the browser
# parses locally. A PDF can be marked up, have its forms filled and its pages
# reordered; the save route writes a new copy beside the source and never changes
# the source itself.
sub routes {
	return (
	[99960, 'get', '/manager/office_app', 'action_99960'],
	[99961, 'get', '/manager/office_app/file', 'action_99961'],
	[99962, 'post', '/manager/office_app/pdf_save', 'action_99962'],
	);
}

1;
