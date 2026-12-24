# tests-for: lib/JawnOS/Office/Store.pm lib/JawnOS/Office/Csv.pm lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm public/js/manager/office.js public/js/manager/office/04_sheet.js public/js/manager/office/06_grid.js public/js/manager/office/08_writer.js public/js/manager/office/10_slides.js templates/apps/office_app.html.ep perl/help/topics_apps.pl
# covers:    Office phase 2 first slice - the document core: house documents
#            with version-checked saves, conflict copies on a stale save,
#            restore, revisions, and a CSV import/export round-trip through
#            the guarded routes. The loose CSV file is read once and never
#            written; the exported text carries the imported rows back.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use Digest::SHA qw(sha256_hex);
use MIME::Base64 qw(decode_base64);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use RepoSource qw(repo_root js_source);
use JawnOS::Office::Store ();
use JawnOS::Office::Csv ();

my $root = repo_root();
my $sandbox = sandbox();
local $subs::home_dir = $sandbox;
my $dir = "$sandbox/office_phase2";
make_path($dir);

subs::preload($_) for qw(
	ui setting_grabber setting_setter rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed
);

require JawnOS::Manager::Part24;
require JawnOS::Controller::manager_office;

# Activity appointments are captured, not written: the store flow is what is
# under test, and the filing asserts the controller filed under office_app.
my @filed;
local *Manager::appointment_writer = sub {
	my ($c, $appt) = @_;
	push @filed, { %{ $appt || {} } };
	return 1;
};

{
	package Office2TestHeaders;
	sub new { return bless { headers => {} }, shift }
	sub header {
		my ($self, $name, $value) = @_;
		$self->{'headers'}->{$name} = $value if defined $value;
		return $self->{'headers'}->{$name};
	}
	package Office2TestRes;
	sub new { return bless { headers => Office2TestHeaders->new }, shift }
	sub headers { return $_[0]->{'headers'}; }
	package Office2TestController;
	sub new { my ($class, $params) = @_; return bless { params => $params, rendered => {}, json => undef, status => 200 }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name}; }
	sub session { my ($self, $name) = @_; return 'approved' if ($name || '') eq 'authentication'; return 'citizen' if ($name || '') eq 'privilege'; return undef; }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = \%args;
		$self->{'json'} = $args{'json'};
		$self->{'status'} = $args{'status'} if defined $args{'status'};
		return $self;
	}
	sub render_to_string { my ($self, %args) = @_; $self->{'template_args'} = \%args; return '<div id="office"></div>'; }
	sub res { my $self = shift; $self->{'res'} ||= Office2TestRes->new; return $self->{'res'}; }
}

sub office_call {
	my ($action, $params) = @_;
	my $c = Office2TestController->new($params || {});
	my $sub = \&{ 'Manager::action_' . $action };
	$sub->($c);
	return $c;
}

sub office_model {
	my ($rows) = @_;
	return encode_json({ schema => 1, sheets => [ { name => 'Sheet1', rows => $rows } ] });
}

# --- the CSV codec ------------------------------------------------------------
is_deeply(
	JawnOS::Office::Csv::office_csv_parse("a,b\n\"x,y\",\"say \"\"hi\"\"\"\n"),
	[ [ 'a', 'b' ], [ 'x,y', 'say "hi"' ] ],
	'csv parse handles quoted commas and doubled quotes'
);
is_deeply(
	JawnOS::Office::Csv::office_csv_parse("a,b\r\n\"line1\nline2\",c\r\n"),
	[ [ 'a', 'b' ], [ "line1\nline2", 'c' ] ],
	'csv parse handles CRLF and an embedded newline'
);
is_deeply(
	JawnOS::Office::Csv::office_csv_parse("a\tb\n", "\t"),
	[ [ 'a', 'b' ] ],
	'tsv parse splits on tabs'
);
is(
	JawnOS::Office::Csv::office_csv_generate([ [ 'a', 'b' ], [ 'x,y', 'say "hi"' ] ]),
	"a,b\n\"x,y\",\"say \"\"hi\"\"\"\n",
	'csv generate quotes the fields that need it'
);
is_deeply(
	JawnOS::Office::Csv::office_csv_parse(JawnOS::Office::Csv::office_csv_generate([ [ '', ' spaced ' ], [ '1', '2.5' ] ])),
	[ [ '', ' spaced ' ], [ '1', '2.5' ] ],
	'csv text round-trips through generate and parse'
);

# --- create, read, save, restore ----------------------------------------------
my $created = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Budget',
	model => office_model([ [ 'a', 'b' ], [ '1', '2' ] ]),
});
is( $created->{'json'}->{'status'}, 'ok', 'a create answers ok' );
is( $created->{'json'}->{'created'}, 1, 'a create reports created' );
my $uuid = $created->{'json'}->{'uuid'} || '';
ok( length $uuid, 'the create mints a document uuid' );
is( scalar(@filed), 1, 'the create files one activity appointment' );
is( $filed[-1]->{'app'}, 'office_app', 'the activity is filed under office_app' );
is( $filed[-1]->{'type'}, 'create', 'as a create' );
ok( !exists $filed[-1]->{'file'},
	'and carries no file: a document id is not a file descriptor' );

my $read = office_call(99963, { uuid => $uuid });
is( $read->{'json'}->{'document'}->{'title'}, 'Budget', 'the read carries the title' );
is( $read->{'json'}->{'document'}->{'version'}, 1, 'the read is at version 1' );
is_deeply( $read->{'json'}->{'model'}->{'sheets'}->[0]->{'rows'}, [ [ 'a', 'b' ], [ '1', '2' ] ],
	'the read carries the model' );
is( scalar @{ $read->{'json'}->{'revisions'} || [] }, 1, 'one revision after the create' );
ok( !exists $read->{'json'}->{'document'}->{'model'}, 'the document envelope carries no model (it travels beside it)' );

my $bad_kind = office_call(99964, { uuid => '', kind => 'banana', title => 'x', model => office_model([]) });
is( $bad_kind->{'status'}, 400, 'an unknown kind is refused' );
is( $bad_kind->{'json'}->{'status'}, 'invalid', 'with the invalid shape' );
my $bad_schema = office_call(99964, { uuid => '', kind => 'sheet', title => 'x', model => encode_json({ schema => 3, sheets => [] }) });
is( $bad_schema->{'status'}, 400, 'a model from an unknown schema is refused' );
my $formula_create = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Calc',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 3, f => '=SUM(A1:A2)' }, 'x' ], [ '1', '2' ] ] } ] }),
});
is( $formula_create->{'json'}->{'status'}, 'ok', 'a schema 2 model with a formula cell is accepted' );
my $bad_formula = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'x',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 1, f => 'SUM(A1)' } ] ] } ] }),
});
is( $bad_formula->{'status'}, 400, 'a formula without = is refused' );
my $extra_key = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'x',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 1, f => '=1', style => 'red' } ] ] } ] }),
});
is( $extra_key->{'status'}, 400, 'a formula cell with an unknown key is refused' );

my $saved = office_call(99964, {
	uuid => $uuid, version => 1, title => 'Budget 2',
	model => office_model([ [ 'a', 'b' ], [ '9', '2' ] ]),
});
is( $saved->{'json'}->{'version'}, 2, 'a save against the read version advances to 2' );

my $no_version = office_call(99964, { uuid => $uuid, model => office_model([]) });
is( $no_version->{'status'}, 400, 'a save without the version it read is refused' );

my $restored = office_call(99966, { uuid => $uuid, version => 1, expected_version => 2 });
is( $restored->{'json'}->{'status'}, 'ok', 'a restore against the head answers ok' );
is( $restored->{'json'}->{'version'}, 3, 'the restore appends version 3' );
my $after_restore = office_call(99963, { uuid => $uuid });
is_deeply( $after_restore->{'json'}->{'model'}->{'sheets'}->[0]->{'rows'}, [ [ 'a', 'b' ], [ '1', '2' ] ],
	'the restore brings the version 1 model forward' );

