# tests-for: scripts/gallery/seed/media.sh scripts/gallery/seed/gallery_seed.py scripts/gallery/seed/phone_seed.py lib/JawnOS/Manager/Part04.pm
# covers:    The demo gallery albums live in app-named folders
#            (Pictures/<app>/), the names the manager itself derives
#            thumbnails and covers from — display-named folders
#            ("Plein Air") made every cover answer 'none'.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($file) = @_;
	open my $fh, '<', $file or die "read $file: $!";
	my $c = do { local $/; <$fh> } // '';
	close $fh;
	return $c;
}

my $media = slurp("$root/scripts/gallery/seed/media.sh");
for my $disp ('T-Watch', 'T-Deck', 'Studio', 'Plein Air', 'Portraits') {
	unlike($media, qr{Pictures/\Q$disp\E/}, "media.sh has no display-named album folder $disp");
}
like($media, qr{Pictures/plein_air}, 'media.sh stages the plein_air app folder');
like($media, qr/\.thumbs.*200x200|200x200.*\.thumbs/s, 'media.sh pre-generates album thumbnails at the factory size');

my $part04 = slurp("$root/lib/JawnOS/Manager/Part04.pm");
unlike($part04, qr/\$data = read_file\(\$file_data->\{'thumb'\}\);/,
	'a missing generated thumb is never read_file-d blind (the 500)');
like($part04, qr/-e \$file_data->\{'thumb'\}/, 'the thumb read is guarded by existence');

my $seed = slurp("$root/scripts/gallery/seed/gallery_seed.py");
my %albums = $seed =~ /'([\w-]+)': \('([\w-]+)',/g;
is(scalar keys %albums, 5, 'gallery_seed maps five albums');
for my $app (sort keys %albums) {
	is($albums{$app}, $app, "gallery_seed folder for $app is the app name");
}

# Functional: seeding against a HOME whose albums are app-named records
# app-named file paths (the manager renames thumbs from the app name).
my $tmp = tempdir(CLEANUP => 1);
make_path("$tmp/Pictures/plein_air");
make_path("$tmp/Pictures/t-watch");
make_path("$tmp/Pictures/t-deck");
make_path("$tmp/Pictures/studio");
make_path("$tmp/Pictures/portraits");
open my $pf, '>', "$tmp/Pictures/plein_air/01.jpg" or die $!;
print {$pf} 'x';
close $pf;

my $db = "$tmp/demo.db";
{
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1 });
	$dbh->do('create table appointments (app text, timestamp text, type text, file text, server_time text, device text, uuid text, seen text, ost text, pos text)');
	$dbh->do('create table settings (setting text, value text, timestamp text, app text, server_time text, device text, subsetting text, uuid text, ost text)');
	$dbh->do('create table warehouse (item text)');
	$dbh->disconnect;
}

local $ENV{HOME} = $tmp;
my $out = system('python3', "$root/scripts/gallery/seed/gallery_seed.py", $db);
is($out, 0, 'gallery_seed runs against app-named folders');

{
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1 });
	my ($file) = $dbh->selectrow_array(
		"select file from appointments where app='plein_air'");
	ok(defined $file, 'plein_air album row seeded');
	my $files = decode_json($file);
	is(scalar @$files, 1, 'one photo in the seeded album');
	like($files->[0]{f}, qr{/Pictures/plein_air/01\.jpg$},
		'recorded path is the app-named folder the manager derives covers from');
	like($files->[0]{thumb}, qr{/Pictures/plein_air/\.thumbs/01\.png$},
		'recorded thumb sits beside the photo where the manager looks');
	$dbh->disconnect;
}

done_testing();
