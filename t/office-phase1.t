# tests-for: lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm lib/JawnOS/Routes.pm lib/JawnOS/Manager/Core1_tables_hooks.pm templates/apps/office_app.html.ep templates/start_menu/start_menu.html.ep public/js/manager/office.js public/js/manager/office/01_pdf.js public/js/manager/office/02_previews.js public/js/manager/office/03_docx.js public/js/manager/office/04_sheet.js public/js/manager/office/05_events.js public/js/manager/ide.js public/js/manager/folders/01_view_and_commands.js public/js/office/vendor/jszip.min.js public/js/office/vendor/docx-preview.min.js public/js/office/vendor/xlsx.full.min.js public/js/office/vendor/pdf.min.js public/js/office/vendor/pdf.worker.min.js public/js/office/vendor/pdf-lib.min.js perl/help/topics_apps.pl docs/THIRD-PARTY.md
# covers:    Office phase 1 - the window, its file list, the preview route and
#            the PDF save-a-copy route. The routes serve only real office/PDF
#            bytes inside the house roots and refuse sealed and non-office
#            paths; the window lists files, renders them locally, and a PDF
#            save writes a new copy without touching the original.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use MIME::Base64 qw(encode_base64);
use JawnOSTest;
use RepoSource qw(repo_root js_source);

require JawnOS::Manager::Part24;
require JawnOS::Controller::manager_office;

my $root = repo_root();
my $sandbox = sandbox();
local $subs::home_dir = $sandbox;
my $dir = "$sandbox/office_phase1";
make_path($dir);

my $docx = "$dir/memo.docx";
my $pdf = "$dir/paper.pdf";
my $txt = "$dir/notes.txt";
my $sealed = "$dir/memo.docx.enc";
my $docx_bytes = "PK\x03\x04office-phase1\x00";
write_file($docx, $docx_bytes);
write_file($pdf, "%PDF-1.4\npreview\n");
write_file($txt, "plain text\n");
write_file($sealed, "sealed");

# --- the preview route serves only the family, inside the roots -------------
{
	package OfficeTestHeaders;
	sub new { return bless { headers => {} }, shift }
	sub header {
		my ($self, $name, $value) = @_;
		$self->{'headers'}->{$name} = $value if defined $value;
		return $self->{'headers'}->{$name};
	}
	package OfficeTestRes;
	sub new { return bless { headers => OfficeTestHeaders->new }, shift }
	sub headers { return $_[0]->{'headers'}; }
	package OfficeTestController;
	sub new { my ($class, $params) = @_; return bless { params => $params, rendered => undef }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name}; }
	sub render { my ($self, @args) = @_; $self->{'rendered'} = \@args; return $self; }
	sub render_to_string { my ($self, %args) = @_; $self->{'template_args'} = \%args; return '<div id="office"></div>'; }
	sub res { my $self = shift; $self->{'res'} ||= OfficeTestRes->new; return $self->{'res'}; }
}

sub office_preview_response {
	my ($file) = @_;
	my $c = OfficeTestController->new({ file => $file });
	Manager::action_99961($c);
	my %response = @{ $c->{'rendered'} || [] };
	return ($c, \%response);
}

sub office_save_response {
	my ($file, $data) = @_;
	my $c = OfficeTestController->new({ file => $file, data => $data });
	Manager::action_99962($c);
	my $rendered = $c->{'rendered'} || [];
	my %response;
	if (($rendered->[0] || '') eq 'json') {
		%response = %{ $rendered->[1] || {} };
		for (my $i = 2; $i < @$rendered; $i += 2) { $response{$rendered->[$i]} = $rendered->[$i + 1]; }
	}
	else {
		%response = @$rendered;
	}
	return ($c, \%response);
}

my ($docx_c, $docx_r) = office_preview_response($docx);
is( $docx_r->{'data'}, $docx_bytes, 'the preview route serves the docx bytes' );
like( $docx_c->{'res'}->headers->header('Content-Type') || '', qr/wordprocessingml/, 'a docx gets the Word content type' );
is( $docx_c->{'res'}->headers->header('X-Content-Type-Options'), 'nosniff',
	'the preview sets nosniff' );