# --- a stale save keeps both copies --------------------------------------------
my $stale = office_call(99964, {
	uuid => $uuid, version => 1,
	model => office_model([ [ 'x', 'y' ] ]),
});
is( $stale->{'status'}, 409, 'a stale save answers conflict' );
is( $stale->{'json'}->{'status'}, 'conflict', 'with the conflict shape' );
is( $stale->{'json'}->{'version'}, 3, 'naming the head it lost to' );
ok( length($stale->{'json'}->{'conflict_uuid'} || ''), 'and the conflict copy it kept' );
my $after_stale = office_call(99963, { uuid => $uuid });
is( $after_stale->{'json'}->{'document'}->{'version'}, 3, 'the head did not move on the stale save' );
is_deeply( $after_stale->{'json'}->{'model'}->{'sheets'}->[0]->{'rows'}, [ [ 'a', 'b' ], [ '1', '2' ] ],
	'the head model is untouched by the stale save' );
my ($conflict_rev) = grep { $_->{'uuid'} eq ($stale->{'json'}->{'conflict_uuid'} || 'none') } @{ $after_stale->{'json'}->{'revisions'} || [] };
ok( $conflict_rev, 'the losing copy is in the revision list' );
like( $conflict_rev->{'summary'} || '', qr/^conflict copy, based on v1/, 'named as a conflict copy of v1' );
my $conflict_model = JawnOS::Office::Store::office_revision_get_by_uuid($stale->{'json'}->{'conflict_uuid'});
is_deeply( $conflict_model->{'model'}->{'sheets'}->[0]->{'rows'}, [ [ 'x', 'y' ] ],
	'and its model is the submitted losing copy' );

my $rev2 = office_call(99965, { uuid => $uuid, version => 2 });
is_deeply( $rev2->{'json'}->{'model'}->{'sheets'}->[0]->{'rows'}, [ [ 'a', 'b' ], [ '9', '2' ] ],
	'a revision read returns that version\'s model' );
my $missing = office_call(99963, { uuid => 'no-such-document' });
is( $missing->{'status'}, 404, 'an unknown document is 404' );

# --- store assets (the table exists and round-trips) ---------------------------
my $asset = JawnOS::Office::Store::office_asset_put({
	document_uuid => $uuid, file => 'assets/pic.png', mime => 'image/png',
	size => 42, sha256 => 'abc123',
});
ok( $asset->{'ok'}, 'an asset row is stored' );
is( JawnOS::Office::Store::office_asset_get($asset->{'uuid'})->{'mime'}, 'image/png', 'and read back' );
is( scalar @{ JawnOS::Office::Store::office_asset_list($uuid) }, 1, 'listed under its document' );

# --- the asset upload/read routes ---------------------------------------------
# The model keeps an asset id; the route stores the bytes as a house file and
# serves them back. The bytes (not the label) decide the picture type.
my $png_b64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
my $png_bytes = decode_base64($png_b64);
my $uploaded = office_call(99976, { uuid => $uuid, data => "data:image/png;base64,$png_b64" });
is( $uploaded->{'json'}->{'status'}, 'ok', 'an image upload lands' );
my $asset_uuid = $uploaded->{'json'}->{'uuid'} || '';
ok( length $asset_uuid, 'and names the asset row' );
is( $uploaded->{'json'}->{'mime'}, 'image/png', 'with its sniffed type' );
my $asset_row = JawnOS::Office::Store::office_asset_get($asset_uuid);
ok( $asset_row && -f $asset_row->{'file'}, 'the bytes live in a house file' );
is( $asset_row->{'size'}, length $png_bytes, 'the row records the decoded size' );
is( $asset_row->{'sha256'}, sha256_hex($png_bytes), 'and its sha256' );
my $served = office_call(99977, { uuid => $asset_uuid });
is( $served->{'status'}, 200, 'the asset is served' );
is( $served->{'rendered'}->{'data'}, $png_bytes, 'the bytes come back unchanged' );
my $not_image = office_call(99976, { uuid => $uuid, data => 'data:image/png;base64,bm90IGFuIGltYWdl' });
is( $not_image->{'status'}, 400, 'a non-image is refused' );
my $unknown_asset = office_call(99977, { uuid => 'no-such-asset' });
is( $unknown_asset->{'status'}, 404, 'an unknown asset is 404' );

# A private document hides its pictures while the grant is closed, the same
# rule the variables route applies to its model text.
my $made_private = office_call(99974, { uuid => $uuid, visibility => 'private' });
is( $made_private->{'json'}->{'status'}, 'ok', 'the document becomes private' );
{
	local *subs::private_revealed = sub { 0 };
	local *subs::private_reachable_now = sub { 0 };
	my $hidden = office_call(99977, { uuid => $asset_uuid });
	is( $hidden->{'status'}, 403, 'a private document asset is hidden while the grant is closed' );
	my $blocked_upload = office_call(99976, { uuid => $uuid, data => "data:image/png;base64,$png_b64" });
	is( $blocked_upload->{'status'}, 403, 'and no image can be uploaded to it' );
}
{
	local *subs::private_revealed = sub { 1 };
	local *subs::private_reachable_now = sub { 1 };
	my $revealed = office_call(99977, { uuid => $asset_uuid });
	is( $revealed->{'status'}, 200, 'the grant reveals the asset' );
}
office_call(99974, { uuid => $uuid, visibility => 'public' });

# --- a Guide/voice create names a kind, not a model ----------------------------
my $blank_writer = office_call(99964, { kind => 'writer', title => 'Blank letter' });
is( $blank_writer->{'json'}->{'status'}, 'ok', 'a create with only a kind lands' );
my $blank_writer_doc = JawnOS::Office::Store::office_document_get($blank_writer->{'json'}->{'uuid'});
is( ref $blank_writer_doc->{'model'}->{'blocks'}, 'ARRAY', 'with a blank writer model' );
my $blank_sheet = office_call(99964, { kind => 'sheet' });
my $blank_sheet_doc = JawnOS::Office::Store::office_document_get($blank_sheet->{'json'}->{'uuid'});
is( ref $blank_sheet_doc->{'model'}->{'sheets'}, 'ARRAY', 'a blank sheet model' );
my $blank_slides = office_call(99964, { kind => 'slides' });
my $blank_slides_doc = JawnOS::Office::Store::office_document_get($blank_slides->{'json'}->{'uuid'});
is( ref $blank_slides_doc->{'model'}->{'slides'}, 'ARRAY', 'a blank deck model' );
my $save_without_model = office_call(99964, { uuid => $blank_writer->{'json'}->{'uuid'}, version => 1 });
is( $save_without_model->{'status'}, 400, 'a save still needs its model' );

