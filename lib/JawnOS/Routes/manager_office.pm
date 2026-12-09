package JawnOS::Routes::manager_office;

use strict;
use warnings;

# The Office app: read-only previews of Word, spreadsheet, slide and PDF files.
# The window and the file list are read-only; the preview route serves the bytes
# the browser parses locally, so nothing here writes a document.
sub routes {
	return (
	[99960, 'get', '/manager/office_app', 'action_99960'],
	[99961, 'get', '/manager/office_app/file', 'action_99961'],
	);
}

1;
