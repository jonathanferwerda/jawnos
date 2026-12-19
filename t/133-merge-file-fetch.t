# tests-for: lib/JawnOS/Manager/Part17.pm
# covers:    A peer file that cannot be fetched during a sync merge (a big
#            gallery page, a peer worker that closes early) must not kill the
#            whole merge; the row is kept and its file is left for a later pass.
#            /file_open answers a refusal with the words "no", "none" or "not
#            found"; decoding one as base64 wrote the one- and three-byte stubs
#            that blank a main_image, so the body now goes through
#            synced_file_payload (t/239 covers its rules).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

my $src = read_file(root() . '/lib/JawnOS/Manager/Part17.pm');

ok( index($src, 'my $file_data = eval {') >= 0,
	'the peer file fetch runs inside an eval' );
ok( index($src, '$file_data && $file_data->is_success') >= 0,
	'a failed response is skipped' );
ok( index($src, '&subs::synced_file_payload($file_data->body, $dest)') >= 0,
	'the body goes through the sentinel-aware payload check' );
ok( index($src, 'decode_base64 $fd') < 0,
	'no unchecked base64 decode remains to turn "no" into a stub' );
ok( index($src, 'eval { write_file($dest,$fd) }') >= 0,
	'a file that cannot be written is skipped, the row is kept' );
ok( index($src, 'my $file_data = $configuration->{\'remote\'}->{\'ua\'}->get($url)->result;') < 0,
	'the unguarded fetch is gone' );
ok( index($src, "&Websocket::send('tab', { console => &Websocket::console_command('calculator') });") >= 0,
	'a merge tells every tab to repaint the appointment view' );
ok( index($src, "&subs::cache_delete({ app => \$u->{'app'}, context => 'template' });") >= 0,
	'a merge drops the moved app\'s cached window so the next render is current' );

# A machine set to files on demand keeps the reference and not the bytes: the
# eager copy above is skipped, and the entry names where the file lives so the
# first open can fetch it (t/341 covers the other half).
ok( index($src, 'if (&subs::files_on_demand()) {') >= 0,
	'a machine set to files on demand has its own branch');
ok( index($src, "\$fi->{'remote_f'} = \$file;") >= 0,
	'and keeps the path on the machine that has the file');
ok( index($src, "\$fi->{'remote_peer'} = (") >= 0,
	'and that machine\'s name');
ok( index($src, "\$fi->{'remote_uuid'} = \$fi->{'remote_peer'};") >= 0,
	'the on-demand entry also names the peer the browser must ask');
ok( index($src, "my \$peer_sig = \$configuration->{'remote'}->{'signatorial'}") >= 0,
	'a direct fetch that cannot copy the bytes still names the source peer');
ok( index($src, "\$fi->{'remote_uuid'} = \$peer_sig;") >= 0,
	'so the image and its thumb can be fetched through the signed relay');
ok( index($src, "\$fi->{'remote_f'} = \$file if \$file_type eq 'f';") >= 0,
	'and the full-file reference is not overwritten by the thumb path');

# The old local copy (a cached thumbnail beside the photo) is removed only after
# the incoming file is actually on this disk under its new name. Shredding it
# before the peer fetch let a failed fetch leave the app icon blank.
ok( index($src, 'my $replaced_local') >= 0, 'the replaced local file is remembered');
ok( index($src, 'my $hassethoff') < 0, 'nothing is shredded before the new copy is written');
my $assign = index($src, "\$fi->{\$file_type} = \$file;");
my $unlink = index($src, '&subs::secure_unlink($replaced_local);');
ok( $assign >= 0 && $unlink > $assign, 'the old local copy is removed after the new path is set');
ok( index($src, '!&subs::file_sentinel_stub($file)') >= 0 && $unlink > index($src, '!&subs::file_sentinel_stub($file)'),
	'and only when the new local file is real');

# A peer file list can carry bare strings (legacy paths, or uuids left by a
# machine that has gone): the merge dereferences every entry, so one string
# used to kill the whole pull - and every table behind it - on every pass.
ok( index($src, "ref \$_ eq 'HASH' ? \$_ : (m{[/\\\\]} ? { f => \$_ } : ())") >= 0,
	'bare string file entries are normalised at decode, not dereferenced' );

done_testing();