# The client half exists in the shipped sources: one upload helper, and the
# export path resolves asset ids to bytes before a DOCX/PPTX/PDF is built.
like( js_source('public/js/manager/office.js'), qr/function officeAssetUpload\(/,
	'the client uploads an image through its route' );
like( js_source('public/js/manager/office/08_writer.js'), qr/officeAssetResolveForExport\(live\.model/,
	'Writer resolves asset images before export' );
like( js_source('public/js/manager/office/10_slides.js'), qr/officeSlidesAddAssetImage/,
	'Presentation inserts an uploaded image as an asset shape' );
like( read_file("$root/lib/JawnOS/Routes/manager_office.pm"), qr{/manager/office_app/asset},
	'the asset upload/read route is declared' );


# --- CSV import and export ------------------------------------------------------
my $csv_file = "$dir/people.csv";
write_file($csv_file, "name,note\nAda,\"hi, there\"\nGrace,\"say \"\"hi\"\"\"\n");
my $imported = office_call(99967, { file => $csv_file, format => 'csv' });
is( $imported->{'json'}->{'status'}, 'ok', 'the import answers ok' );
is( $imported->{'json'}->{'rows'}, 3, 'with three rows' );
is( $imported->{'json'}->{'cols'}, 2, 'and two columns' );
my $import_uuid = $imported->{'json'}->{'uuid'} || '';
my $import_doc = JawnOS::Office::Store::office_document_get($import_uuid);
is( $import_doc->{'kind'}, 'sheet', 'the import is a spreadsheet document' );
is( $import_doc->{'source'}, 'import', 'sourced as an import' );
is_deeply(
	$import_doc->{'model'}->{'sheets'}->[0]->{'rows'},
	[ [ 'name', 'note' ], [ 'Ada', 'hi, there' ], [ 'Grace', 'say "hi"' ] ],
	'with the parsed rows'
);
is( read_file($csv_file, binmode => ':raw'), "name,note\nAda,\"hi, there\"\nGrace,\"say \"\"hi\"\"\"\n",
	'the loose original is untouched by the import' );

my $exported = office_call(99968, { uuid => $import_uuid, format => 'csv' });
is( $exported->{'json'}->{'status'}, 'ok', 'the export answers ok' );
is( $exported->{'json'}->{'data'}, "name,note\nAda,\"hi, there\"\nGrace,\"say \"\"hi\"\"\"\n",
	'with the rows regenerated as CSV' );
like( $exported->{'json'}->{'filename'}, qr/^people\.csv$/, 'named for the document title' );
is_deeply(
	JawnOS::Office::Csv::office_csv_parse($exported->{'json'}->{'data'}),
	$import_doc->{'model'}->{'sheets'}->[0]->{'rows'},
	'and the export parses back to the imported rows'
);

my $txt_file = "$dir/notes.txt";
write_file($txt_file, "plain text\n");
is( office_call(99967, { file => $txt_file, format => 'csv' })->{'status'}, 403,
	'a text file is not imported as a sheet' );
is( office_call(99967, { file => $csv_file, format => 'xlsx' })->{'status'}, 400,
	'an unsupported import format is refused' );
is( office_call(99968, { uuid => 'no-such-document', format => 'csv' })->{'status'}, 404,
	'an unknown export is 404' );

# --- the window lists and previews CSV alongside office files ------------------
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return ''; };
	local *subs::settings_grabber = sub { return { folder_selector => $dir }; };
	local *subs::setting_setter = sub { 1 };
	local *subs::ide_folder_listing = sub {
		return [
			{ file => $csv_file, short_name => 'people.csv' },
			{ file => $txt_file, short_name => 'notes.txt' },
		];
	};
	local *Manager::folders_display_name = sub { 'Office' };
	local *Manager::window_maker = sub { return '<div class="wind">Office</div>'; };

	my $window = office_call(99960, { file => $csv_file, timestamp => 1, user_agent => 'test' });
	my $args = $window->{'template_args'} || {};
	is( $args->{'selected'}->{'surface'}, 'sheet', 'a picked CSV selects the spreadsheet surface' );
	my @listed = map { $_->{'name'} } @{ $args->{'files'} || [] };
	ok( grep { $_ eq 'people.csv' } @listed, 'the CSV is listed' );
	ok( !grep { $_ eq 'notes.txt' } @listed, 'plain text still is not listed' );
}

{
	my $c = Office2TestController->new({ file => $csv_file });
	my $sub = \&Manager::action_99961;
	$sub->($c);
	is( $c->{'res'}->headers->header('Content-Type'), 'text/csv; charset=UTF-8',
		'the preview route serves a CSV as text/csv' );
}

# --- the documents list, save caps and cell text --------------------------------
my $writer = office_call(99964, {
	uuid => '', kind => 'writer', title => 'Note',
	model => encode_json({ schema => 1, blocks => [] }),
});
is( $writer->{'json'}->{'status'}, 'ok', 'a writer document can be created beside sheets' );
my $writer_uuid = $writer->{'json'}->{'uuid'} || '';

my $list = office_call(99969, { kind => 'sheet' });
is( $list->{'json'}->{'status'}, 'ok', 'the documents list answers ok' );
my @listed_uuids = map { $_->{'uuid'} } @{ $list->{'json'}->{'documents'} || [] };
ok( grep { $_ eq $uuid } @listed_uuids, 'the sheet list carries the saved budget' );
ok( grep { $_ eq $import_uuid } @listed_uuids, 'and the imported sheet' );
ok( !grep { $_ eq $writer_uuid } @listed_uuids, 'but not the writer document' );
my $listed_with_model = grep { exists $_->{'model'} } @{ $list->{'json'}->{'documents'} || [] };
ok( !$listed_with_model, 'list rows carry no model' );
is( office_call(99969, { kind => 'banana' })->{'status'}, 400, 'an unknown list kind is refused' );

my $too_many_rows = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Huge',
	model => office_model([ map { ['x'] } 1 .. 50001 ]),
});
is( $too_many_rows->{'status'}, 413, 'a save over the row cap is refused' );
my $too_many_cols = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Wide',
	model => office_model([ [ map { 'x' } 1 .. 501 ] ]),
});
is( $too_many_cols->{'status'}, 413, 'a save over the column cap is refused' );

is( JawnOS::Office::Csv::office_csv_cell_text({ v => '42', f => '=SUM(A1:A2)' }), '42',
	'an object cell exports its cached value' );
is( JawnOS::Office::Csv::office_csv_cell_text('plain'), 'plain', 'a string cell is itself' );
is( JawnOS::Office::Csv::office_csv_cell_text([ 1, 2 ]), '', 'an array cell is blank' );
my $mixed = JawnOS::Office::Store::office_document_create({
	kind => 'sheet', title => 'Mixed',
	model => { schema => 1, sheets => [ { name => 'S', rows => [ [ { v => '42', f => '=SUM(A1:A2)' }, 'plain' ] ] } ] },
});
ok( $mixed->{'ok'}, 'a mixed-cell document is stored' );
my $mixed_export = office_call(99968, { uuid => $mixed->{'uuid'}, format => 'csv' });
is( $mixed_export->{'json'}->{'data'}, "42,plain\n",
	'and its export carries the cached value, not a blank' );

# --- number-format cells and the variables route ----------------------------------
my $fmt_ok = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Formatted',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 12.5, fmt => '#,##0.00' }, { v => 3, f => '=SUM(A1:A1)', fmt => '0.0%' } ] ] } ] }),
});
is( $fmt_ok->{'json'}->{'status'}, 'ok', 'formatted plain and formula cells are accepted' );
my $fmt_bad = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'x',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 1, fmt => [ 'not', 'text' ] } ] ] } ] }),
});
is( $fmt_bad->{'status'}, 400, 'a non-text format is refused' );
my $fmt_long = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'x',
	model => encode_json({ schema => 2, sheets => [ { name => 'S', rows => [ [ { v => 1, fmt => 'x' x 65 } ] ] } ] }),
});
is( $fmt_long->{'status'}, 400, 'an over-long format is refused' );

