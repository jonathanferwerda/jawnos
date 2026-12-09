# tests-for: lib/JawnOS/Manager/Part24.pm lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Controller/manager_folders2.pm public/js/manager/dialog.js public/js/manager/ide.js public/js/manager/folders/01_view_and_commands.js perl/help/topics_apps.pl
# covers:    Office phase 0 - a .docx/.xlsx/.pptx/.pdf is classified as an
#            office file, never read into the IDE textarea, never written by
#            the text Save route, and dispatched to one read-only notice with
#            Download and Open with. CSV and TSV remain ordinary text.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use Mojo::JSON qw(encode_json);
use JawnOSTest;
use RepoSource qw(repo_root);

require JawnOS::Manager::Part24;
require JawnOS::Controller::manager_misc10;
require JawnOS::Controller::manager_folders2;

my $root = repo_root();
my $sandbox = sandbox();
local $subs::home_dir = $sandbox;
my $dir = "$sandbox/office_phase0";
make_path($dir);

my %office = (
	'memo.docx'  => 'writer',
	'memo.doc'   => 'writer',
	'memo.docm'  => 'writer',
	'memo.odt'   => 'writer',
	'budget.xlsx'=> 'sheet',
	'budget.xls' => 'sheet',
	'budget.xlsm'=> 'sheet',
	'budget.ods' => 'sheet',
	'deck.pptx'  => 'slides',
	'deck.ppt'   => 'slides',
	'deck.odp'   => 'slides',
);
foreach my $name ( keys %office ) {
	write_file("$dir/$name", "PK\x03\x04binary\x00$name");
}
write_file("$dir/paper.pdf", "%PDF-1.4\nbinary\n");
write_file("$dir/notes.txt", "plain text\n");
write_file("$dir/sheet.csv", "a,b\n1,2\n");
write_file("$dir/data.tsv", "a\tb\n1\t2\n");
write_file("$dir/captions.vtt", "WEBVTT\n");
write_file("$dir/memo.docx.enc", "sealed");
mkdir "$dir/folder.docx";

# --- the type map knows the family, and leaves text alone -------------------
foreach my $name ( sort keys %office ) {
	my $info = Manager::file_type_recognizer("$dir/$name");
	is( $info->{'type'}, 'office', "$name is an office file" );
	is( $info->{'surface'} // '', $office{$name}, "$name has its surface" );
}

my $pdf = Manager::file_type_recognizer("$dir/paper.pdf");
is( $pdf->{'type'}, 'pdf', 'a PDF keeps its own type' );
is( $pdf->{'surface'}, 'pdf', 'a PDF belongs to the Presentation surface' );

my $txt = Manager::file_type_recognizer("$dir/notes.txt");
is( $txt->{'type'}, 'document', 'plain text is still a document' );
ok( !defined $txt->{'surface'}, 'plain text has no office surface' );

my $csv = Manager::file_type_recognizer("$dir/sheet.csv");
is( $csv->{'type'}, 'document', 'CSV stays text until the Spreadsheet surface' );

my $tsv = Manager::file_type_recognizer("$dir/data.tsv");
is( $tsv->{'type'}, 'document', 'TSV stays text until the Spreadsheet surface' );

my $vtt = Manager::file_type_recognizer("$dir/captions.vtt");
is( $vtt->{'type'}, 'subtitles', 'a .vtt is still subtitles' );

my $odd_pdf = Manager::file_type_recognizer("$dir/srt.pdf");
is( $odd_pdf->{'type'}, 'pdf', 'a PDF whose path contains srt is still a PDF' );

my $sealed = Manager::file_type_recognizer("$dir/memo.docx.enc");
is( $sealed->{'type'}, 'office', 'a sealed .docx is still an office file' );
is( $sealed->{'surface'}, 'writer', 'a sealed .docx keeps its surface' );

my $folder = Manager::file_type_recognizer("$dir/folder.docx");
is( $folder->{'type'}, 'folder', 'a folder named .docx is a folder' );
ok( !exists $folder->{'surface'}, 'a folder has no office surface' );

# --- the editor helper never reads an office file ---------------------------
my $docx = "$dir/memo.docx";
my $before = read_file($docx);
my ($tab, $content, $opened) = Manager::ide_file_open($docx, 'open');
is( $tab, '', 'an office file gets no editor tab' );
is( $content, '', 'an office file is not read as text' );
is( $opened, $docx, 'the helper still names the file' );
is( read_file($docx), $before, 'the office bytes are untouched by the helper' );

# --- the IDE route hands it to Office, not to the textarea ------------------
{
	package Phase0Controller;
	sub new { my ($class, $params) = @_; return bless { params => $params, rendered => undef }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name}; }
	sub render { my ($self, @args) = @_; $self->{'rendered'} = \@args; return $self; }
}

