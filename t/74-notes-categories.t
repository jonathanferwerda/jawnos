# tests-for: lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Notes.pm lib/JawnOS/Manager.pm lib/JawnOS/Routes/manager_misc6.pm public/js/manager/notes.js public/js/manager/notes/02_categories.js public/js/manager/notes/03_row.js templates/notes/notes.html.ep
# covers:    A note is filed under one of six categories.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::Template;
use RepoSource;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

# A note is filed under one of six categories. Nothing here touches the live
# database: the migration and the read path are proven on a throwaway SQLite file
# this test creates and installs as the holder, the way t/14-warranty.t does.

# A box that has edited its categories keeps that list in settings, and the live
# database is copied into this sandbox. Clear it here so the "six" assertions
# below do not depend on whoever is using the app.
&subs::db_query("delete from settings where app = 'notes' and setting = 'notes_categories'");
&subs::notes_categories_forget();

# ------------------------------------------------------------- the six, once
my @codes = &subs::notes_category_keys();
is_deeply( \@codes, [qw(journal roadmap social shopping dreams jawnos)],
	'the six categories, in chip order' );
my @filter = &subs::notes_category_filter_keys();
is_deeply( \@filter, [qw(uncategorized journal roadmap social shopping dreams jawnos)],
	'the filter shows Uncategorized plus the six categories' );
is( &subs::notes_category_default(), 'uncategorized',
	'a note with no other home is Uncategorized, never silently Journal' );
my %seen;
is( scalar( grep { $seen{$_}++ } @filter ), 0, 'no filter value is listed twice' );

# ------------------------------------------------- the labels are core strings
# Every category label and every hand-off button is a core interface string, so it
# must be written in all sixteen languages rather than falling back to English.
my @languages = map { $_->{code} } @language::languages;
is( scalar(@languages), 16, 'the app offers sixteen interface languages' );

my @keys = ( 'notes.category', 'notes.categories', 'notes.all', 'notes.back', 'notes.edit', 'delete' );
push @keys, map { "notes.category.$_" } @filter;
push @keys, qw(notes.status notes.status.open notes.status.completed notes.set_category_status);
push @keys, map { "notes.open.$_" } qw(store market handbook people);

for my $key (@keys) {
	my $en = $language::catalog{'en'}{$key};
	ok( defined $en && length $en && $en ne $key, "English names $key" );
}

my @missing;
for my $lang (@languages) {
	for my $key (@keys) {
		my $value = $language::catalog{$lang}{$key};
		push @missing, "$lang/$key"
			unless defined $value && length $value && $value ne $key;
	}
}
is_deeply( \@missing, [], 'every label has a translation in all sixteen languages' )
	or diag( 'missing: ' . join( ', ', @missing ) );

# ------------------------------------------------------- what a row reads back
is( &subs::notes_category_valid('Shopping'), 'shopping', 'a code is normalised' );
is( &subs::notes_category_valid('  dreams '), 'dreams', 'the value is trimmed' );
is( &subs::notes_category_valid('Diary'), '', 'a label is not a code' );
is( &subs::notes_category_valid(undef), '', 'nothing is no category' );

is( &subs::notes_category_effective( undef, 'notes' ), 'uncategorized',
	'a note that names no category reads as Uncategorized' );
is( &subs::notes_category_effective( '', '' ), 'uncategorized',
	'a note with no app at all reads as Uncategorized' );
is( &subs::notes_category_effective( undef, 'home' ), '',
	'an appointment draft has no category of its own' );
is( &subs::notes_category_effective( 'dreams', 'home' ), 'dreams',
	'a stored category wins over the app it came from' );
is( &subs::notes_category_effective( 'journal', 'notes' ), 'journal',
	'an old row the backfill stamped keeps reading as Journal' );
is( &subs::notes_category_effective( 'garbage', 'notes' ), 'uncategorized',
	'an unknown stored value reads as the default, never as a missing label' );

is( &subs::notes_category_label_key('social'), 'notes.category.social',
	'a row label is a core string' );
is( &subs::notes_category_label_key('uncategorized'), 'notes.category.uncategorized',
	'Uncategorized is a core string too' );
