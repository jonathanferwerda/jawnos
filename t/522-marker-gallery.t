# tests-for: lib/JawnOS/Controller/manager_misc13.pm
# covers:    the Marker gallery reads saved drawings from appointments (the
#            drawings table it asked for was never written), offers each image
#            through /file_open with the app/timestamp/uuids that route needs,
#            honours the app and timestamp filters, skips a row with no image,
#            and answers an empty list when nothing is saved.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);
use DBI;
use JSON::PP qw(encode_json);
use Mojo::Util qw(url_unescape);

# A route action is a sub in the Manager package; load the controller (it is
# not part of the core the harness starts) and drive the route with a stand-in
# controller, so the test sees the JSON the browser would receive.
require(root() . '/lib/JawnOS/Controller/manager_misc13.pm');

package GalleryTestController {
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

package GalleryFakeResult {
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

package main;

# The real schema, in memory: the gallery's query runs against the same table
# the save route writes, not a stub shaped like it.
my $schema = read_file(root() . '/database/schema.sql');
my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do($_) for grep { /\S/ } split /;[ \t]*\n/, $schema;

my $photos = '/home/house/Pictures';
my $insert = $dbh->prepare(
	'insert into appointments (uuid, app, timestamp, type, file, server_time) values (?,?,?,?,?,?)'
);
$insert->execute('appt-marker-sealed', 'marker', '1700000000000', 'image', encode_json([
	{
		f => "$photos/marker/1700000000000.png.enc",
		of => '1700000000000.png',
		type => 'image',
		uuid => 'file-marker-sealed',
		server_time => '1700000000000',
	},
]), '1700000000000');
$insert->execute('appt-marker-plain', 'marker', '1700000001000', 'image', encode_json([
	{
		f => "$photos/marker/1700000001000.png",
		type => 'image',
		uuid => 'file-marker-plain',
		server_time => '1700000001000',
	},
]), '1700000001000');
# an image entry whose own extension is the only type it carries is still a
# drawing; a video row is not
$insert->execute('appt-marker-ext', 'marker', '1700000001100', 'file', encode_json([
	{
		f => "$photos/marker/1700000001100.jpg",
		uuid => 'file-marker-ext',
	},
]), '1700000001100');
$insert->execute('appt-marker-video', 'marker', '1700000002000', 'video', encode_json([
	{
		f => "$photos/marker/1700000002000.mp4",
		type => 'video',
		uuid => 'file-marker-video',
	},
]), '1700000002000');
# no file list at all, and a file list that names no picture
$insert->execute('appt-marker-empty', 'marker', '1700000003000', 'note', '[]', '1700000003000');
$insert->execute('appt-marker-null', 'marker', '1700000003500', 'note', undef, '1700000003500');
$insert->execute('appt-other', 'other', '1700000004000', 'image', encode_json([
	{
		f => "$photos/other/1700000004000.png.enc",
		of => '1700000004000.png',
		type => 'image',
		uuid => 'file-other',
		server_time => '1700000004000',
	},
]), '1700000004000');
$insert->finish;

my $query_db = sub {
	my ($query, @bind) = @_;
	my $sth = $dbh->prepare($query);
	$sth->execute(@bind);
	return GalleryFakeResult->new($sth->fetchall_arrayref({}));
};

my $gallery = sub {
	my (%param) = @_;
	my $c = GalleryTestController->new(param => \%param);
	Manager::action_44779($c);
	return $c->{'rendered'};
};

{
	no warnings 'redefine';
	local *subs::db_query = $query_db;

	# --- default app: Marker, and only its image entries -------------------
	my $got = $gallery->();
	is($got->{'app'}, 'marker', 'the gallery defaults to the Marker app');
	is(scalar @{ $got->{'drawings'} }, 3,
		'the video, the empty list and the null file contribute no drawing');
	is_deeply([ map { $_->{'timestamp'} } @{ $got->{'drawings'} } ],
		[ '1700000001100', '1700000001000', '1700000000000' ],
		'the newest drawing is first');

	my ($sealed) = grep { $_->{'uuid'} eq 'file-marker-sealed' } @{ $got->{'drawings'} };
	ok($sealed, 'the sealed drawing is listed');
	is($sealed->{'paper'}, 'paper_1700000000000',
		'paper keeps Marker\'s paper_<timestamp> name');
	is($sealed->{'timestamp'}, '1700000000000', 'the drawing carries its timestamp');
	is($sealed->{'server_time'}, '1700000000000', 'and the file entry\'s server time');
	is($sealed->{'type'}, 'image', 'the drawing is an image');
	like($sealed->{'image'}, qr{\A/\S+\z}, 'the image is a root-relative URL');
	like($sealed->{'image'}, qr{\A/file_open\?}, 'the image opens through /file_open');
	unlike($sealed->{'image'},
		qr{\A/(?:home|tmp|var|usr|opt|srv|mnt|root|proc|sys)/},
		'and not as a filesystem path the overlay would refuse');
	unlike($sealed->{'image'}, qr{\Q$photos\E}, 'the path is percent-encoded, not raw');

	my ($query) = $sealed->{'image'} =~ /\?(.*)\z/;
	my %q = map { split /=/, $_, 2 } split /&/, $query;
	is(url_unescape($q{'file'}), "$photos/marker/1700000000000.png.enc",
		'file names the sealed picture /file_open must decrypt');
	is(url_unescape($q{'app'}), 'marker', 'app travels with it so /file_open can gate the media');
	is(url_unescape($q{'timestamp'}), '1700000000000', 'the drawing timestamp travels too');
	is(url_unescape($q{'app_uuid'}), 'appt-marker-sealed', 'the record uuid is named');
	is(url_unescape($q{'file_uuid'}), 'file-marker-sealed', 'and the file uuid');

	my ($ext) = grep { $_->{'uuid'} eq 'file-marker-ext' } @{ $got->{'drawings'} };
	ok($ext, 'a file entry typed by its own extension is a drawing');

	# --- the app filter ----------------------------------------------------
	my $other = $gallery->(app => 'other');
	is($other->{'app'}, 'other', 'the app filter is honoured');
	is(scalar @{ $other->{'drawings'} }, 1, 'only the other app\'s drawing is returned');
	is($other->{'drawings'}->[0]->{'uuid'}, 'file-other', 'and it is that drawing');
	like($other->{'drawings'}->[0]->{'image'}, qr{&app=other}, 'its URL names its own app');

	# --- the timestamp filter ----------------------------------------------
	my $one = $gallery->(timestamp => '1700000000000');
	is(scalar @{ $one->{'drawings'} }, 1, 'a timestamp names one drawing');
	is($one->{'drawings'}->[0]->{'uuid'}, 'file-marker-sealed', 'the requested drawing');
	# Marker's Gallery button sends its window clock, not a drawing stamp: a
	# timestamp that names no saved drawing lists the app's drawings rather than
	# answering nothing, so that button keeps working.
	my $clock = $gallery->(timestamp => '1699999999999');
	is(scalar @{ $clock->{'drawings'} }, 3,
		'a window clock that names no drawing does not blank the gallery');
	is(ref $clock->{'drawings'}, 'ARRAY', 'and the answer is still an array');

	# --- nothing saved -----------------------------------------------------
	my $empty = $gallery->(app => 'nothing_saved');
	is(ref $empty->{'drawings'}, 'ARRAY', 'an app with no drawings answers an array');
	is(scalar @{ $empty->{'drawings'} }, 0, 'with no drawings');
	like($empty->{'html'}, qr/<h2>/, 'and the html heading still renders');
}

$dbh->disconnect;

done_testing();