my ($pdf_c, $pdf_r) = office_preview_response($pdf);
is( $pdf_c->{'res'}->headers->header('Content-Type'), 'application/pdf', 'a PDF gets the PDF content type' );
is( $pdf_c->{'res'}->headers->header('Content-Disposition'), 'inline', 'a PDF is served inline' );

my (undef, $txt_r) = office_preview_response($txt);
is( $txt_r->{'status'}, 404, 'plain text is not served by the preview route' );

my (undef, $sealed_r) = office_preview_response($sealed);
is( $sealed_r->{'status'}, 404, 'a sealed file is not served by the preview route' );

my (undef, $outside_r) = office_preview_response('/etc/passwd');
is( $outside_r->{'status'}, 404, 'a path outside the roots is refused' );

# --- the PDF save writes a copy, never the original -------------------------
my $edited = "%PDF-1.4\nedited by the house\n";
my $edited_b64 = encode_base64($edited, '');
my (undef, $save_r) = office_save_response($pdf, $edited_b64);
is( $save_r->{'status'}, 'ok', 'the save route writes a copy' );
ok( -f $save_r->{'file'}, 'the copy exists' );
is( read_file($save_r->{'file'}, binmode => ':raw'), $edited, 'the copy carries the sent bytes' );
is( read_file($pdf, binmode => ':raw'), "%PDF-1.4\npreview\n", 'the original is untouched' );
like( $save_r->{'name'}, qr/edited\.pdf\z/, 'the copy is named for the original' );
my (undef, $save2) = office_save_response($pdf, $edited_b64);
like( $save2->{'name'}, qr/\(2\)\.pdf\z/, 'a second save gets a new name' );
my (undef, $txt_save) = office_save_response($txt, $edited_b64);
is( $txt_save->{'status'}, 403, 'the save route refuses a non-PDF' );
my (undef, $outside_save) = office_save_response('/etc/passwd', $edited_b64);
is( $outside_save->{'status'}, 403, 'the save route refuses outside the roots' );
my (undef, $sealed_save) = office_save_response($sealed, $edited_b64);
is( $sealed_save->{'status'}, 403, 'the save route refuses a sealed file' );
my (undef, $bad_save) = office_save_response($pdf, encode_base64("not a pdf\n", ''));
is( $bad_save->{'status'}, 400, 'the save route refuses a non-PDF body' );