is( &subs::notes_category_label_key('garbage'), '', 'no label for a refused code' );

# ------------------------------------------------------------------ hand-offs
is( &subs::notes_category_target('roadmap'),  'store',    'Roadmap opens Store' );
is( &subs::notes_category_target('shopping'), 'market',   'Shopping opens Market' );
is( &subs::notes_category_target('social'),   'people',   'Social opens People' );
is( &subs::notes_category_target('dreams'),   'handbook', 'Dreams opens the Handbook\'s Today' );
is( &subs::notes_category_target('journal'),  '',         'Journal stays in Notes' );
is( &subs::notes_category_target('jawnos'),   '',         'JawnOS stays in Notes as the nightly queue' );
is( &subs::notes_category_target('nonsense'), '',         'an unknown category opens nothing' );

my $list = &subs::notes_category_list();
is( scalar(@{$list}), 7, 'the chips are Uncategorized plus the six categories' );
is( $list->[0]{'code'}, 'uncategorized', 'Uncategorized is the first chip' );
is( $list->[0]{'label'}, &subs::lang('notes.category.uncategorized'), 'the Uncategorized chip wears the core label' );
is( $list->[1]{'label'}, &subs::lang('notes.category.journal'), 'a chip wears the core label' );
is( $list->[2]{'target'}, 'store', 'the Roadmap chip carries its hand-off' );
is( $list->[2]{'open_label'}, &subs::lang('notes.open.store'), 'the hand-off button is translated too' );
is( $list->[0]{'open_label'}, '', 'Uncategorized has no hand-off button' );
is( $list->[1]{'open_label'}, '', 'Journal has no hand-off button' );

# --------------------------------------------------- the list can be edited
# The six above are what a house with no setting reads. A house that edits them
# keeps one house-wide list: a kept row keeps its code, a new row gets an opaque
# code, a renamed shipped category is a literal override, and a removed one
# leaves its notes reading as Uncategorized rather than rewriting them.
my ($ok, $err) = &subs::notes_categories_store([
	{ code => 'journal' },
	{ code => 'roadmap', label => 'Plans' },
	{ label => 'Recipes' },
]);
is( $ok, 1, 'a list with a rename and a new category saves' ) or diag($err);
&subs::notes_categories_forget();

my @custom = &subs::notes_category_keys();
is( scalar(@custom), 3, 'the saved list is the three rows that were posted' );
is( $custom[0], 'journal', 'a kept code is kept' );
is( $custom[1], 'roadmap', 'a renamed shipped category keeps its code, so its notes stay put' );
isnt( $custom[2], 'journal', 'a new category gets a code of its own' );
is( &subs::notes_category_valid( $custom[2] ), $custom[2], 'the new code is a valid category' );
is( &subs::notes_category_valid('shopping'), '', 'a removed category is no longer accepted' );
is( &subs::notes_category_effective('shopping', 'notes'), 'uncategorized',
	'notes in a removed category read as Uncategorized, not lost' );
is( &subs::notes_category_label('roadmap'), 'Plans', 'a renamed shipped category wears the literal name' );
is( &subs::notes_category_label( $custom[2] ), 'Recipes', 'a custom category wears its own words' );
is( &subs::notes_category_label_key( $custom[2] ), '', 'there is no core key for a custom category' );
my $custom_list = &subs::notes_category_list();
is( $custom_list->[1]{'default_label'}, &subs::lang('notes.category.journal'),
	'a shipped category still remembers the string its default came from' );
is( $custom_list->[1]{'custom'}, 0, 'and is not marked custom' );
is( $custom_list->[3]{'custom'}, 1, 'the added category is marked custom' );
is( $custom_list->[3]{'target'}, '', 'a custom category hands off to no app' );

# A bad row is refused, and a refused save leaves the old list alone.
($ok, $err) = &subs::notes_categories_store([ { label => 'Same' }, { label => 'same' } ]);
is( $ok, 0, 'two categories cannot share a name' );
($ok, $err) = &subs::notes_categories_store([ { code => 'not-a-category', label => 'X' } ]);
is( $ok, 0, 'a code that is no longer in the list is refused' );
($ok, $err) = &subs::notes_categories_store([ { label => '  ' } ]);
is( $ok, 0, 'a new category needs a name' );
is( scalar(&subs::notes_category_keys()), 3, 'a refused save changes nothing' );