# --- grid styles, merges, freeze and column widths ------------------------------
sub sheet_model {
	my ($rows, @extra) = @_;
	return encode_json({ schema => 2, sheets => [ { name => 'S', rows => $rows, @extra } ] });
}
my $json_true = do { require JSON::PP; JSON::PP::true; };
my $json_false = do { require JSON::PP; JSON::PP::false; };
my $styled = office_call(99964, {
	uuid => '', kind => 'sheet', title => 'Styled',
	model => sheet_model(
		[ [ { v => 'Head', style => { b => $json_true, fill => '#DDEEFF', align => 'center' } }, '' ],
		  [ { v => 12.5, fmt => '#,##0.00', style => { color => '#FF0000', align => 'right', sz => 14 } }, 'plain' ] ],
		merges => [ { r1 => 0, c1 => 0, r2 => 0, c2 => 1 } ],
		freeze => { rows => 1, cols => 1 },
		colWidths => [ 140, undef, 28 ],
	),
});
is( $styled->{'json'}->{'status'}, 'ok', 'styled cells with merges, freeze and widths save' );
my $styled_doc = JawnOS::Office::Store::office_document_get($styled->{'json'}->{'uuid'});
is( $styled_doc->{'model'}->{'sheets'}->[0]->{'merges'}->[0]->{'c2'}, 1, 'the merge round-trips' );
is( $styled_doc->{'model'}->{'sheets'}->[0]->{'freeze'}->{'rows'}, 1, 'the freeze round-trips' );

my $styled_bad = sub {
	my ($cell) = @_;
	return office_call(99964, { uuid => '', kind => 'sheet', title => 'x', model => sheet_model([ [ $cell ] ]) })->{'status'};
};
is( $styled_bad->( { v => 'x', style => 'bold' } ), 400, 'a style that is not an object is refused' );
is( $styled_bad->( { v => 'x', style => { wiggle => 1 } } ), 400, 'an unknown style key is refused' );
is( $styled_bad->( { v => 'x', style => { b => 'yes' } } ), 400, 'a style flag that is not boolean is refused' );
is( $styled_bad->( { v => 'x', style => { fill => 'red' } } ), 400, 'a fill that is not a hex colour is refused' );
is( $styled_bad->( { v => 'x', style => { sz => 'big' } } ), 400, 'a non-numeric style size is refused' );
is( $styled_bad->( { v => 'x', style => { sz => 99 } } ), 400, 'an oversized style size is refused' );
is( $styled_bad->( { v => 'x', style => { align => 'middle' } } ), 400, 'an unknown alignment is refused' );

my $merge_bad = sub {
	my ($merges, $rows) = @_;
	return office_call(99964, { uuid => '', kind => 'sheet', title => 'x', model => sheet_model($rows || [ [ 'a', '' ], [ '', 'b' ] ], merges => $merges) })->{'status'};
};
is( $merge_bad->( [ { r1 => 0, c1 => 0, r2 => 0, c2 => 0 } ] ), 400, 'a single-cell merge is refused' );
is( $merge_bad->( [ { r1 => 0, c1 => 0, r2 => 1, c2 => 1 } ] ), 400, 'a merge over a filled slave is refused' );
is( $merge_bad->( [ { r1 => 0, c1 => 0, r2 => 0, c2 => 1 }, { r1 => 0, c1 => 1, r2 => 1, c2 => 1 } ], [ [ 'a', '' ], [ '', '' ] ] ), 400, 'overlapping merges are refused' );
is( $merge_bad->( [ { r1 => 0, c1 => 0, r2 => 0, c2 => 500 } ], [ [ 'a', '' ] ] ), 400, 'a merge past the column cap is refused' );
is( office_call(99964, { uuid => '', kind => 'sheet', title => 'x',
	model => sheet_model([ map { [ '', '' ] } 1 .. 257 ], merges => [ map { { r1 => $_, c1 => 0, r2 => $_, c2 => 1 } } 0 .. 256 ]) })->{'status'},
	413, 'more than 256 merges is refused' );
is( office_call(99964, { uuid => '', kind => 'sheet', title => 'x',
	model => sheet_model([ [ 'a' ] ], freeze => { rows => 21, cols => 0 }) })->{'status'},
	400, 'a freeze over twenty rows is refused' );
is( office_call(99964, { uuid => '', kind => 'sheet', title => 'x',
	model => sheet_model([ [ 'a' ] ], freeze => { rows => 1, pane => 2 }) })->{'status'},
	400, 'an unknown freeze key is refused' );
is( office_call(99964, { uuid => '', kind => 'sheet', title => 'x',
	model => sheet_model([ [ 'a' ] ], colWidths => [ 27 ]) })->{'status'},
	400, 'a column width under the minimum is refused' );
is( office_call(99964, { uuid => '', kind => 'sheet', title => 'x',
	model => sheet_model([ [ 'a' ] ], colWidths => [ map { 100 } 1 .. 501 ]) })->{'status'},
	413, 'more than five hundred column widths is refused' );

# --- writer documents ------------------------------------------------------------
sub writer_model {
	my ($blocks, @extra) = @_;
	return encode_json({ schema => 1, blocks => $blocks, @extra });
}
my $writer_ok = office_call(99964, {
	uuid => '', kind => 'writer', title => 'Memo',
	model => writer_model([
		{ id => 'b1', type => 'h1', runs => [ { t => 'Title' } ] },
		{ id => 'b2', type => 'p', runs => [ { t => 'Bold ', b => $json_true }, { t => 'link', link => 'https://example.test/' } ] },
		{ id => 'b3', type => 'list', ordered => $json_false, items => [ { level => 0, runs => [ { t => 'one' } ] } ] },
		{ id => 'b4', type => 'table', header => 1, cols => [ 50, 50 ], rows => [ [ { blocks => [ { id => 'c1', type => 'p', runs => [ { t => 'H' } ] } ] } ] ] },
		{ id => 'b5', type => 'image', src => 'data:image/png;base64,iVBORw0KGgo=', alt => 'dot' },
		{ id => 'b6', type => 'break' },
		{ id => 'b7', type => 'placeholder', kind => 'chart', text => '[Chart]' },
	]),
});
is( $writer_ok->{'json'}->{'status'}, 'ok', 'a writer document with every block kind saves' );
my $writer_bad = sub {
	my ($model) = @_;
	return office_call(99964, { uuid => '', kind => 'writer', title => 'x', model => $model })->{'status'};
};
is( $writer_bad->(encode_json({ schema => 1 })), 400, 'a writer model without blocks is refused' );
is( $writer_bad->(writer_model([ { type => 'banana', runs => [] } ])), 400, 'an unknown block type is refused' );
is( $writer_bad->(writer_model([ { type => 'p', runs => 'nope' } ])), 400, 'runs that are not a list are refused' );
is( $writer_bad->(writer_model([ { type => 'p', runs => [ { t => 'x', b => 'yes' } ] } ])), 400, 'a string run flag is refused' );
is( $writer_bad->(writer_model([ { type => 'p', align => 'sideways', runs => [] } ])), 400, 'an unknown alignment is refused' );
is( $writer_bad->(writer_model([ { type => 'image', src => 'https://example.test/x.png' } ])), 400, 'a remote image source is refused' );
is( $writer_bad->(writer_model([ { type => 'image' } ])), 400, 'an image without a source is refused' );
is( $writer_bad->(writer_model([ map { { id => "b$_", type => 'p', runs => [] } } 1 .. 10001 ])), 413, 'over ten thousand blocks is refused' );
my $deep_p = { type => 'p', runs => [] };
my $deep_t4 = { type => 'table', rows => [ [ { blocks => [ $deep_p ] } ] ] };
my $deep_t3 = { type => 'table', rows => [ [ { blocks => [ $deep_t4 ] } ] ] };
my $deep_t2 = { type => 'table', rows => [ [ { blocks => [ $deep_t3 ] } ] ] };
my $deep = { type => 'table', rows => [ [ { blocks => [ $deep_t2 ] } ] ] };
is( $writer_bad->(writer_model([ $deep ])), 400, 'blocks nested past depth three are refused' );
is( $writer_bad->(writer_model([ { type => 'table', rows => 'nope' } ])), 400, 'a table without rows is refused' );

