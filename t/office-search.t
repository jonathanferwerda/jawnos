# tests-for: lib/JawnOS/Office/Store.pm lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm templates/apps/office_app.html.ep public/js/manager/office/05_events.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office document search: title and model text match, kind narrows
#            the list, a snippet carries the hit, a private document is omitted
#            while the private grant is closed, and the ribbon field opens a
#            result through the search route.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Office::Store ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed home
);

sub make_doc {
	my ($kind, $title, $model, $extra) = @_;
	my $created = JawnOS::Office::Store::office_document_create({
		kind => $kind, title => $title, model => $model, %{ $extra || {} },
	});
	return $created->{'uuid'};
}

my $writer_model = {
	schema => 1,
	blocks => [
		{ id => 'b1', type => 'p', runs => [ { t => 'Quarterly budget review for the kitchen' } ] },
		{ id => 'b2', type => 'p', runs => [ { t => 'The spring garden plan stays separate' } ] },
	],
};
my $sheet_model = {
	schema => 1,
	sheets => [ { name => 'Sheet1', rows => [ [ 'Item', 'Budget' ], [ 'Transport budget', '1200' ], [ 'Rent', '900' ] ] } ],
};
my $slides_model = {
	schema => 1,
	slides => [ { id => 's1', layout => 'title-body', shapes => [
		{ id => 'x1', type => 'title', text => 'Garden slides' },
		{ id => 'x2', type => 'text', text => 'Transport budget chart walkthrough' },
	] } ],
};
my $writer = make_doc('writer', 'Budget notes', $writer_model);
my $sheet = make_doc('sheet', 'Household workbook', $sheet_model);
my $slides = make_doc('slides', 'Spring deck', $slides_model);
my $private = make_doc('writer', 'Secret budget', {
	schema => 1, blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'private transport budget' } ] } ],
}, { visibility => 'private' });

my $by_title = JawnOS::Office::Store::office_document_search('budget notes');
ok($by_title->{'ok'}, 'a title search answers ok');
is($by_title->{'count'}, 1, 'and finds the matching title');
is($by_title->{'documents'}->[0]->{'uuid'}, $writer, 'naming the document');
is($by_title->{'documents'}->[0]->{'in_title'}, 1, 'and marking the title hit');

my $by_text = JawnOS::Office::Store::office_document_search('kitchen');
is($by_text->{'count'}, 1, 'model text is searched too');
is($by_text->{'documents'}->[0]->{'uuid'}, $writer, 'finding the writer paragraph');
like($by_text->{'documents'}->[0]->{'snippet'} // '', qr/kitchen/i, 'with a snippet around the hit');

my $sheet_hit = JawnOS::Office::Store::office_document_search('transport budget', { sealed_private => 1 });
is(scalar @{ $sheet_hit->{'documents'} || [] }, 2, 'two public documents mention the phrase');
ok((grep { $_->{'uuid'} eq $sheet } @{ $sheet_hit->{'documents'} }),
	'the spreadsheet cell matches');
ok((grep { $_->{'uuid'} eq $slides } @{ $sheet_hit->{'documents'} }),
	'and the slide text matches');
ok(!(grep { $_->{'uuid'} eq $private } @{ $sheet_hit->{'documents'} }),
	'and the private document stays out when sealed');

my $sealed = JawnOS::Office::Store::office_document_search('private transport', { sealed_private => 1 });
ok(!(grep { $_->{'uuid'} eq $private } @{ $sealed->{'documents'} || [] }),
	'a private body is not matched while the grant is closed');
my $revealed = JawnOS::Office::Store::office_document_search('private transport', { sealed_private => 0 });
ok((grep { $_->{'uuid'} eq $private } @{ $revealed->{'documents'} || [] }),
	'and is matched when the grant is open');

my $sheets_only = JawnOS::Office::Store::office_document_search('budget', { kind => 'sheet' });
is(scalar @{ $sheets_only->{'documents'} || [] }, 1, 'kind narrows the search to spreadsheets');
is($sheets_only->{'documents'}->[0]->{'uuid'}, $sheet, 'the household workbook is the hit');

my $none = JawnOS::Office::Store::office_document_search('zzzz no such words');
is($none->{'count'}, 0, 'an unmatched term answers an empty list');
is_deeply($none->{'documents'}, [], 'with an empty documents array');

my $blank = JawnOS::Office::Store::office_document_search('   ');
ok(!$blank->{'ok'}, 'an empty search is refused');

# --- the route, ribbon field and help carry the search ----------------------
like(slurp('lib/JawnOS/Routes/manager_office.pm'),
	qr/\[99985, 'get', '\/manager\/office_app\/search', 'action_99985'\]/,
	'the search route is registered');
like(slurp('lib/JawnOS/Controller/manager_office.pm'),
	qr/sub action_99985\b[\s\S]*office_document_search/,
	'and the controller calls the store search');
like(slurp('templates/apps/office_app.html.ep'),
	qr/id="office_search"[^>]*type="search"/,
	'the ribbon carries the Search documents field');
like(slurp('public/js/manager/office/05_events.js'),
	qr/\$\(document\)\.on\('input', '#office_search'/,
	'typing runs the search');
like(slurp('public/js/manager/office/05_events.js'),
	qr/officeOpenHouseDocument\(uuid, kind, win\)/,
	'and a result opens the document');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Search documents'/, 'the help topic names Search documents');
like($help, qr/looks through every house document title and text/,
	'and explains what it searches');
like(slurp('docs/office-roadmap.md'), qr/Search landed:/,
	'the roadmap records the search slice');

done_testing();
