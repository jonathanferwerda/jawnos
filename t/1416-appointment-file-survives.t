# tests-for: lib/JawnOS/Domain/File.pm lib/JawnOS/Manager/Part17.pm
# covers:    A later Start/Stop or a peer that never received a photo carries an
#            empty `file`. Newest-wins must not let that copy erase the files
#            the row already holds; a real file deletion still removes only the
#            named entries.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw/decode_json encode_json/;

my $held = encode_json([
	{ uuid => 'file-a', f => '/pictures/a.jpg', type => 'image' },
	{ uuid => 'file-b', f => '/pictures/b.jpg', type => 'image' },
]);
my $one = encode_json([
	{ uuid => 'file-a', f => '/pictures/a.jpg', type => 'image' },
]);

is(subs::appointment_file_survives($held, '', 'start', {}, [], 'appt-1'), $held,
	'an empty file on a later start keeps the held photo');
is(subs::appointment_file_survives($held, '[]', 'stop', {}, [], 'appt-1'), $held,
	'an empty JSON list on a stop keeps the held photo');
is(subs::appointment_file_survives($held, '', 'image', {}, [], 'appt-1'), '',
	'a media row may still carry an empty file');
is(subs::appointment_file_survives('', '', 'start', {}, [], 'appt-1'), '',
	'a row that never held a file stays empty');
is(subs::appointment_file_survives($held, encode_json([ { uuid => 'new', f => '/new.jpg' } ]), 'start', {}, [], 'appt-1'),
	encode_json([ { uuid => 'new', f => '/new.jpg' } ]),
	'an incoming non-empty file still wins');

is(subs::appointment_file_survives($held, '', 'start', { 'file-b' => 1 }, [], 'appt-1'), $one,
	'a file tombstone removes only the named photo');
my $deleted = [ {
	table => 'appointments', scope => 'file', uuid => 'appt-1',
	additional => encode_json({ file_uuid => 'file-a' }),
} ];
is(subs::appointment_file_survives($held, '', 'start', {}, $deleted, 'appt-1'),
	encode_json([ { uuid => 'file-b', f => '/pictures/b.jpg', type => 'image' } ]),
	'a queued file deletion also removes only the named photo');
is(subs::appointment_file_survives($held, '', 'start', { 'file-a' => 1, 'file-b' => 1 }, [], 'appt-1'), '',
	'when every held file is deleted the row is allowed to clear');

my $legacy = encode_json({ f => '/pictures/old.jpg', uuid => 'old' });
is(subs::appointment_file_survives($legacy, '', 'start', {}, [], 'appt-1'),
	encode_json([ { f => '/pictures/old.jpg', uuid => 'old' } ]),
	'a legacy single-entry file is kept as the list the merge now uses');

done_testing();
