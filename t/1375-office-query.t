# tests-for: lib/JawnOS/Domain/GuideOffice.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    one hundred and fifty office statements: 120 reads (document
#           lists by kind, status, visibility and owner, latest and recent
#           documents, search over titles and cleaned text, one document
#           read whole with sealed documents named sealed, counts, the
#           variables a document can resolve, revision history and single
#           versions, embedded assets) and 30 commands (office_intent_plan
#           create and export plans staged to the office_app actions, and
#           declines for editing body content, file import and reads).
#           Plus declaration, route, controller, browser branch and
#           read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';
eval { require 'JawnOS/Manager/Part36.pm'; 1 } or diag "Part36 unavailable: $@";

my ($fh, $dbfile) = tempfile('jawnos-officeq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table office_document (uuid text, kind text, title text, status text, visibility text, owner text, person text, source text, source_uuid text, appointment_uuid text, version integer, model text, created text, modified text, timestamp text, server_time text, device text, ost text)');
$db->query('create table office_revision (uuid text, document_uuid text, version integer, summary text, model text, export_path text, timestamp text, server_time text, ost text)');
$db->query('create table office_asset (uuid text, document_uuid text, file text, mime text, size integer, sha256 text, timestamp text, server_time text, ost text)');
$db->query('create table cache (uuid text, timestamp text, server_time text, context text, app text, data text, device text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'budget', '5/week,2h/week', 'testing', $device, 'set-testing-budget', $now);

my $doc_n = 0;
sub document {
	my ($fields) = @_;
	$doc_n++;
	my %row = (
		uuid => 'doc-' . $doc_n, kind => 'writer', title => 'Untitled', status => 'active',
		visibility => '', owner => 'testing', person => '', source => 'new', source_uuid => '',
		appointment_uuid => '', version => 1, model => '{}', created => $now, modified => $now,
		timestamp => $now, server_time => $now, device => $device, ost => $now,
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$row{'model'} = encode_json($row{'model'}) if ref $row{'model'} eq 'HASH';
	$db->query(
		'insert into office_document (uuid, kind, title, status, visibility, owner, person, source, source_uuid, appointment_uuid, version, model, created, modified, timestamp, server_time, device, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid kind title status visibility owner person source source_uuid appointment_uuid version model created modified timestamp server_time device ost),
	);
	return $row{'uuid'};
}

my $writer_model = sub {
	my (@texts) = @_;
	return { schema => 1, blocks => [ map { { id => 'b' . $_, type => 'p', runs => [ { t => $texts[$_ - 1] } ] } } 1 .. scalar @texts ] };
};

my $d1 = document({ kind => 'writer', title => 'House report', version => 3, modified => ts(2026, 11, 7, 10),
	model => { schema => 1, blocks => [
		{ id => 'b1', type => 'p', runs => [ { t => 'Alpha report text about testing and budgets.' } ] },
		{ id => 'b2', type => 'list', items => [ { level => 0, runs => [ { t => 'First point about roofs.' } ] } ] },
		{ id => 'b3', type => 'p', runs => [ { t => 'Budget line $testing->budget; shown.' } ] },
	] } });
my $d2 = document({ kind => 'sheet', title => 'Testing budget', version => 2, modified => ts(2026, 11, 5, 10),
	model => { schema => 1, sheets => [ { name => 'Sheet 1', rows => [ [ 'Item', 'Total' ], [ 'Roof repair', 1200 ], [ 'Savings total', 300 ] ] } ] } });
my $d3 = document({ kind => 'slides', title => 'House plans', version => 1, modified => ts(2026, 11, 6, 10),
	model => { schema => 1, slides => [
		{ id => 's1', layout => 'title-body', notes => 'Ask the house about tiles.', shapes => [
			{ id => 'x1', type => 'title', text => 'Kitchen remodel plans' },
			{ id => 'x2', type => 'text', text => 'Budget for the kitchen remodel' },
		] },
	] } });
my $d4 = document({ kind => 'writer', title => 'Old memo', status => 'archived', owner => 'email_test', version => 1, modified => ts(2026, 10, 20, 10),
	model => $writer_model->('Expired memo text about painting.') });
my $d5 = document({ kind => 'writer', title => 'Sealed letter', visibility => 'private', version => 1, modified => ts(2026, 11, 4, 10),
	model => $writer_model->('Secret sealed words about testing.') });
my $d6 = document({ kind => 'sheet', title => 'Garden costs', version => 1, modified => ts(2026, 11, 1, 10),
	model => { schema => 1, sheets => [ { name => 'Sheet 1', rows => [ [ 'Plants', 'Beta garden costs for testing.' ] ] } ] } });

my $rev_n = 0;
sub revision {
	my ($doc_uuid, $version, $summary, $stamp, $model) = @_;
	$rev_n++;
	$db->query('insert into office_revision (uuid, document_uuid, version, summary, model, export_path, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
		'rev-' . $rev_n, $doc_uuid, $version, $summary, encode_json($model || {}), '', $stamp, $stamp, $stamp);
}
revision($d1, 1, 'created', ts(2026, 11, 1, 10), $writer_model->('First draft words.'));
revision($d1, 2, 'save', ts(2026, 11, 3, 10), $writer_model->('Earlier alpha draft about testing.'));
revision($d1, 3, 'save', ts(2026, 11, 7, 10), $writer_model->('Alpha report text about testing and budgets.'));
revision($d2, 1, 'created', ts(2026, 11, 2, 10), { schema => 1, sheets => [ { name => 'Sheet 1', rows => [ [ 'First row' ] ] } ] });

$db->query('insert into office_asset (uuid, document_uuid, file, mime, size, sha256, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
	'asset-1', $d1, '/house/Testing/report.png', 'image/png', 1234, 'abc', $now, $now, $now);
$db->query('insert into office_asset (uuid, document_uuid, file, mime, size, sha256, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
	'asset-2', $d1, '/house/Testing/sealed.png.enc', 'image/png', 99, 'def', $now, $now, $now);

local *subs::rightNow = sub { $now };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# lists (1-10)
	[ 'List my documents.', qa({ mode => 'list' }), qr/Documents \(6\): Nov 07, 2026 House report \(writer document\); Nov 06, 2026 House plans \(presentation\); Nov 05, 2026 Testing budget \(spreadsheet\)/ ],
	[ 'List my spreadsheets.', qa({ mode => 'list', kind => 'sheet' }), qr/Spreadsheets \(2\): Nov 05, 2026 Testing budget \(spreadsheet\); Nov 01, 2026 Garden costs \(spreadsheet\)\./ ],
	[ 'List my presentations.', qa({ mode => 'list', kind => 'slides' }), qr/Presentations \(1\): Nov 06, 2026 House plans \(presentation\)\./ ],
	[ 'List my writer documents.', qa({ mode => 'list', kind => 'writer' }), qr/Writer documents \(3\): Nov 07, 2026 House report/ ],
	[ 'List my archived documents.', qa({ mode => 'list', status => 'archived' }), qr/Documents \(1\): Oct 20, 2026 Old memo \(writer document\)\./ ],
	[ 'List my active spreadsheets.', qa({ mode => 'list', kind => 'sheet', status => 'active' }), qr/Spreadsheets \(2\):/ ],
	[ 'List my private documents.', qa({ mode => 'list', visibility => 'private' }), qr/Documents \(1\): Nov 04, 2026 Sealed letter \(writer document\) \[sealed\]\./ ],
	[ 'List my public documents.', qa({ mode => 'list', visibility => 'public', count => 20 }), qr/Documents \(5\):/ ],
	[ 'List documents owned by email_test.', qa({ mode => 'list', owner => 'email_test' }), qr/Documents \(1\): Oct 20, 2026 Old memo/ ],
	[ 'Show two documents only.', qa({ mode => 'list', count => 2 }), qr/Documents \(6\): .*; and 4 more/ ],
	# latest and recent (11-20)
	[ 'What is my most recent document?', qa({ mode => 'latest' }), qr/Most recent documents: House report \(writer document, Nov 07, 2026\): Alpha report text/ ],
	[ 'What is my newest spreadsheet?', qa({ mode => 'latest', kind => 'sheet' }), qr/Most recent spreadsheets: Testing budget \(spreadsheet, Nov 05, 2026\): Item Total Roof repair/ ],
	[ 'What is my latest presentation?', qa({ mode => 'latest', kind => 'slides' }), qr/Most recent presentations: House plans \(presentation, Nov 06, 2026\): Kitchen remodel plans/ ],
	[ 'What is my latest writer document?', qa({ mode => 'latest', kind => 'writer' }), qr/Most recent writer documents: House report/ ],
	[ 'Show my recent documents.', qa({ mode => 'recent' }), qr/Recent documents \(6\): Nov 07, 2026 House report/ ],
	[ 'Show my recent spreadsheets.', qa({ mode => 'recent', kind => 'sheet' }), qr/Recent documents \(2\): Nov 05, 2026 Testing budget/ ],
	[ 'Show one recent document.', qa({ mode => 'recent', count => 1 }), qr/Recent documents \(6\): Nov 07, 2026 House report \(writer document\); and 5 more/ ],
	[ 'What did I work on most recently in Office?', qa({ mode => 'latest' }), qr/House report/ ],
	[ 'What is the newest deck?', qa({ mode => 'latest', kind => 'slides' }), qr/House plans/ ],
	[ 'Show the latest document, capitalised kind.', qa({ mode => 'latest', kind => 'Sheet' }), qr/Testing budget/ ],
	# search (21-40)
	[ 'Search my documents for testing.', qa({ mode => 'search', q => 'testing' }), qr/3 matches for testing: Nov 07, 2026 House report \(writer document\); Nov 05, 2026 Testing budget \(spreadsheet\); Nov 01, 2026 Garden costs \(spreadsheet\)\./ ],
	[ 'Search my documents for alpha.', qa({ mode => 'search', q => 'alpha' }), qr/1 match for alpha: Nov 07, 2026 House report/ ],
	[ 'Search my documents for roofs.', qa({ mode => 'search', q => 'roofs' }), qr/1 match for roofs/ ],
	[ 'Search my documents for kitchen.', qa({ mode => 'search', q => 'kitchen' }), qr/1 match for kitchen: Nov 06, 2026 House plans/ ],
	[ 'Search my documents for tiles.', qa({ mode => 'search', q => 'tiles' }), qr/House plans/ ],
	[ 'Search my documents for painting.', qa({ mode => 'search', q => 'painting' }), qr/Old memo/ ],
	[ 'Search my documents for plants.', qa({ mode => 'search', q => 'plants' }), qr/Garden costs/ ],
	[ 'Search my documents for zzznope.', qa({ mode => 'search', q => 'zzznope' }), qr/No documents match zzznope/ ],
	[ 'Search my spreadsheets for testing.', qa({ mode => 'search', q => 'testing', kind => 'sheet' }), qr/2 matches for testing: Nov 05, 2026 Testing budget/ ],
	[ 'Search my spreadsheets for kitchen.', qa({ mode => 'search', q => 'kitchen', kind => 'sheet' }), qr/No spreadsheets match kitchen/ ],
	[ 'Search my documents for secret sealed words.', qa({ mode => 'search', q => 'secret sealed words' }), qr/No documents match secret sealed words/ ],
	[ 'Search my documents for sealed letter by title.', qa({ mode => 'search', q => 'Sealed letter' }), qr/1 match for Sealed letter: Nov 04, 2026 Sealed letter/ ],
	[ 'Search with count one.', qa({ mode => 'search', q => 'testing', count => 1 }), qr/3 matches for testing: .*; and 2 more/s ],
	[ 'Search my documents for Alpha, capitalised.', qa({ mode => 'search', q => 'Alpha' }), qr/1 match for Alpha/ ],
	[ 'Search my documents for budget.', qa({ mode => 'search', q => 'budget' }), qr/3 matches for budget: Nov 07, 2026 House report.*Nov 06, 2026 House plans.*Nov 05, 2026 Testing budget/s ],
	[ 'Search my documents for report.', qa({ mode => 'search', q => 'report' }), qr/1 match for report: Nov 07, 2026 House report/ ],
	[ 'Search my documents for the savings total row.', qa({ mode => 'search', q => 'Savings total' }), qr/Testing budget/ ],
	[ 'Search my presentations for remodel.', qa({ mode => 'search', q => 'remodel', kind => 'slides' }), qr/1 match for remodel/ ],
	[ 'Search my documents with no words named.', qa({ mode => 'search' }), qr/Name the words to search the documents for/ ],
	[ 'Search my documents for expired.', qa({ mode => 'search', q => 'Expired' }), qr/Old memo/ ],
	# one document (41-60)
	[ 'Read the house report.', qa({ mode => 'document', uuid => $d1 }), qr/^House report \(writer document, active, version 3, modified Nov 07, 2026\): Alpha report text about testing and budgets\. First point about roofs\./ ],
	[ 'Read the testing budget sheet.', qa({ mode => 'document', uuid => $d2 }), qr/^Testing budget \(spreadsheet, active, version 2, modified Nov 05, 2026\): Item Total Roof repair 1200 Savings total 300\./ ],
	[ 'Read the house plans deck.', qa({ mode => 'document', uuid => $d3 }), qr/^House plans \(presentation, active, version 1, modified Nov 06, 2026\): Kitchen remodel plans Budget for the kitchen remodel Ask the house about tiles\./ ],
	[ 'Read the old memo.', qa({ mode => 'document', uuid => $d4 }), qr/^Old memo \(writer document, archived, version 1, modified Oct 20, 2026\): Expired memo text about painting\./ ],
	[ 'Read the sealed letter.', qa({ mode => 'document', uuid => $d5 }), qr/^Sealed letter \(writer document, active, version 1, modified Nov 04, 2026, private\) is sealed \(private\): its text is not read\./ ],
	[ 'Read the house report by its words.', qa({ mode => 'document', q => 'house report' }), qr/^House report \(writer document/ ],
	[ 'Read the garden costs by its words.', qa({ mode => 'document', q => 'Garden' }), qr/^Garden costs \(spreadsheet/ ],
	[ 'Read the newest document.', qa({ mode => 'document' }), qr/^House report \(writer document/ ],
	[ 'Read a document that is not there.', qa({ mode => 'document', uuid => 'no-such-document' }), qr/No document matches that/ ],
	[ 'Read zzznope words.', qa({ mode => 'document', q => 'zzznope' }), qr/No document matches that/ ],
	[ 'Read the testing budget by title words.', qa({ mode => 'document', title => 'Testing budget' }), qr/^Testing budget \(spreadsheet/ ],
	[ 'Read the sealed letter by title.', qa({ mode => 'document', title => 'Sealed letter' }), qr/is sealed \(private\): its text is not read/ ],
	[ 'Read mode spelled read.', { timestamp => $now, mode => 'read', uuid => $d2 }, qr/^Testing budget/ ],
	[ 'Read the house plans speaker notes included.', qa({ mode => 'document', uuid => $d3 }), qr/Ask the house about tiles\./ ],
	[ 'Read the garden sheet rows.', qa({ mode => 'document', uuid => $d6 }), qr/^Garden costs \(spreadsheet, active, version 1, modified Nov 01, 2026\): Plants Beta garden costs for testing\./ ],
	[ 'Read with a sheet kind filter.', qa({ mode => 'document', kind => 'sheet' }), qr/^Testing budget \(spreadsheet/ ],
	[ 'Read with a slides kind filter.', qa({ mode => 'document', kind => 'slides' }), qr/^House plans \(presentation/ ],
	[ 'Read the sealed document by words never leaks its text.', qa({ mode => 'document', q => 'Sealed' }), qr/is sealed \(private\)/ ],
	[ 'Read the house report again, words.', qa({ mode => 'document', search => 'House report' }), qr/^House report/ ],
	[ 'Read the old memo by uuid again.', qa({ mode => 'document', uuid => $d4 }), qr/archived/ ],
	# counts (61-70)
	[ 'How many documents do I have?', qa({ mode => 'counts' }), qr/^6 documents: writer documents \(3\), spreadsheets \(2\), presentations \(1\); active \(5\), archived \(1\) by status; 1 private\./ ],
	[ 'How many spreadsheets do I have?', qa({ mode => 'counts', kind => 'sheet' }), qr/^2 spreadsheets: spreadsheets \(2\); active \(2\) by status\./ ],
	[ 'How many presentations do I have?', qa({ mode => 'counts', kind => 'slides' }), qr/^1 presentations: presentations \(1\); active \(1\) by status\./ ],
	[ 'How many writer documents do I have?', qa({ mode => 'counts', kind => 'writer' }), qr/writer documents \(3\)/ ],
	[ 'How many archived documents are there?', qa({ mode => 'counts', status => 'archived' }), qr/^1 documents: writer documents \(1\); archived \(1\) by status\./ ],
	[ 'How many private documents are there?', qa({ mode => 'counts', visibility => 'private' }), qr/^1 documents: writer documents \(1\); active \(1\) by status; 1 private\./ ],
	[ 'Document counts, in words.', qa({ mode => 'counts' }), qr/^6 documents:/ ],
	[ 'How many documents does email_test own?', qa({ mode => 'counts', owner => 'email_test' }), qr/^1 documents:/ ],
	[ 'How many public documents are there?', qa({ mode => 'counts', visibility => 'public' }), qr/^5 documents:/ ],
	[ 'How many spreadsheets are active?', qa({ mode => 'counts', kind => 'sheet', status => 'active' }), qr/^2 spreadsheets:/ ],
	# variables (71-80)
	[ 'What variables can the house report resolve?', qa({ mode => 'variables', uuid => $d1 }), qr/House report variables: \$self->name, \$self->email/ ],
	[ 'What variables can the house report resolve, words again.', qa({ mode => 'variables', q => 'House report' }), qr/in its text: \$testing->budget/ ],
	[ 'What is the budget variable in the house report?', qa({ mode => 'variables', uuid => $d1, variable => '$testing->budget' }), qr/House report: \$testing->budget (?:resolves to|is) .*\.|House report: \$testing->budget has no value/ ],
	[ 'What variables can the testing budget resolve?', qa({ mode => 'variables', uuid => $d2 }), qr/Testing budget variables: \$self->name/ ],
	[ 'What variables can the house plans resolve?', qa({ mode => 'variables', uuid => $d3 }), qr/House plans variables: \$self->name/ ],
	[ 'What variables can the newest document resolve?', qa({ mode => 'variables' }), qr/House report variables:/ ],
	[ 'What variables can the sealed letter resolve?', qa({ mode => 'variables', uuid => $d5 }), qr/Sealed letter is sealed \(private\): its variables are not read\./ ],
	[ 'What variables can a missing document resolve?', qa({ mode => 'variables', uuid => 'no-such-document' }), qr/No document matches that/ ],
	[ 'What variables can the garden sheet resolve?', qa({ mode => 'variables', uuid => $d6 }), qr/Garden costs variables: \$self->name/ ],
	[ 'Name one variable the house report does not carry.', qa({ mode => 'variables', uuid => $d1, variable => '$testing->nope' }), qr/House report: \$testing->nope/ ],
	# revisions (81-95)
	[ 'What is the history of the house report?', qa({ mode => 'revisions', uuid => $d1 }), qr/History of House report \(3 revisions\): v3 save \(Nov 07, 2026\); v2 save \(Nov 03, 2026\); v1 created \(Nov 01, 2026\)\./ ],
	[ 'Revision history of the house report, mode history.', { timestamp => $now, mode => 'history', uuid => $d1 }, qr/History of House report/ ],
	[ 'What is version 2 of the house report?', qa({ mode => 'revisions', uuid => $d1, version => 2 }), qr/^House report version 2 \(Nov 03, 2026, save\): Earlier alpha draft about testing\./ ],
	[ 'What is version 1 of the house report?', qa({ mode => 'revisions', uuid => $d1, version => 1 }), qr/First draft words\./ ],
	[ 'What is version 9 of the house report?', qa({ mode => 'revisions', uuid => $d1, version => 9 }), qr/House report has no version 9\./ ],
	[ 'What is the history of the testing budget?', qa({ mode => 'revisions', uuid => $d2 }), qr/History of Testing budget \(1 revision\): v1 created \(Nov 02, 2026\)\./ ],
	[ 'What is version 1 of the testing budget?', qa({ mode => 'revisions', uuid => $d2, version => 1 }), qr/First row\./ ],
	[ 'What is the history of the house plans?', qa({ mode => 'revisions', uuid => $d3 }), qr/House plans has no revisions yet\./ ],
	[ 'What is the history of the sealed letter?', qa({ mode => 'revisions', uuid => $d5 }), qr/Sealed letter is sealed \(private\): its history is not read\./ ],
	[ 'History of a missing document.', qa({ mode => 'revisions', uuid => 'no-such-document' }), qr/No document matches that/ ],
	[ 'History of the house report by words.', qa({ mode => 'revisions', q => 'House report' }), qr/History of House report/ ],
	[ 'History with count one.', qa({ mode => 'revisions', uuid => $d1, count => 1 }), qr/History of House report \(3 revisions\): v3 save \(Nov 07, 2026\); and 2 more/ ],
	[ 'Version 3 of the house report.', qa({ mode => 'revisions', uuid => $d1, version => 3 }), qr/^House report version 3 \(Nov 07, 2026, save\): Alpha report text/ ],
	[ 'History of the newest document.', qa({ mode => 'revisions' }), qr/History of House report/ ],
	[ 'History of the garden sheet by words.', qa({ mode => 'revisions', q => 'Garden' }), qr/Garden costs has no revisions yet/ ],
	# assets (96-110)
	[ 'What assets does the house report have?', qa({ mode => 'assets', uuid => $d1 }), qr/House report has 2 assets: \(sealed asset\) \(image\/png, 99 bytes\); report\.png \(image\/png, 1234 bytes\)\./ ],
	[ 'Assets of the house report by words.', qa({ mode => 'assets', q => 'House report' }), qr/House report has 2 assets:/ ],
	[ 'What assets does the testing budget have?', qa({ mode => 'assets', uuid => $d2 }), qr/Testing budget has no assets\./ ],
	[ 'What assets does the house plans deck have?', qa({ mode => 'assets', uuid => $d3 }), qr/House plans has no assets\./ ],
	[ 'What assets does the sealed letter have?', qa({ mode => 'assets', uuid => $d5 }), qr/Sealed letter is sealed \(private\): its assets are not listed\./ ],
	[ 'Assets of a missing document.', qa({ mode => 'assets', uuid => 'no-such-document' }), qr/No document matches that/ ],
	[ 'Assets of the newest document.', qa({ mode => 'assets' }), qr/House report has 2 assets:/ ],
	[ 'Assets of the garden sheet.', qa({ mode => 'assets', uuid => $d6 }), qr/Garden costs has no assets\./ ],
	[ 'Assets with count one.', qa({ mode => 'assets', uuid => $d1, count => 1 }), qr/House report has 2 assets: .*; and 1 more/ ],
	[ 'Assets of the old memo.', qa({ mode => 'assets', uuid => $d4 }), qr/Old memo has no assets\./ ],
	[ 'Assets of the house plans by words.', qa({ mode => 'assets', q => 'House plans' }), qr/House plans has no assets\./ ],
	[ 'Assets of the testing budget by words.', qa({ mode => 'assets', q => 'Testing budget' }), qr/Testing budget has no assets\./ ],
	[ 'Assets, mode assets spelled out.', { timestamp => $now, mode => 'assets', title => 'House report' }, qr/House report has 2 assets:/ ],
	[ 'Assets of the sealed letter by words.', qa({ mode => 'assets', q => 'Sealed' }), qr/is sealed \(private\)/ ],
	[ 'Assets of the newest spreadsheet.', qa({ mode => 'assets', kind => 'sheet' }), qr/Testing budget has no assets\./ ],
	# edges (111-120)
	[ 'An office mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that office question/ ],
	[ 'List with a kind nobody writes.', qa({ mode => 'list', kind => 'banana' }), qr/Documents \(6\):/ ],
	[ 'Documents with no mode named.', qa({}), qr/Documents \(6\):/ ],
	[ 'Search with the search arg instead of q.', qa({ mode => 'search', search => 'alpha' }), qr/1 match for alpha/ ],
	[ 'Document read with the open spelling.', { timestamp => $now, mode => 'open', uuid => $d1 }, qr/^House report/ ],
	[ 'Counts at an October anchor still count the shelf.', { timestamp => ts(2026, 10, 31, 12), mode => 'counts' }, qr/^6 documents:/ ],
	[ 'Search for testing with a huge count.', qa({ mode => 'search', q => 'testing', count => 99 }), qr/3 matches for testing/ ],
	[ 'List at count zero falls back to five.', qa({ mode => 'list', count => 0 }), qr/Documents \(6\): .*; and 1 more/ ],
	[ 'Latest writer document never leaks sealed text.', qa({ mode => 'latest', kind => 'writer', owner => 'testing' }), qr/House report/ ],
	[ 'Search archived only for painting.', qa({ mode => 'search', q => 'painting', status => 'archived' }), qr/1 match for painting/ ],
);

is(scalar @reads, 120, 'the hundred and twenty office read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_office_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport'
		|| (($args->{'mode'} // '') eq 'search' && !length(($args->{'q'} // '') . ($args->{'search'} // '')));
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ commands: office_intent_plan
sub plan {
	my ($question) = @_;
	return eval { &help::office_intent_plan($question) };
}

my @commands = (
	# create (1-15)
	[ 'Create a spreadsheet called testing budget.', 'office_app', 'create', { kind => 'sheet', title => 'testing budget' } ],
	[ 'Make a presentation titled house plans.', 'office_app', 'create', { kind => 'slides', title => 'house plans' } ],
	[ 'Create a new writer document titled alpha memo.', 'office_app', 'create', { kind => 'writer', title => 'alpha memo' } ],
	[ 'New deck named garden slides.', 'office_app', 'create', { kind => 'slides', title => 'garden slides' } ],
	[ 'Please create a sheet called march totals.', 'office_app', 'create', { kind => 'sheet', title => 'march totals' } ],
	[ 'Start a writer page called plain letter.', 'office_app', 'create', { kind => 'writer', title => 'plain letter' } ],
	[ 'Create a spreadsheet testing budget.', 'office_app', 'create', { kind => 'sheet', title => 'testing budget' } ],
	[ 'Make a blank presentation called kitchen plans.', 'office_app', 'create', { kind => 'slides', title => 'kitchen plans' } ],
	[ 'Create a writer document called roof quote.', 'office_app', 'create', { kind => 'writer', title => 'roof quote' } ],
	[ 'New sheet named garden costs.', 'office_app', 'create', { kind => 'sheet', title => 'garden costs' } ],
	[ 'Please make a deck called testing slides.', 'office_app', 'create', { kind => 'slides', title => 'testing slides' } ],
	[ 'Create an office spreadsheet called alpha sheet.', 'office_app', 'create', { kind => 'sheet', title => 'alpha sheet' } ],
	[ 'Create a presentation called beta deck.', 'office_app', 'create', { kind => 'slides', title => 'beta deck' } ],
	[ 'Make a writer page titled gamma letter.', 'office_app', 'create', { kind => 'writer', title => 'gamma letter' } ],
	[ 'Create a new spreadsheet called delta budget.', 'office_app', 'create', { kind => 'sheet', title => 'delta budget' } ],
	# export (16-25)
	[ 'Export the testing budget spreadsheet as csv.', 'office_app', 'export', { uuid => $d2, format => 'csv' } ],
	[ 'Export testing budget as tsv.', 'office_app', 'export', { uuid => $d2, format => 'tsv' } ],
	[ 'Please export the testing budget sheet.', 'office_app', 'export', { uuid => $d2, format => 'csv' } ],
	[ 'Export garden costs spreadsheet as csv.', 'office_app', 'export', { uuid => $d6, format => 'csv' } ],
	[ 'Export testing budget.', 'office_app', 'export', { uuid => $d2, format => 'csv' } ],
	[ 'Export garden costs as tsv.', 'office_app', 'export', { uuid => $d6, format => 'tsv' } ],
	[ 'Export the testing budget document as csv.', 'office_app', 'export', { uuid => $d2, format => 'csv' } ],
	[ 'EXPORT THE TESTING BUDGET SPREADSHEET AS CSV.', 'office_app', 'export', { uuid => $d2, format => 'csv' } ],
	[ 'Export the house report spreadsheet as csv.', undef, undef, undef ],
	[ 'Export no such sheet as csv.', undef, undef, undef ],
	# declines (26-30)
	[ 'Write hello in the house report.', undef, undef, undef ],
	[ 'Import the file at testing.csv.', undef, undef, undef ],
	[ 'Edit the testing budget spreadsheet.', undef, undef, undef ],
	[ 'Add a row to the testing budget.', undef, undef, undef ],
	[ 'What spreadsheets do I have?', undef, undef, undef ],
);

is(scalar @commands, 30, 'the thirty office command statements are all here');
foreach my $vector (@commands) {
	my ($question, $app, $do, $params) = @{$vector};
	my $p = plan($question);
	if (!defined $app) {
		ok(!$p, "office plan declines: $question");
		next;
	}
	ok($p && ($p->{'action'} // '') eq 'app' && ($p->{'app'} // '') eq $app && ($p->{'do'} // '') eq $do && $p->{'final'},
		"office plan stages $do: $question");
	is_deeply($p->{'params'} // {}, $params, "office plan params: $question");
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'office_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds office_query');
like($tool->{'desc'} // '', qr/house Office documents/, 'its words name the house documents');
ok($tool && ($tool->{'args'} // {})->{'kind'}, 'it takes a kind');
ok($tool && ($tool->{'args'} // {})->{'uuid'}, 'it takes a uuid');
my ($fallback) = grep { ($_->{'name'} // '') eq 'office_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('office_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/office_query'}, 'action_37736', 'the office route names its action');
ok(defined &main::Manager::action_37736, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/office_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'office_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/office_query => \{ path => '\/manager\/help\/office_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?office_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/office_query');
$c->req->url->query({ mode => 'list', kind => 'sheet', timestamp => $now });
&main::Manager::action_37736($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Testing budget/, 'with the spreadsheets');

$c = $controller->('/manager/help/office_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37736($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