my $writer_attach = office_call(99964, {
	uuid => '', kind => 'writer', title => 'Attached', source => 'attachment', appointment_uuid => 'appt123',
	model => writer_model([ { type => 'p', runs => [ { t => 'hi' } ] } ]),
});
is( $writer_attach->{'json'}->{'status'}, 'ok', 'an attachment-sourced writer document saves' );
my $attached_doc = JawnOS::Office::Store::office_document_get($writer_attach->{'json'}->{'uuid'});
is( $attached_doc->{'source'}, 'attachment', 'and keeps its source' );
is( $attached_doc->{'appointment_uuid'}, 'appt123', 'linked to its appointment' );

{
	no warnings 'redefine';
	my $seen_context;
	local *Manager::text_area_context = sub { my ($s) = @_; $seen_context = $s; return { raw => $s }; };
	local *Manager::text_editor_variables = sub {
		return [ { name => '$self->name', value => 'Ada' }, { name => '$self->total', value => undef } ];
	};
	local *Manager::text_area_magic = sub {
		my ($text) = @_;
		my $out = $text;
		my $found = ($out =~ s/\$self->name;/Ada/g) ? 1 : undef;
		return ($out, $found);
	};
	my $var_doc = office_call(99964, {
		uuid => '', kind => 'sheet', title => 'Letter', appointment_uuid => 'appt123',
		model => encode_json({ schema => 1, sheets => [ { name => 'S', rows => [ [ 'Hello $self->name;', 'plain' ], [ 42, { v => 'Dear $self->name;', f => '=$self->name' } ] ] } ] }),
	});
	is( $var_doc->{'json'}->{'status'}, 'ok', 'the variables document is created' );
	my $vars = office_call(99970, { uuid => $var_doc->{'json'}->{'uuid'} });
	is( $vars->{'json'}->{'status'}, 'ok', 'the variables route answers ok' );
	is( $seen_context, 'document:appt123', 'the context comes from the document appointment' );
	is( $vars->{'json'}->{'variables'}->[0]->{'name'}, '$self->name', 'the variables list carries names' );
	is( $vars->{'json'}->{'variables'}->[1]->{'value'}, '', 'an unset variable value is blank, not missing' );
	is( $vars->{'json'}->{'cells'}->{'0:0:0'}, 'Hello Ada', 'a token cell resolves by coordinate' );
	ok( !exists $vars->{'json'}->{'cells'}->{'0:1:1'}, 'a formula cell stays out of the display map' );
	is( $vars->{'json'}->{'tokens'}->{'$self->name'}, 'Ada', 'a token inside a formula resolves in the tokens map' );
	ok( !exists $vars->{'json'}->{'cells'}->{'0:0:1'}, 'a plain cell without a token is not resolved' );
	is( office_call(99970, { uuid => 'no-such-document' })->{'status'}, 404, 'variables for an unknown document is 404' );

	my $writer_var_doc = office_call(99964, {
		uuid => '', kind => 'writer', title => 'Var letter',
		model => encode_json({ schema => 1, page => {}, header => [], footer => [],
			blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'Dear $self->name;' } ] } ] }),
	});
	is( $writer_var_doc->{'json'}->{'status'}, 'ok', 'the writer variables document is created' );
	my $writer_vars = office_call(99970, { uuid => $writer_var_doc->{'json'}->{'uuid'} });
	is( $writer_vars->{'json'}->{'tokens'}->{'$self->name'}, 'Ada', 'a token in Writer runs resolves in the tokens map' );
	is( $seen_context, 'template:writer', 'an unlinked Writer document resolves in the writer template context' );

	my $slides_var_doc = office_call(99964, {
		uuid => '', kind => 'slides', title => 'Var deck',
		model => encode_json({ schema => 1, slides => [ { id => 's1', layout => 'title-body', shapes => [
			{ id => 'x1', type => 'title', text => 'Hello $self->name;' },
			{ id => 'x2', type => 'table', rows => [ [ { text => 'Dear $self->name;' } ] ] } ] } ] }),
	});
	is( $slides_var_doc->{'json'}->{'status'}, 'ok', 'the slides variables document is created' );
	my $slides_vars = office_call(99970, { uuid => $slides_var_doc->{'json'}->{'uuid'} });
	is( $slides_vars->{'json'}->{'tokens'}->{'$self->name'}, 'Ada', 'a token in slide text and table cells resolves in the tokens map' );
	is( $seen_context, 'template:slides', 'an unlinked deck resolves in the slides template context' );

	my $exported_vars = office_call(99968, { uuid => $var_doc->{'json'}->{'uuid'}, format => 'csv' });
	is( $exported_vars->{'json'}->{'data'}, "Hello Ada,plain\n42,Dear \$self->name;\n",
		'CSV export resolves plain tokens and leaves formula values verbatim' );

	my $xlsx_file = "$dir/book.xlsx";
	write_file($xlsx_file, "PK\x03\x04fake");
	my $appt_ok = eval {
		&subs::db_insert('appointments', {
			uuid => 'appttest999', app => 'office_app', type => 'file',
			file => encode_json([ { f => $xlsx_file, uuid => 'fileuuid999', type => 'software' } ]),
		});
		1;
	};
	ok( $appt_ok, 'the upload appointment row is stored' );
	my $compose = office_call(99971, {
		appt_uuid => 'appttest999', file_uuid => 'fileuuid999',
		doc_uuid => $var_doc->{'json'}->{'uuid'}, email => 'email_test',
	});
	is( $compose->{'json'}->{'status'}, undef, 'the compose route answers without an error status' );
	ok( defined $compose->{'json'}->{'html'}, 'and carries the compose html' );
	my $compose_args = $compose->{'template_args'} || {};
	is( $compose_args->{'template'}, 'mail/email_compose', 'rendering the real compose template' );
	is( $compose_args->{'attachments'}->[0]->{'file'}->{'of'}, 'Letter.xlsx',
		'the attachment is named for the document title' );
	is( $compose_args->{'attachments'}->[0]->{'file'}->{'uuid'}, 'fileuuid999',
		'and keyed by the uploaded file uuid' );
	is( $compose_args->{'magic_vars'}, 'document:' . $var_doc->{'json'}->{'uuid'},
		'with the document magic context' );
	is( $compose_args->{'email'}, 'email_test', 'preset to the given address' );
	is( office_call(99971, { appt_uuid => 'appttest999', file_uuid => 'no-such-file' })->{'status'}, 400,
		'an unknown upload file is refused' );

	my $docx_file = "$dir/memo.docx";
	write_file($docx_file, "PK\x03\x04fake-docx");
	&subs::db_insert('appointments', {
		uuid => 'apptdocx999', app => 'office_app', type => 'file',
		file => encode_json([ { f => $docx_file, uuid => 'docxuuid999', type => 'software' } ]),
	});
	my $docx_compose = office_call(99971, {
		appt_uuid => 'apptdocx999', file_uuid => 'docxuuid999',
		doc_uuid => $var_doc->{'json'}->{'uuid'}, email => 'email_test',
	});
	my $docx_args = $docx_compose->{'template_args'} || {};
	is( $docx_args->{'attachments'}->[0]->{'file'}->{'of'}, 'Letter.docx',
		'a docx compose names the attachment for the document title' );
	is( office_call(99971, { appt_uuid => 'apptdocx999', file_uuid => 'docxuuid9992' })->{'status'}, 400,
		'a docx compose with an unknown file is refused' );

	my $pptx_file = "$dir/deck.pptx";
	write_file($pptx_file, "PK\x03\x04fake-pptx");
	&subs::db_insert('appointments', {
		uuid => 'apptpptx999', app => 'office_app', type => 'file',
		file => encode_json([ { f => $pptx_file, uuid => 'pptuuid999', type => 'software' } ]),
	});
	my $pptx_compose = office_call(99971, {
		appt_uuid => 'apptpptx999', file_uuid => 'pptuuid999',
		doc_uuid => $var_doc->{'json'}->{'uuid'}, email => 'email_test',
	});
	my $pptx_args = $pptx_compose->{'template_args'} || {};
	is( $pptx_args->{'attachments'}->[0]->{'file'}->{'of'}, 'Letter.pptx',
		'a pptx compose names the attachment for the document title' );
}