my $open = Phase0Controller->new({ timestamp => 1, file => $docx, location => $dir });
Manager::action_30917($open);
is( $open->{'rendered'}->[0], 'json', 'the IDE answers JSON for an office file' );
my $payload = $open->{'rendered'}->[1];
is( $payload->{'open_app'}, 'office', 'the IDE names the Office app' );
is( $payload->{'content'}, '', 'the IDE sends no text content' );
is( $payload->{'office_surface'}, 'writer', 'the IDE sends the surface' );
is( $payload->{'read_only'}, 1, 'the IDE marks it read-only' );
is( $payload->{'type'}, 'office', 'the IDE sends the office type' );
is( read_file($docx), $before, 'opening through the route leaves the bytes alone' );

# --- the text Save route refuses an office target ---------------------------
my $save = Phase0Controller->new({ timestamp => 1, file => $docx, content => 'text' });
Manager::action_31008($save);
is( $save->{'rendered'}->[0], 'json', 'the text Save answers JSON for an office file' );
is( $save->{'rendered'}->[1]->{'status'}, 'read_only', 'the text Save refuses it' );
is( $save->{'rendered'}->[2], 'status', 'the refusal carries a status' );
is( $save->{'rendered'}->[3], 403, 'the refusal is a 403' );
is( read_file($docx), $before, 'the refused save leaves the bytes alone' );

# --- Folders sends the file to Office, including a stale listing ------------
sub folders_open_response {
	no warnings 'redefine';
	local *Manager::media_unlock_open = sub { 0 };
	local *Manager::folders_display_name = sub { 'Office' };
	my ($file, $type) = @_;
	my $c = Phase0Controller->new({ folders => encode_json({
		type => $type, path => $file, selected => [ { path => $file, type => $type } ]
	}) });
	Manager::action_30651($c);
	return $c->{'rendered'}->[1];
}

my $folders = folders_open_response($docx, 'office');
is( $folders->{'app'}, 'office', 'Folders sends an office type to Office' );
is( $folders->{'target'}, $docx, 'Folders names the clicked file' );
is( $folders->{'office_surface'}, 'writer', 'Folders sends the surface' );
is( $folders->{'office_type'}, 'office', 'Folders sends the type' );

my $stale = folders_open_response($docx, 'document');
is( $stale->{'app'}, 'office', 'a stale document type is reclassified by path' );

my $text = folders_open_response("$dir/notes.txt", 'document');
is( $text->{'app'}, 'ide', 'plain text still opens in the IDE' );

my $pdf_folders = folders_open_response("$dir/paper.pdf", 'pdf');
is( $pdf_folders->{'app'}, 'office', 'a PDF opens in Office' );
is( $pdf_folders->{'office_surface'}, 'pdf', 'a PDF keeps the PDF surface' );

# --- one shared notice, and both apps use it --------------------------------
my $dialog = read_file("$root/public/js/manager/dialog.js");
like( $dialog, qr/function jawnosOfficeReadOnly\(/, 'the dialog layer owns the read-only notice' );
like( $dialog, qr{/manager/download_file\?app=office}, 'the notice downloads the bytes' );
like( $dialog, qr{/manager/folders/open_with}, 'the notice can open the file with another app' );
like( $dialog, qr/unseal it in Folders first/, 'a sealed file is sent to Folders instead of a broken download' );

my $ide = read_file("$root/public/js/manager/ide.js");
like( $ide, qr/response\['open_app'\] == 'office'/, 'the IDE uses the office notice' );
like( $ide, qr/jawnosOfficeReadOnly\(/, 'the IDE calls the shared notice' );

my $folders_js = read_file("$root/public/js/manager/folders/01_view_and_commands.js");
like( $folders_js, qr/response\['app'\] == 'office'/, 'Folders uses the office notice' );
like( $folders_js, qr/jawnosOfficeReadOnly\(/, 'Folders calls the shared notice' );

my $misc = read_file("$root/lib/JawnOS/Controller/manager_misc10.pm");
like( $misc, qr/\$file_type eq 'office' \|\| \$file_type eq 'pdf'/, 'the IDE route checks the type' );
like( $misc, qr/status => 'read_only'/, 'the text Save refuses office files' );

my $folders_pm = read_file("$root/lib/JawnOS/Controller/manager_folders2.pm");
like( $folders_pm, qr/\$type eq 'office' \|\| \$type eq 'pdf'/, 'Folders maps office types to Office' );

my $help = read_file("$root/perl/help/topics_apps.pl");
like( $help, qr/Word, spreadsheet, slide and PDF files are not text/, 'the Folders/IDE help says office files are read-only' );

done_testing();