# Removing a category is just leaving it out of the posted list.
($ok, $err) = &subs::notes_categories_store([ { code => 'journal' } ]);
is( $ok, 1, 'a category can be removed by leaving it out' );
&subs::notes_categories_forget();
is_deeply( [ &subs::notes_category_keys() ], ['journal'], 'only the kept row remains' );

# Removing every category is allowed: the app still has Uncategorized.
($ok, $err) = &subs::notes_categories_store([]);
is( $ok, 1, 'every category can be removed' );
&subs::notes_categories_forget();
is_deeply( [ &subs::notes_category_keys() ], [], 'an empty list leaves no category' );
my $empty_list = &subs::notes_category_list();
is( scalar(@{$empty_list}), 1, 'the chips keep Uncategorized with no categories' );
is( $empty_list->[0]{'code'}, 'uncategorized', 'and it is still the first chip' );

# Back to the shipped six for the rest of the file (the holder changes below).
&subs::db_query("delete from settings where app = 'notes' and setting = 'notes_categories'");
&subs::notes_categories_forget();
is_deeply( [ &subs::notes_category_keys() ], [qw(journal roadmap social shopping dreams jawnos)],
	'with the setting gone the app reads its six again' );

# ---------------------------------------- the one-line heading, without a model
# Every row is a heading, never the whole note. With no Guide model the server
# cuts the first words; a model answer is cleaned to the same one-line budget.
is( &subs::notes_header_fallback('hello <world>'), 'hello <world>',
	'a short note is its own heading' );
my $long_note = 'one two three four five six seven eight nine ten eleven twelve thirteen fourteen';
my $cut = &subs::notes_header_fallback($long_note);
cmp_ok( length($cut), '<=', 60, 'a long note is cut to the one-line budget' );
isnt( $cut, $long_note, 'and it is not the whole note' );
like( $long_note, qr/\A\Q$cut\E(?: |\z)/, 'the cut lands on a word boundary' );
is( &subs::notes_header_fallback("first line\nsecond line"), 'first line second line',
	'newlines become the one line' );
is( &subs::notes_header_fallback('  spaced   out  '), 'spaced out',
	'a heading collapses whitespace' );
is( &subs::notes_header_clean("\"A short heading.\"\nExplanation: the rest"), 'A short heading',
	'a model answer is one line, unquoted, without its full stop' );
is( &subs::notes_header_clean('**Bold heading**'), 'Bold heading',
	'markdown is not left in the heading' );
is( &subs::notes_header_clean(''), '', 'an empty answer has no heading' );
is( &subs::notes_header_clean(undef), '', 'a missing answer has no heading' );

# ------------------------------------- the migration on a pre-category database
my ($fh, $dbfile) = tempfile( 'jawnos-notes-XXXXXX', TMPDIR => 1, UNLINK => 1 );
close $fh;
my $sql = Mojo::SQLite->new( 'sqlite:' . $dbfile );
my $db  = $sql->db;
# The notes table as it was before this change: no category column.
$db->query('create table notes (uuid text unique, timestamp text, server_time text, '
	. 'app text, device text, text text, ost text)');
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

$db->query( 'insert into notes (uuid, timestamp, server_time, app, device, text) values (?,?,?,?,?,?)',
	'old-typed', '1000', '1000', 'notes', '', 'a note typed before categories existed' );
$db->query( 'insert into notes (uuid, timestamp, server_time, app, device, text) values (?,?,?,?,?,?)',
	'old-watch', '2000', '2000', '', '', 'a note the watch filed' );
$db->query( 'insert into notes (uuid, timestamp, server_time, app, device, text) values (?,?,?,?,?,?)',
	'old-draft', '3000', '3000', 'home', '', 'the half-typed notes field of an appointment' );