# --- presentation decks: shape-checked saves and the Marker feed ----------------
sub office_slides_model {
	my ($slides) = @_;
	return encode_json({ schema => 1, slides => $slides });
}
my $deck = office_call(99964, {
	uuid => '', kind => 'slides', title => 'Launch deck',
	model => office_slides_model([
		{ id => 's1', layout => 'title-body', background => '', notes => 'welcome',
			shapes => [
				{ id => 'x1', type => 'title', text => 'Launch' },
				{ id => 'x2', type => 'text', text => 'What is new' },
				{ id => 'x3', type => 'image', alt => 'Sketch',
					marker => { app => 'marker', app_uuid => 'appt1', file_uuid => 'file1', image => '/file_open?file=%2Ftmp%2Fsketch.png&app=marker&timestamp=123', timestamp => '123' } },
			] },
	]),
});
is( $deck->{'json'}->{'status'}, 'ok', 'a deck with a Marker image shape is accepted' );
my $deck_uuid = $deck->{'json'}->{'uuid'} || '';
ok( length $deck_uuid, 'the deck create mints a uuid' );
is( &subs::setting_grabber({ app => 'office_app', setting => 'last_surface' }), 'slides',
	'a deck create remembers the slides surface' );
is( &subs::setting_grabber({ app => 'office_app', setting => 'last_document' }), $deck_uuid,
	'and the deck itself as the last document' );
my $deck_saved = office_call(99964, {
	uuid => $deck_uuid, version => 1, kind => 'slides', title => 'Launch deck',
	model => office_slides_model([ { id => 's1', layout => 'title', shapes => [ { id => 'x1', type => 'title', text => 'Launch v2' } ] } ]),
});
is( $deck_saved->{'json'}->{'status'}, 'ok', 'a version-checked deck save lands' );
is( $deck_saved->{'json'}->{'version'}, 2, 'at the next version' );

my $deck_no_slides = office_call(99964, { uuid => '', kind => 'slides', title => 'x', model => encode_json({ schema => 1 }) });
is( $deck_no_slides->{'status'}, 400, 'a deck without a slides list is refused' );
my $deck_bad_shape = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'video', text => 'x' } ] } ]) });
is( $deck_bad_shape->{'status'}, 400, 'an unknown slide shape type is refused' );
my $deck_bad_marker_url = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'image', marker => { file_uuid => 'f1', image => 'https://example.test/x.png' } } ] } ]) });
is( $deck_bad_marker_url->{'status'}, 400, 'a marker image from off the house is refused' );
my $deck_marker_no_id = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'image', marker => { image => '/file_open?file=%2Ftmp%2Fx.png' } } ] } ]) });
is( $deck_marker_no_id->{'status'}, 400, 'a marker image naming no drawing is refused' );
my $deck_two_sources = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'image', src => 'data:image/png;base64,iVBORw0KGgo=', marker => { session_uuid => 's1', image => 'data:image/png;base64,iVBORw0KGgo=' } } ] } ]) });
is( $deck_two_sources->{'status'}, 400, 'an image shape with two sources is refused' );
my $deck_long_text = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'text', text => 'x' x 10001 } ] } ]) });
is( $deck_long_text->{'status'}, 400, 'over-long slide text is refused' );
my $deck_table = office_call(99964, { uuid => '', kind => 'slides', title => 'Table deck',
	model => office_slides_model([ { shapes => [ { type => 'table', rows => [
		[ { text => 'Region' }, { text => 'Sales' } ], [ { text => 'North' }, { text => '42' } ] ] } ] } ]) });
is( $deck_table->{'json'}->{'status'}, 'ok', 'a deck with a real table shape is accepted' );
my $deck_bad_cell = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'table', rows => [ [ { text => 'a', colour => 'red' } ] ] } ] } ]) });
is( $deck_bad_cell->{'status'}, 400, 'a table cell with an unknown key is refused' );
my $deck_chart = office_call(99964, { uuid => '', kind => 'slides', title => 'Chart deck',
	model => office_slides_model([ { shapes => [ { type => 'chart', chart => 'bar', title => 'Sales',
		categories => [ 'North', 'South' ], series => [ { name => 'Sales', values => [ 42, 17 ] } ] } ] } ]) });
is( $deck_chart->{'json'}->{'status'}, 'ok', 'a deck with a real chart shape is accepted' );
my $deck_bad_chart_value = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'chart', chart => 'bar', categories => [ 'A' ],
		series => [ { name => 'S', values => [ 'lots' ] } ] } ] } ]) });
is( $deck_bad_chart_value->{'status'}, 400, 'a non-numeric chart value is refused (stored verbatim as a string)' );
my $deck_pie = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'chart', chart => 'pie', categories => [ 'A' ],
		series => [ { name => 'S', values => [ 1 ] } ] } ] } ]) });
is( $deck_pie->{'json'}->{'status'}, 'ok', 'a pie chart shape is accepted' );
my $deck_scatter = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'chart', chart => 'scatter', categories => [ 'A', 'B' ],
		series => [ { name => 'S', values => [ 2, 4 ], xvalues => [ 1, 3 ] } ] } ] } ]) });
is( $deck_scatter->{'json'}->{'status'}, 'ok', 'a scatter chart shape with xvalues is accepted' );
my $deck_doughnut = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'chart', chart => 'doughnut', categories => [ 'A' ],
		series => [ { name => 'S', values => [ 1 ] } ] } ] } ]) });
is( $deck_doughnut->{'status'}, 400, 'an unsupported chart kind is refused' );
my $deck_group = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'group', children => [
		{ type => 'text', text => 'inside', pos => { x => 0.1, y => 0.1, w => 0.5, h => 0.3 } },
		{ type => 'image', src => 'data:image/png;base64,iVBORw0KGgo=' } ] } ] } ]) });
is( $deck_group->{'json'}->{'status'}, 'ok', 'a group shape with children is accepted' );
my $deck_bad_group = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'group', children => [
		{ type => 'chart', chart => 'pie', categories => [ 'A' ], series => [ { name => 'S', values => [ 'lots' ] } ] } ] } ] } ]) });
is( $deck_bad_group->{'status'}, 400, 'an invalid group child is refused' );
my $deck_placed = office_call(99964, { uuid => '', kind => 'slides', title => 'Placed deck',
	model => office_slides_model([ { shapes => [
		{ type => 'title', text => 'Placed', pos => { x => 0.1, y => 0.05, w => 0.7, h => 0.18 } },
		{ type => 'table', rows => [ [ { text => 'A' } ] ], pos => { x => 0.06, y => 0.3, w => 0.4, h => 0.25 } },
	] } ]) });
is( $deck_placed->{'json'}->{'status'}, 'ok', 'free shape positions inside the slide are accepted' );
my $deck_off_slide = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'text', text => 'x', pos => { x => 0.8, y => 0, w => 0.5, h => 0.5 } } ] } ]) });
is( $deck_off_slide->{'status'}, 400, 'a shape hanging off the slide is refused' );
my $deck_bad_pos = office_call(99964, { uuid => '', kind => 'slides', title => 'x',
	model => office_slides_model([ { shapes => [ { type => 'text', text => 'x', pos => { x => 0, y => 0, w => 0, h => 0.5 } } ] } ]) });
