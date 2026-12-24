package JawnOS::Routes::manager_office;

use strict;
use warnings;

# The Office app: previews of Word, spreadsheet, slide and PDF files. The window
# and the file list are read-only; the preview route serves the bytes the browser
# parses locally. A PDF can be marked up, have its forms filled and its pages
# reordered; the save route writes a new copy beside the source and never changes
# the source itself. The document routes (99963+) are the house-native core:
# version-checked saves with conflict copies, revisions, and CSV import/export,
# and a documents list route for reopening house documents, plus a variables
# route that resolves a sheet's text against its document context
# (docs/office-roadmap.md §9.3) and an email-compose route that attaches
# an xlsx upload to a new mail, and a remember route holding the surface and
# house document the person left off on. The asset routes (99976/99977) store
# an embedded image as a house file and serve its bytes back to the document
# that names it. The original loose file is never written.
sub routes {
	return (
	[99960, 'get', '/manager/office_app', 'action_99960'],
	[99961, 'get', '/manager/office_app/file', 'action_99961'],
	[99962, 'post', '/manager/office_app/pdf_save', 'action_99962'],
	[99963, 'get', '/manager/office_app/document', 'action_99963'],
	[99964, 'post', '/manager/office_app/document', 'action_99964'],
	[99965, 'get', '/manager/office_app/revision', 'action_99965'],
	[99966, 'post', '/manager/office_app/restore', 'action_99966'],
	[99967, 'post', '/manager/office_app/import', 'action_99967'],
	[99968, 'post', '/manager/office_app/export', 'action_99968'],
	[99969, 'get', '/manager/office_app/documents', 'action_99969'],
	[99970, 'get', '/manager/office_app/variables', 'action_99970'],
	[99971, 'get', '/manager/office_app/email_compose', 'action_99971'],
	[99972, 'post', '/manager/office_app/remember', 'action_99972'],
	[99973, 'post', '/manager/office_app/replace_attachment', 'action_99973'],
	[99974, 'post', '/manager/office_app/privacy', 'action_99974'],
	[99975, 'post', '/manager/office_app/sealed_export', 'action_99975'],
	[99976, 'post', '/manager/office_app/asset', 'action_99976'],
	[99977, 'get', '/manager/office_app/asset', 'action_99977'],
	[99984, 'post', '/manager/office_app/retention', 'action_99984'],
	[99985, 'get', '/manager/office_app/search', 'action_99985'],
	[99986, 'get', '/manager/office_app/templates', 'action_99986'],
	[99987, 'post', '/manager/office_app/template', 'action_99987'],
	[99988, 'post', '/manager/office_app/template_new', 'action_99988'],
	[99989, 'post', '/manager/office_app/asset_gc', 'action_99989'],
	);
}

1;