my $migrations = read_file('lib/JawnOS/Domain/Migrations.pm');
my ($alter) = $migrations =~ /^[ \t]*'(alter table notes add column category[^']*)'/mi;
ok( $alter, 'the migration list carries the category column' ) or diag('no ALTER found');

ok( !&subs::migration_already_applied($alter), 'an older database is missing the column' );
&subs::db_query($alter);
ok( &subs::migration_already_applied($alter),
	'after the pass the guard skips it, so a second pass is not run' );

my ($backfill) = $migrations =~ /^[ \t]*"(update notes set category[^"]*)"/mi;
ok( $backfill, 'the migration list carries the backfill' ) or diag('no UPDATE found');
&subs::db_query($backfill);

# The status column arrives with the same table and the read path selects it.
my ($status_alter) = $migrations =~ /^[ \t]*"(alter table notes add column status[^"]*)"/mi;
ok( $status_alter, 'the migration list carries the status column' ) or diag('no status ALTER found');
ok( !&subs::migration_already_applied($status_alter), 'the older database is missing the status column' );
&subs::db_query($status_alter);
ok( &subs::migration_already_applied($status_alter), 'the status column is applied once' );

my %stored = map { $_->{'uuid'} => $_->{'category'} } @{ $db->query('select uuid, category from notes')->hashes };
is( $stored{'old-typed'}, 'journal', 'an older typed note is stamped as a journal note' );
is( $stored{'old-watch'}, 'journal', 'a note the watch filed is stamped the same way' );
is( $stored{'old-draft'}, undef, 'an appointment draft is left uncategorised' );

# ------------------------------------------------- the app's own read path
my %shown = map { $_->{'uuid'} => $_->{'category'} } @{ &subs::notes_category_rows() };
is( $shown{'old-typed'}, 'journal', 'the list reads an older note as a journal note' );
is( $shown{'old-draft'}, '', 'the list shows a draft under no category' );

# A note saved with a category survives a re-read, through the same insert the
# save route uses.
&subs::db_insert('notes', {
	uuid => 'new-note',
	app => 'notes',
	text => 'two pairs of shoes',
	category => 'shopping',
	timestamp => '4000',
	server_time => '4000',
});
my $kept = &subs::db_query('select category from notes where uuid = ?', 'new-note')->hash;
is( $kept->{'category'}, 'shopping', 'a note keeps the category it was saved under' );

my $rows = &subs::notes_category_rows();
my %again = map { $_->{'uuid'} => $_->{'category'} } @{ $rows };
is( $again{'new-note'}, 'shopping', 'and the app reads it back as that category' );

my ($counts, $total) = &subs::notes_category_counts($rows);
is( $total, 4, 'every note counts toward All' );
is( $counts->{'shopping'}, 1, 'Shopping counts its one note' );
is( $counts->{'journal'}, 2, 'the two older plain notes count as Journal' );
is( $counts->{'dreams'}, 0, 'an empty category counts zero' );
is( scalar( grep { $counts->{$_} } keys %{$counts} ), 2,
	'a draft counts toward All and toward no category' );

# ------------------------------------------------- bulk delete, ticked only
# The Notes app's Delete selected hands the domain the uuids the person ticked.
# Each goes through the single delete, so the same checks and the same marker
# apply; a uuid that is not a row here is refused, and a repeat is one note.
my ( $bulk_deleted, $bulk_refused ) = &subs::notes_tombstones( [ 'old-typed', 'missing-uuid', 'old-typed' ] );
is_deeply( $bulk_deleted, ['old-typed'], 'only the ticked note in the table is deleted' );
is_deeply( $bulk_refused, ['missing-uuid'], 'a uuid that is not a note is refused, not written' );
my %after_bulk = map { $_->{'uuid'} => $_->{'category'} } @{ &subs::notes_category_rows() };
ok( !exists $after_bulk{'old-typed'}, 'the deleted note is gone from the list' );
ok( exists $after_bulk{'old-watch'}, 'a note that was not ticked stays' );
my $marked = $db->query("select ost from notes where uuid = 'old-typed'")->hash;
is( $marked->{'ost'}, &subs::notes_delete_marker(),
	'the row keeps the deleting marker the single X writes' );