is( $deck_bad_pos->{'status'}, 400, 'a zero-width position is refused' );

# --- a working Writer document through the routes --------------------------------
# The blank page New makes, opened, typed in and saved again: the server half
# of the Writer working-document path (the page half is t/office-writer.t).
sub office_writer_model {
	my ($blocks) = @_;
	return encode_json({ schema => 1,
		page => { wMm => 210, hMm => 297, marginMm => { t => 20, r => 20, b => 20, l => 20 } },
		header => [], footer => [], blocks => $blocks });
}
my $letter = office_call(99964, {
	uuid => '', kind => 'writer', title => 'Testing letter',
	model => office_writer_model([ { id => 'b1', type => 'p', runs => [] } ]),
});
is( $letter->{'json'}->{'status'}, 'ok', 'a blank Writer document creates' );
my $letter_uuid = $letter->{'json'}->{'uuid'} || '';
ok( length $letter_uuid, 'the Writer create mints a uuid' );
is( &subs::setting_grabber({ app => 'office_app', setting => 'last_document' }), $letter_uuid,
	'and remembers itself as the last document' );
my $letter_read = office_call(99963, { uuid => $letter_uuid });
is( $letter_read->{'json'}->{'model'}->{'blocks'}->[0]->{'type'}, 'p', 'the blank page reads back' );
my $letter_saved = office_call(99964, {
	uuid => $letter_uuid, version => 1, kind => 'writer', title => 'Testing letter',
	model => office_writer_model([
		{ id => 'b1', type => 'h1', runs => [ { t => 'Dear Ada' } ] },
		{ id => 'b2', type => 'p', runs => [ { t => 'Hello ' }, { t => 'there', b => 1 }, { t => '.' } ] },
	]),
});
is( $letter_saved->{'json'}->{'status'}, 'ok', 'a typed Writer document saves' );
is( $letter_saved->{'json'}->{'version'}, 2, 'at the next version' );
my $letter_reread = office_call(99963, { uuid => $letter_uuid });
is( $letter_reread->{'json'}->{'model'}->{'blocks'}->[1]->{'runs'}->[1]->{'t'}, 'there',
	'and the typed runs read back intact' );
my $letter_stale = office_call(99964, {
	uuid => $letter_uuid, version => 1, kind => 'writer', title => 'Testing letter',
	model => office_writer_model([ { id => 'b1', type => 'p', runs => [ { t => 'stale' } ] } ]),
});
is( $letter_stale->{'status'}, 409, 'a stale Writer save is refused as a conflict' );

# --- remember: where the person left off -----------------------------------------
my $bad_surface = office_call(99972, { surface => 'banana' });
is( $bad_surface->{'status'}, 400, 'an unknown surface is refused by remember' );
my $nothing = office_call(99972, {});
is( $nothing->{'status'}, 400, 'remember with nothing to say is refused' );
my $ghost = office_call(99972, { uuid => 'no-such-document' });
is( $ghost->{'status'}, 404, 'remembering a missing document is refused' );
my $remembered_sheet = office_call(99972, { surface => 'sheet' });
is( $remembered_sheet->{'json'}->{'status'}, 'ok', 'remembering a surface answers ok' );
is( &subs::setting_grabber({ app => 'office_app', setting => 'last_surface' }), 'sheet',
	'the remembered surface is stored for the next open' );
my $remembered_doc = office_call(99972, { uuid => $deck_uuid });
is( $remembered_doc->{'json'}->{'surface'}, 'slides', 'remembering a document fills in its surface' );

