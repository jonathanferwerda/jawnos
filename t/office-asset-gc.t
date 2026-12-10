# tests-for: lib/JawnOS/Office/Store.pm scripts/office_asset_gc.pl
# covers:    Office asset GC - a row no current or revision model names is
#            collected after the age floor, its managed house file is removed,
#            an empty per-document folder goes, and referenced, young and
#            unmanaged files are left alone. Dry run changes nothing.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(write_file);
use JawnOSTest;
use JawnOS::Office::Store ();

my $sandbox = sandbox();
local $subs::home_dir = $sandbox;
subs::preload($_) for qw(
	setting_grabber rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed home
);

my $documents = "$sandbox/Documents";
my $base = "$documents/Office/assets";
make_path($base);

# document_location is where the GC finds the managed assets folder.
local *subs::setting_grabber = sub {
	my ($opt) = @_;
	return $documents
		if ref $opt eq 'HASH'
		&& ($opt->{'app'} // '') eq 'misc'
		&& ($opt->{'setting'} // '') eq 'document_location';
	return '';
};

my $now = &subs::rightNow();
my $old = $now - 48 * 3600000;

sub put_asset {
	my ($doc_uuid, $name, $timestamp) = @_;
	my $dir = "$base/$doc_uuid";
	make_path($dir) unless -d $dir;
	my $file = "$dir/$name.png";
	write_file($file, "PNG-$name");
	my $row = JawnOS::Office::Store::office_asset_put({
		document_uuid => $doc_uuid,
		file          => $file,
		mime          => 'image/png',
		size          => length("PNG-$name"),
		sha256        => 'x',
		timestamp     => $timestamp,
	});
	return ($row->{'uuid'}, $file);
}

my $doc = JawnOS::Office::Store::office_document_create({
	kind  => 'writer',
	title => 'GC fixture',
	model => { schema => 1, blocks => [ { type => 'p', runs => [] } ] },
});
my $uuid = $doc->{'uuid'};

my ($head_asset, $head_file)     = put_asset($uuid, 'head', $now);
my ($nested_asset)               = put_asset($uuid, 'nested', $now);
my ($rev_asset, $rev_file)       = put_asset($uuid, 'revision', $now);
my ($old_orphan, $old_file)      = put_asset($uuid, 'old', $old);
my ($young_orphan, $young_file)  = put_asset($uuid, 'young', $now);

# The head names one asset directly and one inside a table cell.
JawnOS::Office::Store::office_document_save(
	{
		uuid  => $uuid,
		model => {
			schema => 1,
			blocks => [
				{ type => 'image', asset => $head_asset },
				{ type => 'table', rows => [ [ { blocks => [ { type => 'image', asset => $nested_asset } ] } ] ] },
			],
		},
	},
	1,
	{ summary => 'head model' },
);

# A revision names another asset the head no longer does.
JawnOS::Office::Store::office_document_note_revision(
	$uuid, 1, 'revision with a picture',
	{ schema => 1, blocks => [ { type => 'image', asset => $rev_asset } ] },
	'',
);

# A row whose file is already gone is still garbage.
my $missing = JawnOS::Office::Store::office_asset_put({
	document_uuid => $uuid,
	file          => "$base/$uuid/missing.png",
	mime          => 'image/png',
	size          => 1,
	sha256        => 'x',
	timestamp     => $old,
});

# A file outside the managed folder is never unlinked.
my $outside_file = "$sandbox/outside.png";
write_file($outside_file, 'outside');
my $outside = JawnOS::Office::Store::office_asset_put({
	document_uuid => $uuid,
	file          => $outside_file,
	mime          => 'image/png',
	size          => 7,
	sha256        => 'x',
	timestamp     => $old,
});

# A second document whose only picture is garbage, to prove the empty folder goes.
my $doc2 = JawnOS::Office::Store::office_document_create({
	kind  => 'writer',
	title => 'GC empty folder',
	model => { schema => 1, blocks => [] },
});
my ($dir_orphan, $dir_orphan_file) = put_asset($doc2->{'uuid'}, 'only', $old);

# --- dry run ------------------------------------------------------------------
my $dry = JawnOS::Office::Store::office_asset_gc({ min_age_hours => 1 });
is( $dry->{'apply'}, 0, 'a dry run does not apply' );
is( $dry->{'collected'}, 3, 'it plans the old, missing-file and empty-folder rows' );
is( $dry->{'files_deleted'}, 0, 'and removes no file' );
is( $dry->{'rows_deleted'}, 0, 'and no row' );
ok( -f $old_file, 'the old orphan file is still there' );
ok( -f $dir_orphan_file, 'and the second document picture' );
ok( JawnOS::Office::Store::office_asset_get($old_orphan), 'and its row' );

# --- apply --------------------------------------------------------------------
my $gc = JawnOS::Office::Store::office_asset_gc({ apply => 1, min_age_hours => 1 });
is( $gc->{'collected'}, 3, 'the same three rows are collected' );
is( $gc->{'files_deleted'}, 2, 'the two existing orphan files are removed' );
is( $gc->{'rows_deleted'}, 3, 'and all three rows' );
ok( !-e $old_file, 'the old orphan file is gone' );
ok( !-e $dir_orphan_file, 'the second document picture is gone' );
ok( !JawnOS::Office::Store::office_asset_get($old_orphan), 'the old orphan row is gone' );
ok( !JawnOS::Office::Store::office_asset_get($dir_orphan), 'the second orphan row is gone' );
ok( !JawnOS::Office::Store::office_asset_get($missing->{'uuid'}), 'the missing-file row is gone' );
ok( !-d "$base/$doc2->{'uuid'}", 'the now-empty per-document folder is gone' );

ok( -f $head_file, 'a referenced file stays' );
ok( -f $rev_file, 'a revision-only file stays' );
ok( -f $young_file, 'a young unreferenced file stays' );
ok( JawnOS::Office::Store::office_asset_get($head_asset), 'the referenced row stays' );
ok( JawnOS::Office::Store::office_asset_get($rev_asset), 'the revision-only row stays' );
ok( JawnOS::Office::Store::office_asset_get($young_orphan), 'the young row stays' );
ok( -d "$base/$uuid", 'a folder still holding a referenced picture stays' );

ok( -f $outside_file, 'a file outside the managed folder is never unlinked' );
ok( JawnOS::Office::Store::office_asset_get($outside->{'uuid'}), 'and its row is kept' );
my ($outside_skip) = grep { ($_->{'uuid'} // '') eq $outside->{'uuid'} } @{ $gc->{'skipped'} || [] };
ok( $outside_skip, 'the unmanaged file is reported as skipped' );

is( scalar @{ $gc->{'errors'} || [] }, 0, 'the run reports no errors' );

done_testing();