# --- the window action selects, lists and refuses ---------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::setting_grabber = sub { return ''; };
	local *subs::settings_grabber = sub {
		my ($args) = @_;
		return { folder_selector => $dir } if (($args->{'app'} || '') eq 'ide');
		return {};
	};
	local *subs::setting_setter = sub { 1 };
	local *subs::ide_folder_listing = sub {
		return [
			{ file => $docx, short_name => 'memo.docx' },
			{ file => $pdf, short_name => 'paper.pdf' },
			{ file => $txt, short_name => 'notes.txt' },
			{ file => $sealed, short_name => 'memo.docx.enc' },
		];
	};
	local *Manager::folders_display_name = sub { 'Office' };
	my $window_args;
	local *Manager::window_maker = sub { $window_args = $_[0]; return '<div class="wind" app="office">Office</div>'; };

	my $picked = OfficeTestController->new({ file => $docx, timestamp => 1, user_agent => 'test' });
	Manager::action_99960($picked);
	is( $window_args->{'app'}, 'office_app', 'the window is built for the office_app app' );
	is( $window_args->{'window_name'}, 'Office',
		'the window is named Office, not the formatted app id Office App' );
	is( $picked->{'rendered'}->[0], 'json', 'the window action answers JSON' );
	is( $picked->{'rendered'}->[1]->{'window'}, '<div class="wind" app="office">Office</div>',
		'the action wraps the window' );
	my $args = $picked->{'template_args'} || {};
	is( $args->{'selected'}->{'file'}, $docx, 'the action selects the picked docx' );
	is( $args->{'selected'}->{'surface'}, 'writer', 'the selected docx is a Writer file' );
	is( $args->{'folder'}, $dir, 'the list is the selected file\'s folder' );
	is( $args->{'folder_label'}, 'Office', 'the folder is named in the house words' );
	my @names = map { $_->{'name'} } @{ $args->{'files'} || [] };
	ok( grep { $_ eq 'memo.docx' } @names, 'the docx is listed' );
	ok( grep { $_ eq 'paper.pdf' } @names, 'the PDF is listed' );
	ok( !grep { $_ eq 'notes.txt' } @names, 'plain text is not listed' );
	ok( !grep { $_ eq 'memo.docx.enc' } @names, 'a sealed file is not listed' );

	my $empty = OfficeTestController->new({ timestamp => 1, user_agent => 'test' });
	Manager::action_99960($empty);
	my $empty_args = $empty->{'template_args'} || {};
	ok( !defined $empty_args->{'selected'}, 'a start-menu open selects no file' );
	ok( scalar @{ $empty_args->{'files'} || [] } >= 2, 'a start-menu open lists the folder\'s office files' );
	is( $empty_args->{'start_surface'}, 'sheet', 'a plain open with nothing remembered starts on the spreadsheet' );
	is( $empty_args->{'last_document'} || '', '', 'and names no last document' );

	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::setting_grabber = sub {
			my ($args) = @_;
			return 'slides' if (($args->{'setting'} || '') eq 'last_surface');
			return '';
		};
		my $remembered = OfficeTestController->new({ timestamp => 1, user_agent => 'test' });
		Manager::action_99960($remembered);
		is( $remembered->{'template_args'}->{'start_surface'}, 'slides',
			'a plain open starts on the surface the person left off on' );
	}

	my $bad = OfficeTestController->new({ file => $txt, timestamp => 1, user_agent => 'test' });
	Manager::action_99960($bad);
	my $bad_args = $bad->{'template_args'} || {};
	like( $bad_args->{'error'} || '', qr/not an office file/, 'a text file is refused by the window' );

	{
		no warnings 'redefine';
		local *Manager::window_maker = sub { die "boom\n" };
		my $failed = OfficeTestController->new({ file => $docx, timestamp => 1, user_agent => 'test' });
		Manager::action_99960($failed);
		is( $failed->{'rendered'}->[0], 'json', 'a failed window builder still answers JSON' );
		is( $failed->{'rendered'}->[1]->{'window'}, '', 'a failed window builder returns no window' );
		like( $failed->{'rendered'}->[1]->{'error'} || '', qr/could not be built/, 'and a readable error' );
	}
}