# --- the client, routes, schema and help pin the slice --------------------------
my $js = js_source('public/js/manager/office.js');
like( $js, qr/function officeSheetImport\(/, 'the sheet bar can import' );
like( $js, qr{/manager/office_app/import}, 'through the import route' );
like( $js, qr/function officeSheetExport\(/, 'and export the imported document' );
like( $js, qr{/manager/office_app/export}, 'through the export route' );
like( $js, qr/Import CSV/, 'the Import CSV control is labelled' );
like( $js, qr/officeGridLastCellClick/, 'double-click edit also fires from two quick presses (engines that never synthesize dblclick)' );
like( $js, qr/pointerdown\.office_grid_mouse/, 'cell presses track drag-select and long-press' );
like( $js, qr/function officeGridSelectRange\(/, 'dragged ranges select through one helper' );
like( $js, qr/function officeGridLoadDocument\(/, 'the grid loads a house document' );
like( $js, qr/function officeGridSave\(/, 'the grid saves debounced and manually' );
like( $js, qr/function officeGridClose\(/, 'the grid state resets with the preview' );
like( $js, qr/function officeGridWindow\(/, 'the grid window maths is one pure function' );
like( $js, qr{/manager/office_app/documents}, 'the saved-sheets picker reads the list route' );
like( $js, qr/office_sheet_reload/, 'a conflict reload control exists' );
like( $js, qr/jawnosT\('Preview'\)/, 'the Preview mode button is labelled' );
like( $js, qr/jawnosT\('Saved sheets'\)/, 'the saved-sheets picker is labelled' );
like( $js, qr/function officeGridRecalculate\(/, 'the grid can recalculate on press' );
like( $js, qr/function officeGridContextClose\(/, 'the cell context menu closes with the grid' );
like( $js, qr{/manager/office_app/variables}, 'the Variables button reads the variables route' );
like( $js, qr/office_sheet_recalculate/, 'the Recalculate button is in the sheet bar' );
like( $js, qr/office_sheet_variables/, 'the Variables button is in the sheet bar' );
like( $js, qr/jawnosT\('Number format'\)/, 'the context menu names its format section' );
like( $js, qr/function officeSheetXlsxModel\(/, 'loose workbooks map to house models in one place' );
like( $js, qr/function officeSheetBuildXlsxBytes\(/, 'workbooks are built for export in one place' );
like( $js, qr/officeOpenContextMenu/, 'the cell context menu opens through the shared submenu helper' );
like( $js, qr/officeGridInsertRows/, 'the menu can insert rows' );
like( $js, qr/officeGridDeleteCols/, 'the menu can delete columns' );
like( $js, qr{/manager/upload_file}, 'attach-to-email uploads through the house upload route' );
like( $js, qr{/manager/office_app/email_compose}, 'then opens the preset compose window' );

my $routes = read_file("$root/lib/JawnOS/Routes/manager_office.pm");
for my $row (qw(99963 99964 99965 99966 99967 99968 99969 99970 99971 99972 99973 99974 99975)) {
	like( $routes, qr/\[$row,/, "route $row is registered" );
}
like( read_file("$root/database/schema.sql"), qr/CREATE TABLE IF NOT EXISTS office_document/,
	'the schema carries office_document' );
like( read_file("$root/lib/JawnOS/Domain/Migrations.pm"), qr/create table if not exists office_document/,
	'the migration carries office_document' );
like( read_file("$root/perl/help/topics_apps.pl"), qr/'Import CSV', 'Import TSV', 'Import XLSX', 'Export CSV', 'Export TSV', 'Export XLSX', 'Attach to email'/,
	'the help topic names the new controls' );
for my $control (qw(Preview Edit Save Reload)) {
	like( read_file("$root/perl/help/topics_apps.pl"), qr/'$control'/,
		"the help topic names the $control control" );
}
like( read_file("$root/perl/help/topics_apps.pl"), qr/'Saved sheets'/,
	'the help topic names the saved-sheets picker' );
for my $control (qw(Import_XLSX Export_XLSX Export_DOCX)) {
	my $label = $control;
	$label =~ s/_/ /g;
	like( read_file("$root/perl/help/topics_apps.pl"), qr/'$label'/,
		"the help topic names the $label control" );
}
like( read_file("$root/perl/help/topics_apps.pl"), qr/'Attach to email'/,
	'the help topic names the attach-to-email control' );

# --- Phase 3 Replace attachment + Phase 5 privacy/sealed export ----------------
{
	no warnings 'redefine';
	my $linked = office_call(99964, {
		uuid => '', kind => 'sheet', title => 'Linked letter', appointment_uuid => 'appt_replace_1',
		model => office_model([ [ 'a', 'b' ], [ '1', '2' ] ]),
	});
	is( $linked->{'json'}->{'status'}, 'ok', 'a linked document creates for the replace test' );
	my $linked_uuid = $linked->{'json'}->{'uuid'} || '';
	ok( &subs::db_insert('appointments', {
		uuid => 'appt_replace_1', app => 'office_app', type => 'file',
		file => encode_json([ { f => "$dir/old.csv", uuid => 'oldfile1', type => 'software' } ]),
	}) , 'the source appointment is stored' );
	my $bad_version = office_call(99973, {
		uuid => $linked_uuid, expected_version => 99, file_uuid => 'newfile1', file => "$dir/new.csv",
	});
	is( $bad_version->{'status'}, 409, 'replace with a stale version is refused' );
	my $unknown_file = office_call(99973, {
		uuid => $linked_uuid, expected_version => 1, file_uuid => 'missing1', file => "$dir/new.csv",
	});
	is( $unknown_file->{'status'}, 404, 'replace with an unknown file is refused' );
	write_file("$dir/new.csv", "a,b\n3,4\n");
	# The upload route puts a descriptor on the appointment before the
	# confirmed press; seed both the old and the new one the same way.
	my $appt = &subs::db_select('appointments', undef, { uuid => 'appt_replace_1' })->hash;
	my $files = decode_json($appt->{'file'});
	push @$files, { f => "$dir/new.csv", uuid => 'newfile1', type => 'software' };
	&subs::db_update('appointments', { file => encode_json($files) }, { uuid => 'appt_replace_1' });
	my $replaced = office_call(99973, {
		uuid => $linked_uuid, expected_version => 1, file_uuid => 'newfile1', file => "$dir/new.csv",
	});
	is( $replaced->{'json'}->{'status'}, 'ok', 'a confirmed replace lands' );
	is( $replaced->{'json'}->{'replaced'}, 1, 'and reports that the old descriptor was replaced' );
	my $after = &subs::db_select('appointments', undef, { uuid => 'appt_replace_1' })->hash;
	my $filesAfter = decode_json($after->{'file'});
	ok( scalar(grep { $_->{'uuid'} eq 'newfile1' } @$filesAfter), 'the appointment now names the new export' );
	ok( scalar(grep { $_->{'uuid'} eq 'oldfile1' } @$filesAfter), 'and the previous descriptor is kept, not deleted' );
	ok( scalar(grep { $_->{'replaces'} } @$filesAfter), 'the replacement records what it replaced' );

	my $private = office_call(99974, { uuid => $linked_uuid, visibility => 'private' });
	is( $private->{'json'}->{'status'}, 'ok', 'a document becomes private' );
	my $stored = JawnOS::Office::Store::office_document_get($linked_uuid);
	is( $stored->{'visibility'}, 'private', 'the envelope carries private visibility' );
	my $bad_visibility = office_call(99974, { uuid => $linked_uuid, visibility => 'secret' });
	is( $bad_visibility->{'status'}, 400, 'an unknown visibility is refused' );

	# The private grant is closed here: every read/save/revision/restore/list
	# path hides the document, and the plain export refuses it (sealed only).
	my $hidden_read = office_call(99963, { uuid => $linked_uuid });
	is( $hidden_read->{'status'}, 403, 'a private document is not readable while locked' );
	is( $hidden_read->{'json'}->{'status'}, 'denied', 'with the denied status' );
	my $hidden_save = office_call(99964, {
		uuid => $linked_uuid, version => 1, model => office_model([ [ 'a', 'b' ] ]),
	});
	is( $hidden_save->{'status'}, 403, 'and cannot be saved while locked' );
	my $hidden_revision = office_call(99965, { uuid => $linked_uuid, version => 1 });
	is( $hidden_revision->{'status'}, 403, 'a revision of a private document is not readable' );
	my $hidden_restore = office_call(99966, { uuid => $linked_uuid, version => 1, expected_version => 1 });
	is( $hidden_restore->{'status'}, 403, 'and it cannot be restored while locked' );
	my $hidden_export = office_call(99968, { uuid => $linked_uuid, format => 'csv' });
	is( $hidden_export->{'status'}, 400, 'a private document exports sealed, not plain' );
	my $hidden_list = office_call(99969, {});
	ok( !(grep { ($_->{'uuid'} // '') eq $linked_uuid } @{ $hidden_list->{'json'}->{'documents'} || [] }),
		'and stays out of the saved-documents list while locked' );

	local *subs::session_suds = sub { return 'test-house-key'; };
	my $sealed = office_call(99975, { uuid => $linked_uuid, format => 'csv' });
	is( $sealed->{'json'}->{'status'}, 'ok', 'a private document exports sealed' );
	like( $sealed->{'json'}->{'name'}, qr/\.csv\.enc$/, 'the sealed file is named .enc' );
	ok( -f $sealed->{'json'}->{'file'}, 'the sealed file exists on disk' );
	ok( -s $sealed->{'json'}->{'file'} > 0, 'and carries bytes' );
	unlink $sealed->{'json'}->{'file'} if $sealed->{'json'}->{'file'};
	my $public_again = office_call(99974, { uuid => $linked_uuid, visibility => 'public' });
	is( $public_again->{'json'}->{'status'}, 'ok', 'a document becomes public again' );
	my $read_again = office_call(99963, { uuid => $linked_uuid });
	is( $read_again->{'status'}, 200, 'and is readable again when public' );
	my $not_private = office_call(99975, { uuid => $linked_uuid, format => 'csv' });
	is( $not_private->{'status'}, 400, 'a public document cannot use the sealed export' );
}
like( read_file("$root/lib/JawnOS/Office/Store.pm"), qr/office_document_note_revision/,
	'the store records explicit attachment-replace revisions' );

# --- plain CSV/TSV export on disk --------------------------------------------
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return $dir; };
	local *subs::media_path_allowed = sub { return 1; };
	my $plain = office_call(99964, {
		uuid => '', kind => 'sheet', title => 'Disk export',
		model => office_model([ [ 'a', 'b' ], [ '1', '2' ] ]),
	});
	my $plain_uuid = $plain->{'json'}->{'uuid'} || '';
	ok( length $plain_uuid, 'a sheet document creates for the on-disk export test' );
	my $disk = office_call(99968, { uuid => $plain_uuid, format => 'csv', on_disk => 1 });
	is( $disk->{'json'}->{'status'}, 'ok', 'on_disk=1 answers ok' );
	is( $disk->{'json'}->{'on_disk'}, 1, 'and marks the answer on disk' );
	my $file = $disk->{'json'}->{'file'} || '';
	like( $file, qr/^\Q$dir\E\/Office\/Disk-export-v1\.csv$/, 'under document_location/Office with the versioned name' );
	ok( -f $file, 'the plain export file exists' );
	is( read_file($file), "a,b\n1,2\n", 'and carries the sheet rows' );
	my $again = office_call(99968, { uuid => $plain_uuid, format => 'csv', on_disk => 1 });
	like( $again->{'json'}->{'name'} || '', qr/^Disk-export-v1-1\.csv$/, 'a second export takes a free name' );
	unlink $file if -f $file;
	unlink $again->{'json'}->{'file'} if $again->{'json'}->{'file'} && -f $again->{'json'}->{'file'};
}

done_testing();