my ( $repeat_deleted ) = &subs::notes_tombstones( ['old-typed'] );
is_deeply( $repeat_deleted, ['old-typed'], 'deleting a marked row again is a no-op, not a new row' );
my ( $empty_deleted, $empty_refused ) = &subs::notes_tombstones( [] );
is_deeply( [ $empty_deleted, $empty_refused ], [ [], [] ], 'an empty selection deletes nothing' );

# ------------------------------- the route and the template still agree
my $controller = read_file('lib/JawnOS/Controller/manager_misc6.pm');
like( $controller, qr/sub action_22702\b/, 'the Notes route action is unchanged' );
like( $controller, qr/notes_category_rows\(\)/, 'the route reads rows through the category helper' );
like( $controller, qr/categories => &subs::notes_category_list\(\)/,
	'the route hands the template the chips' );
like( $controller, qr/counts => \$counts/, 'the route hands the template the counts' );
like( $controller, qr/notes_category_valid\(\s*\$category_param\s*\)/,
	'a save validates the category it was handed' );
like( $controller, qr/header_agent => \$header_agent/,
	'the route tells the template whether a Guide model is available' );
like( $controller, qr/notes_categories_forget/,
	'a Notes render reads the category setting past the worker memo' );
like( $controller, qr/sub action_53027\b/, 'the heading route action exists' );
like( $controller, qr/notes_header_clean\(/, 'the heading route cleans the model answer' );
like( $controller, qr/sub action_53040\b/, 'the category save route action exists' );
like( $controller, qr/notes_categories_store\(/, 'the route stores the posted category list' );
my $routes = read_file('lib/JawnOS/Routes/manager_misc6.pm');
like( $routes, qr{/manager/note_header', 'action_53027'},
	'the heading route is registered' );
like( $routes, qr{/manager/notes_categories', 'action_53040'},
	'the category save route is registered' );
like( $controller, qr/sub action_92004\b/, 'the bulk delete route action exists' );
like( $controller, qr/notes_tombstones\(/, 'the bulk delete goes through the domain helper' );
like( $routes, qr{/manager/notes_delete', 'action_92004'},
	'the bulk delete route is registered' );

my $template = template_source('notes/notes');
like( $template, qr/id="notes_filter_menu"/, 'the category filter is a dropdown' );
like( $template, qr/class="notes_filter_cat"/, 'the dropdown carries one box per category' );
like( $template, qr/id="notes_filter_all"/, 'the dropdown offers All' );
like( $template, qr/id="notes_filter_none"/, 'the dropdown offers None' );
like( $template, qr/class="note_select"/, 'each row can be ticked' );
like( $template, qr/id="notes_select_all"/, 'Select all is on screen' );
like( $template, qr/id="notes_clear_all"/, 'Clear all is on screen' );
like( $template, qr/id="notes_delete_selected"/, 'one bulk delete button is on screen' );
like( $template, qr/id="notes_category"/, 'the picker is on screen' );
like( $template, qr/class="notes_category_open"/, 'the hand-off button is on screen' );
like( $template, qr/category="<%= \$n->\{'category'\} %>"/,
	'each row carries its own category' );
like( $template, qr/subs::notes_category_label\( \$n->\{'category'\} \)/,
	'a row label resolves through the configured list' );
like( $template, qr/subs::lang\('notes\.all'\)/, 'the All control wears the core label' );
like( $template, qr/id="notes_categories_manage"/, 'the Categories button is on screen' );
like( $template, qr/id="notes_categories_view"/, 'the category screen exists' );
like( $template, qr/class="notes_category_row"/, 'each category is a row on that screen' );
like( $template, qr/class="notes_category_remove"/, 'a category row can be removed' );
like( $template, qr/id="notes_categories_new"/, 'a new category can be named' );
like( $template, qr/white-space: pre-wrap/, 'the note editor keeps runs of spaces and blank lines' );
like( $template, qr/data-text="<%= \$n->\{'text'\} %>"/,
	'the row carries the whole note for its editor' );
like( $template, qr/subs::notes_header_fallback\( \$n->\{'text'\} \)/,
	'the row draws a heading, not the whole note' );
like( $template, qr/data-header-agent=/,
	'the list knows whether the Guide can write headings' );
like( $template, qr/id="notes_edit_view"/, 'a note has a screen of its own' );
like( $template, qr/id="notes_edit_back"/, 'the note screen has Back' );
like( $template, qr/id="notes_edit_save"/, 'the note screen has Save' );
like( $template, qr/id="notes_edit_input"/, 'the note screen has its textarea' );
like( $template, qr/upgradeable="yes"/, 'the note screen uses the textarea upgrade' );

my $js = js_source('js/manager/notes.js');
like( $js, qr/function notesCategoryApply/, 'the filter is applied by the app script' );
like( $js, qr/notesCategoryFilter/, 'the chosen category outlives a refresh of the list' );
like( $js, qr/appWindowOpener\(target/, 'Store, Market and People open through the window opener' );
like( $js, qr/handbookTodayGo\(\)/, 'Dreams opens the Handbook on Today' );
like($js, qr/category: w\.find\('#notes_category'\)\.val\(\)/, 'a save names its category');
like($js, qr/var notesWindows = \{\}/, 'Notes keys its view by the window');
like($js, qr/function notesWindowResolve\(node\)/, 'every entry point resolves the Notes window');
like($js, qr/w\.find\('#notes_list'\)\.scrollTop\(scroll\)/, 'each window keeps its own list scroll');
like( $js, qr/function notesHeaderPaint/, 'the list paints one-line headings' );
like( $js, qr{url: '/manager/note_header'}, 'a visible row asks for its heading' );
like( $js, qr/IntersectionObserver/, 'only the rows on screen ask the Guide' );
like( $js, qr/function notesEditOpen/, 'a row opens the note screen' );
like( $js, qr/function notesEditSave/, 'Save writes the note' );
like( $js, qr/function notesEditorPlainText/, 'the rich editor is stored as plain words' );
like( $js, qr/notes_edit_back/, 'Back returns to the list' );
like( $js, qr/function notesCategoriesSave/, 'the category screen saves the list' );
like( $js, qr{url: '/manager/notes_categories'}, 'the save names the category route' );
like( $js, qr/function notesCategoriesAdd/, 'a category can be added' );
like( $js, qr/notes_category_remove/, 'a category row can be removed' );
like( $js, qr/function notesSelectRefresh/, 'the pickers follow a category change' );
like( $js, qr/function notesCategoriesReload/, 'a category save refreshes every local tab' );
like( $js, qr/var notesCategoryFilter = null;/, 'with nothing ticked every category shows' );
like( $js, qr/function notesFilterShowing/, 'the filter reads a multi-code selection' );
like( $js, qr/notesCategoryFilter\.indexOf\(code\)/, 'a category is shown when it is one of the chosen codes' );
like( $js, qr/function notesFilterReconcile/, 'a removed category leaves the selection cleanly' );
like( $js, qr/'#notes_filter_all'/, 'All clears the filter' );
like( $js, qr/'#notes_filter_none'/, 'None shows nothing' );
like( $js, qr/function notesSelectedUuids/, 'the ticked rows are read off the list' );
like( $js, qr/'#notes_select_all'/, 'Select all ticks the rows the filter shows' );
like( $js, qr/'#notes_clear_all'/, 'Clear all unticks them' );
like( $js, qr{url: '/manager/notes_delete'}, 'Delete selected posts the ticked uuids' );
like( $js, qr/JSON\.stringify\(uuids\)/, 'the uuids travel as one JSON list' );
unlike( $js, qr/\\n\{3,\}/, 'the editor does not collapse the blank lines it was given' );

# ------------------------------------- and the template draws what it promises
# Source greps cannot catch a template that no longer compiles, so render it the
# way the window does: one note, the chips, and the picker.
my $rendered = eval {
	Mojo::Template->new( vars => 1, auto_escape => 1, name => 'notes/notes' )->render(
		$template,
		{
			categories => &subs::notes_category_list(),
			statuses   => &subs::notes_status_list(),
			counts     => { journal => 1 },
			total      => 1,
			selected   => &subs::notes_category_default(),
			header_agent => 0,
			notes      => [ {
				uuid => 'u1', timestamp => '1000', app => 'notes',
				category => 'journal', status => 'open', text => 'hello <world>',
			} ],
		}
	);
};
ok( defined $rendered && length $rendered, 'the Notes template renders' ) or diag($@);

my @filter_boxes = $rendered =~ /class="notes_filter_cat"/g;
is( scalar(@filter_boxes), 7, 'Uncategorized and the six categories each get a filter box' );
my @renticks = $rendered =~ /class="note_select"/g;
is( scalar(@renticks), 1, 'the drawn note carries its selection tick' );
like( $rendered, qr/note_status note_status_open/, 'a note wears its open status badge' );
like( $rendered, qr/class="note_edit note_category_edit"/, 'each note has a category editor' );
like( $rendered, qr/class="note_edit note_status_edit"/, 'and a status editor' );
my @opens = $rendered =~ /class="notes_category_open"/g;
is( scalar(@opens), 4, 'only the four categories that live elsewhere get a hand-off button' );
like( $rendered, qr/class="note_category"[^>]*>Journal</, 'a note wears its category label' );
like( $rendered, qr/id="notes_category"/, 'the picker is drawn' );
my @editable = $rendered =~ /class="notes_category_row"/g;
is( scalar(@editable), 6, 'the six shipped categories are editable on the category screen' );
like( $rendered, qr/hello &lt;world&gt;/, 'note text is escaped as it was before' );
unlike( $rendered, qr/<%/, 'nothing is left unrendered' );

# The whole note is on the row for the editor, but the row SHOWS only the
# heading. A render that showed the body would put the notebook back on screen.
my $heading = &subs::notes_header_fallback($long_note);
my $rendered_long = eval {
	Mojo::Template->new( vars => 1, auto_escape => 1, name => 'notes/notes' )->render(
		$template,
		{
			categories => &subs::notes_category_list(),
			statuses   => &subs::notes_status_list(),
			counts     => { journal => 1 },
			total      => 1,
			selected   => &subs::notes_category_default(),
			header_agent => 1,
			notes      => [ {
				uuid => 'u2', timestamp => '1000', server_time => '1000', app => 'notes',
				category => 'journal', status => 'open', text => $long_note,
			} ],
		}
	);
};
ok( defined $rendered_long && length $rendered_long, 'a long note renders' ) or diag($@);
like( $rendered_long, qr/data-text="\Q$long_note\E"/,
	'the whole note stays on the row for the editor' );
like( $rendered_long, qr/data-sig="1000"/, 'the row carries the signature its heading is cached against' );
like( $rendered_long, qr/data-header-agent="1"/, 'a Guide model is announced to the browser' );
my ($shown_heading) = $rendered_long =~ m{<div class="note_text".*?(?<!%)>(.*?)</div>}s;
is( $shown_heading, $heading, 'the row shows the heading, cut at a word' );
isnt( $shown_heading, $long_note, 'the row does not show the whole note' );

# Without a Guide the list still draws the same heading and asks for nothing.
my $rendered_plain = eval {
	Mojo::Template->new( vars => 1, auto_escape => 1, name => 'notes/notes' )->render(
		$template,
		{
			categories => &subs::notes_category_list(),
			statuses   => &subs::notes_status_list(),
			counts     => { journal => 1 },
			total      => 1,
			selected   => &subs::notes_category_default(),
			header_agent => 0,
			notes      => [ {
				uuid => 'u3', timestamp => '1000', server_time => '1000', app => 'notes',
				category => 'journal', status => 'open', text => $long_note,
			} ],
		}
	);
};
like( $rendered_plain, qr/data-header-agent="0"/,
	'with no model the browser is told not to ask' );
my ($plain_heading) = $rendered_plain =~ m{<div class="note_text".*?(?<!%)>(.*?)</div>}s;
is( $plain_heading, $heading, 'and the server cut is still the heading' );

done_testing();