# --- the window is a read-only shell with a list and a preview --------------
my $template = read_file("$root/templates/apps/office_app.html.ep");
like( $template, qr/id="office"/, 'the window has the Office root' );
unlike( $template, qr/class="office_head"/, 'the contents carry no Office heading or description block' );
like( $template, qr/id="office_files_toggle"/, 'the ribbon carries the Files toggle for the file list' );
like( $template, qr/subs::icon_for\('\/images\/decipherable\/plus\.png'\)/, 'ribbon buttons take their icons from the icon set' );
like( $template, qr/subs::icon_for\('\/images\/decipherable\/folder\.png'\)/, 'the Files button takes the folder icon from the icon set' );
like( $template, qr/class="office_tab[^"]*" data-surface="writer"/, 'there is a Writer tab' );
like( $template, qr/data-surface="sheet"/, 'there is a Spreadsheet tab' );
like( $template, qr/data-surface="slides"/, 'there is a Presentation tab' );
like( $template, qr/id="office_preview"/, 'there is a preview area' );
like( $template, qr/id="office_preview_body"/, 'the preview has its own body' );
like( $template, qr/class="office_file_row/, 'the file list has rows' );
like( $template, qr/id="office_download"/, 'there is a Download control' );
like( $template, qr/id="office_open_with"/, 'there is an Open with control' );
like( $template, qr/class="office_ribbon"/, 'the ribbon along the top is there' );
like( $template, qr/id="office_new"/, 'the ribbon has a New button' );
like( $template, qr/id="office_saved_open"/, 'the ribbon has the Saved documents picker' );
like( $template, qr/id="office_save"/, 'the ribbon has a Save button' );
like( $template, qr/data-start-surface=/, 'the window carries where to start' );
like( $template, qr/id="office_print"/, 'the ribbon has a Print button' );
like( $template, qr/id="office_privacy"/, 'the ribbon has a Private button' );
like( $template, qr/id="office_replace"/, 'the ribbon has a Replace attachment button' );
like( $template, qr/office_context_menu/, 'the shared submenu context menu chrome is styled' );
like( $template, qr/\@media \(max-width: 760px\)/, 'the window has a narrow/phone layout' );
like( $template, qr/office_ribbon \{ flex-wrap: nowrap/, 'the ribbon scrolls sideways on a narrow window instead of wrapping' );
like( $template, qr/office_slides_rail \{ flex: 0 0 auto; flex-direction: row/, 'the slide rail becomes a horizontal strip on a narrow window' );

# --- the client draws locally, with no write path ---------------------------
my $js = js_source('public/js/manager/office.js');
like( $js, qr/function officeOpener\(/, 'the app has an opener entry' );
like( $js, qr/function officeOpenFile\(/, 'the app has the lazy file entry' );
like( $js, qr/function officePreviewLoad\(/, 'the app has one preview switch' );
like( $js, qr/docx\.renderAsync\(/, 'Word previews use docx-preview' );
like( $js, qr/XLSX\.read\(/, 'spreadsheet previews use SheetJS' );
like( $js, qr/pdfjsLib\.getDocument\(/, 'PDF previews use PDF.js' );
like( $js, qr/window\.pdfjsLib\.getDocument\(\{\s*data:\s*source\.slice\(\)/,
	'PDF.js parses a copy, so its buffer transfer cannot detach the saved bytes' );
like( $js, qr/bytes:\s*source\b/, 'the untouched copy is kept for the save' );
like( $js, qr{/js/office/vendor/pdf\.worker\.min\.js}, 'PDF.js uses the local worker' );
like( $js, qr/function officeEnsurePdf\(/, 'PDF.js loads on demand' );
like( $js, qr/function officeEnsurePdfLib\(/, 'the PDF writer loads on demand' );
like( $js, qr{/js/office/vendor/pdf-lib\.min\.js}, 'pdf-lib is local' );
like( $js, qr/PDFLib\.PDFDocument\.load\(/, 'Save builds the copy with pdf-lib' );
like( $js, qr/function officePdfSave\(/, 'the PDF surface has a save' );
like( $js, qr{/manager/office_app/pdf_save}, 'the save goes through the guarded route' );
like( $js, qr/officePdfBase64\(/, 'the copy is sent as base64' );
like( $js, qr/button\('data-pdf-tool', 'highlight'/, 'the PDF surface has a highlight tool' );
like( $js, qr/button\('data-pdf-op', 'rotate'/, 'the PDF surface has page rotation' );
like( $js, qr/button\('data-pdf-op', 'delete'/, 'the PDF surface can leave a page out' );
like( $js, qr{/js/office/vendor/jszip\.min\.js}, 'JSZip loads on demand' );
like( $js, qr{/js/office/vendor/docx-preview\.min\.js}, 'docx-preview loads on demand' );
like( $js, qr{/js/office/vendor/xlsx\.full\.min\.js}, 'SheetJS loads on demand' );
like( $js, qr{/manager/office_app/file}, 'the preview reads through the guarded route' );
like( $js, qr/setAttribute\('sandbox', ''\)/, 'the Word preview is moved into a sandboxed frame' );
like( $js, qr/Content-Security-Policy/, 'the Word frame carries a restrictive CSP' );
like( $js, qr/useBase64URL: true/, 'Word pictures are data URLs, not external fetches' );
like( $js, qr/response\.error/, 'the app reports a window-builder error' );
unlike( $js, qr/\b(?:window\.)?(?:alert|confirm|prompt)\s*\(/,
	'the Office app opens no engine box' );

# --- one window, one edit session -------------------------------------------
# The document bytes and the save routes are the house's; the selected file,
# surface tab, editor instance and dirty/save state belong to the window they
# were chosen in. Two Office windows edit independently.
like( $js, qr/var officeWindows = \{\}/, 'the Office app keeps a slot per window' );
like( $js, qr/function officeWind\(/, 'it resolves the .wind a press came from' );
like( $js, qr/function officeWindowBind\(/, 'and binds it before its surfaces render' );
like( $js, qr/function officePick\(/, 'its lookups go through the window' );
like( $js, qr/querySelectorAll\(selector\)/, 'so two windows may repeat the inner ids' );
like( $js, qr/function officeSessionField\(/, 'the editor session is keyed to the current window' );
like( $js, qr/'officePdf'[\s\S]*'officeSheetEdit'[\s\S]*'officeWriterEdit'[\s\S]*'officeSlidesEdit'/,
	'with the grid, Writer, Slides and PDF state all per window' );
like( $js, qr/function officeWindowSeed\(/, 'a fresh window seeds its slot from its own markup' );
like( $js, qr/function officeWindowTeardown\(/, 'closing a window releases only its session' );
unlike( $js, qr/function officeWindowDetachSurface/, 'using one Office window no longer flushes another' );
like( $js, qr/officeWindowBind\(win\);/, 'an async save or load rebinds the window it started in' );
like( read_file("$root/public/js/manager/ide.js"), qr/officeOpenFile\(/,
	'the IDE opens the Office window for an unsealed file' );
like( read_file("$root/public/js/manager/folders/01_view_and_commands.js"), qr/officeOpenFile\(/,
	'Folders opens the Office window for an unsealed file' );

# --- the app is registered in the lazy maps and the start menu --------------
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like( $core, qr/office_app\s+=> \[qw\(\/js\/manager\/office\.js\)\]/, 'the app script is mapped' );
like( $core, qr/office_app\s+=> \[qw\(officeOpenFile officeOpener\)\]/, 'the entry functions are mapped' );
like( $core, qr/office_toggle => 'office_app'/, 'the start-menu toggle is mapped' );
like( $core, qr{\t/js/manager/office\.js\n}, 'the script is a bundle entry' );

my $menu = read_file("$root/templates/start_menu/start_menu.html.ep");
like( $menu, qr/id="office_toggle"/, 'the start menu carries the Office icon' );

my $help = read_file("$root/perl/help/topics_apps.pl");
like( $help, qr/\$topic\{'office_app'\} = \{/, 'there is an Office help topic' );
like( $help, qr/app => 'office_app'/, 'the topic names the Office app' );
like( $help, qr/Previews of Word, spreadsheet, slide and PDF files/, 'the topic says what it is' );
like( $help, qr/Save a copy/, 'the topic describes saving a PDF copy' );

my $routes = read_file("$root/lib/JawnOS/Routes/manager_office.pm");
like( $routes, qr/\[99960, 'get', '\/manager\/office_app', 'action_99960'\]/, 'the window route is registered' );
like( $routes, qr/\[99961, 'get', '\/manager\/office_app\/file', 'action_99961'\]/, 'the file route is registered' );
like( $routes, qr/\[99962, 'post', '\/manager\/office_app\/pdf_save', 'action_99962'\]/, 'the PDF save route is registered' );
like( read_file("$root/lib/JawnOS/Routes.pm"), qr/manager_office/, 'the route module is named in Routes.pm' );

# --- the vendored parsers are the pinned builds -----------------------------
for my $vendor (qw(jszip.min.js docx-preview.min.js xlsx.full.min.js pdf.min.js pdf.worker.min.js pdf-lib.min.js)) {
	my $path = "$root/public/js/office/vendor/$vendor";
	ok( -f $path, "$vendor is vendored" );
	ok( (-s $path || 0) > 50_000, "$vendor is the real build" );
}
like( read_file("$root/public/js/office/vendor/jszip.min.js"), qr/JSZip v3\.10\.1/, 'JSZip 3.10.1' );
like( read_file("$root/public/js/office/vendor/docx-preview.min.js"), qr/docx-preview/, 'docx-preview 0.4.1' );
like( read_file("$root/public/js/office/vendor/xlsx.full.min.js"), qr/xlsx\.js/, 'SheetJS CE 0.18.5' );
like( read_file("$root/public/js/office/vendor/pdf.min.js"), qr/pdfjs|PDF\.js/i, 'PDF.js is vendored' );
like( read_file("$root/public/js/office/vendor/pdf-lib.min.js"), qr/PDFLib/, 'pdf-lib is vendored' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/JSZip 3\.10\.1/, 'JSZip is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/docx-preview 0\.4\.1/, 'docx-preview is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/SheetJS Community Edition 0\.18\.5/, 'SheetJS is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/PDF\.js 3\.11\.174/, 'PDF.js is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/pdf-lib 1\.17\.1/, 'pdf-lib is noticed' );

done_testing();
