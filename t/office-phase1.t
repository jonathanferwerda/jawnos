# tests-for: lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm lib/JawnOS/Routes.pm lib/JawnOS/Manager/Core1_tables_hooks.pm templates/apps/office_app.html.ep templates/start_menu/start_menu.html.ep public/js/manager/office.js public/js/manager/ide.js public/js/manager/folders/01_view_and_commands.js public/js/office/vendor/jszip.min.js public/js/office/vendor/docx-preview.min.js public/js/office/vendor/xlsx.full.min.js public/js/office/vendor/pdf.min.js public/js/office/vendor/pdf.worker.min.js perl/help/topics_apps.pl docs/THIRD-PARTY.md
# covers:    Office phase 1 - the read-only window, its file list and the
#            preview route. The route serves only real office/PDF bytes inside
#            the house roots, refuses sealed and non-office paths, and the
#            window lists files and renders them locally with no write path.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use JawnOSTest;
use RepoSource qw(repo_root);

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

my ($docx_c, $docx_r) = office_preview_response($docx);
is( $docx_r->{'data'}, $docx_bytes, 'the preview route serves the docx bytes' );
like( $docx_r->{'content_type'}, qr/wordprocessingml/, 'a docx gets the Word content type' );
is( $docx_c->{'res'}->headers->header('X-Content-Type-Options'), 'nosniff',
	'the preview sets nosniff' );

my (undef, $pdf_r) = office_preview_response($pdf);
is( $pdf_r->{'content_type'}, 'application/pdf', 'a PDF gets the PDF content type' );

my (undef, $txt_r) = office_preview_response($txt);
is( $txt_r->{'status'}, 404, 'plain text is not served by the preview route' );

my (undef, $sealed_r) = office_preview_response($sealed);
is( $sealed_r->{'status'}, 404, 'a sealed file is not served by the preview route' );

my (undef, $outside_r) = office_preview_response('/etc/passwd');
is( $outside_r->{'status'}, 404, 'a path outside the roots is refused' );

# --- the window action selects, lists and refuses ---------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		return { folder_selector => $dir } if (($args->{'app'} || '') eq 'ide');
		return '';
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
	local *Manager::window_maker = sub { return '<div class="wind" app="office">Office</div>'; };

	my $picked = OfficeTestController->new({ file => $docx, timestamp => 1, user_agent => 'test' });
	Manager::action_99960($picked);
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
like( $template, qr/Read-only preview/, 'the window says it is read-only' );
like( $template, qr/class="office_tab[^"]*" data-surface="writer"/, 'there is a Writer tab' );
like( $template, qr/data-surface="sheet"/, 'there is a Spreadsheet tab' );
like( $template, qr/data-surface="slides"/, 'there is a Presentation tab' );
like( $template, qr/id="office_preview"/, 'there is a preview area' );
like( $template, qr/id="office_preview_body"/, 'the preview has its own body' );
like( $template, qr/class="office_file_row/, 'the file list has rows' );
like( $template, qr/id="office_download"/, 'there is a Download control' );
like( $template, qr/id="office_open_with"/, 'there is an Open with control' );

# --- the client draws locally, with no write path ---------------------------
my $js = read_file("$root/public/js/manager/office.js");
like( $js, qr/function officeOpener\(/, 'the app has an opener entry' );
like( $js, qr/function officeOpenFile\(/, 'the app has the lazy file entry' );
like( $js, qr/function officePreviewLoad\(/, 'the app has one preview switch' );
like( $js, qr/docx\.renderAsync\(/, 'Word previews use docx-preview' );
like( $js, qr/XLSX\.read\(/, 'spreadsheet previews use SheetJS' );
like( $js, qr/pdfjsLib\.getDocument\(/, 'PDF previews use PDF.js' );
like( $js, qr{/js/office/vendor/pdf\.worker\.min\.js}, 'PDF.js uses the local worker' );
like( $js, qr/function officeEnsurePdf\(/, 'PDF.js loads on demand' );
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
like( $help, qr/Read-only previews of Word, spreadsheet, slide and PDF files/, 'the topic says what it is' );

my $routes = read_file("$root/lib/JawnOS/Routes/manager_office.pm");
like( $routes, qr/\[99960, 'get', '\/manager\/office_app', 'action_99960'\]/, 'the window route is registered' );
like( $routes, qr/\[99961, 'get', '\/manager\/office_app\/file', 'action_99961'\]/, 'the file route is registered' );
like( read_file("$root/lib/JawnOS/Routes.pm"), qr/manager_office/, 'the route module is named in Routes.pm' );

# --- the vendored parsers are the pinned builds -----------------------------
for my $vendor (qw(jszip.min.js docx-preview.min.js xlsx.full.min.js pdf.min.js pdf.worker.min.js)) {
	my $path = "$root/public/js/office/vendor/$vendor";
	ok( -f $path, "$vendor is vendored" );
	ok( (-s $path || 0) > 50_000, "$vendor is the real build" );
}
like( read_file("$root/public/js/office/vendor/jszip.min.js"), qr/JSZip v3\.10\.1/, 'JSZip 3.10.1' );
like( read_file("$root/public/js/office/vendor/docx-preview.min.js"), qr/docx-preview/, 'docx-preview 0.4.1' );
like( read_file("$root/public/js/office/vendor/xlsx.full.min.js"), qr/xlsx\.js/, 'SheetJS CE 0.18.5' );
like( read_file("$root/public/js/office/vendor/pdf.min.js"), qr/pdfjs|PDF\.js/i, 'PDF.js is vendored' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/JSZip 3\.10\.1/, 'JSZip is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/docx-preview 0\.4\.1/, 'docx-preview is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/SheetJS Community Edition 0\.18\.5/, 'SheetJS is noticed' );
like( read_file("$root/docs/THIRD-PARTY.md"), qr/PDF\.js 3\.11\.174/, 'PDF.js is noticed' );

done_testing();
