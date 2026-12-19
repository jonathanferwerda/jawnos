# tests-for: lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Domain/Log.pm lib/JawnOS/Manager/Part31.pm lib/JawnOS/Manager/Part02.pm lib/JawnOS/Manager/Part04.pm lib/JawnOS/Domain/Remote.pm templates/apps/app_file.html.ep templates/mail/message.html.ep
# covers:    an MMS picture is visible on another machine: the appointment's file
#           entry keeps its thumb/remote source through log_reader, the Chat
#           bubble resolves the appointment filing to a local or remote file,
#           and the appointment file block only includes a function partial that exists.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

subs::preload('log_reader_file_preparer');
my $prepared = subs::log_reader_file_preparer({
	f => '/sdcard/DCIM/colin_urbaniak/x.jpg',
	thumb => '/sdcard/DCIM/colin_urbaniak/.thumbs/x.png',
	uuid => 'u1',
	name => 'IMG_1.jpg',
	remote_uuid => 'peeruuid',
	remote_peer => 'peeruuid',
	remote_f => '/sdcard/DCIM/colin_urbaniak/x.jpg',
}, 'colin_urbaniak');
is($prepared->{'preview'}, '/sdcard/DCIM/colin_urbaniak/.thumbs/x.png', 'the MMS thumb becomes the appointment preview');
is($prepared->{'remote_uuid'}, 'peeruuid', 'the remote uuid survives into the view');
is($prepared->{'remote_f'}, '/sdcard/DCIM/colin_urbaniak/x.jpg', 'and the remote path');
is($prepared->{'app'}, 'colin_urbaniak', 'and the appointment app is named');
is($prepared->{'file_type'}, 'img', 'the jpeg is still an image');

like(source('lib/JawnOS/Domain/Log.pm'), qr/log_reader_file_preparer\(\$file, \$a->\{'app'\}\)/,
	'the log reader passes the appointment app');

require "$root/lib/JawnOS/Manager/Part31.pm";
{ package FakeApptRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
}
{
	local *subs::db_query = sub {
		return FakeApptRows->new([ { file => encode_json([ {
			f => '/sdcard/x.jpg', thumb => '/sdcard/.thumbs/x.png', uuid => 'u1',
			remote_uuid => 'peeruuid', remote_peer => 'peeruuid', remote_f => '/other-device/x.jpg',
		} ]), encryption_standard => '', uuid => 'appt-uuid', app => 'colin_urbaniak' } ]);
	};
	my ($f, $thumb, $std, $remote, $remote_peer, $remote_f, $appt_uuid, $app) =
		Manager::attachment_resolve({ uuid => 'u1', f => '/missing/x.jpg' });
	is($f, '/sdcard/x.jpg', 'the appointment filing resolves the missing attachment path');
	is($thumb, '/sdcard/.thumbs/x.png', 'and its thumb');
	is($remote, 'peeruuid', 'and its remote source');
	is($remote_f, '/other-device/x.jpg', 'and the path on the machine that holds it');
	is($appt_uuid, 'appt-uuid', 'and the appointment that owns the file');
	is($app, 'colin_urbaniak', 'and its app');
}
{
	local *subs::db_query = sub {
		return FakeApptRows->new([ { file => encode_json([ {
			f => '/home/jawn/Pictures/2268400391/a.jpg.enc', thumb => '/home/jawn/Pictures/2268400391/.thumbs/a.png.enc',
			uuid => 'u2', type => 'image' } ]), encryption_standard => '',
			uuid => 'appt-old', app => '2268400391' } ]);
	};
	my ($f, undef, undef, $remote, undef, $remote_f, $appt_uuid, $app) =
		Manager::attachment_resolve({ uuid => 'u2', f => '/missing/a.jpg.enc' });
	is($f, '/home/jawn/Pictures/2268400391/a.jpg.enc', 'an old MMS filing resolves its local path');
	is($remote, undef, 'with no recorded remote source');
	is($remote_f, undef, 'and no remote path');
	is($appt_uuid, 'appt-old', 'but the appointment identity is carried to fetch it');
	is($app, '2268400391', 'and the app');
}

my $app_file = source('templates/apps/app_file.html.ep');
like($app_file, qr/-f "templates\/apps\/image_functions\/\$img_fn\.html\.ep"/,
	'the appointment file block only includes a function partial that exists');
my $message = source('templates/mail/message.html.ep');
like($message, qr/Manager::attachment_resolve\(\$att\)/, 'the chat bubble resolves the attachment filing');
like($message, qr/&remote_uuid=/, 'and asks for the remote copy when the bytes are elsewhere');
like($message, qr/my \$local_thumb = .*-e \$athumb/s, 'preferring a local thumb when this machine has it');
like($message, qr/&appt_uuid=/, 'an old attachment with no remote source names its appointment file');
like($message, qr/\$aremote_f \|\| \$att->\{'remote_f'\}/, 'and relays the path the other machine knows');

like($app_file, qr/\$display_file = .*\$f->\{'remote_f'\}/,
	'the appointment file block relays the peer path when the local one is elsewhere');
like($app_file, qr/&appt_uuid=/, 'and names the appointment file when neither machine recorded a path');
like($app_file, qr/\$f->\{'uuid'\} && \$l->\{'uuid'\}/,
	'so a synced row with no local bytes is not skipped entirely');

my $part02 = source('lib/JawnOS/Manager/Part02.pm');
like($part02, qr/return 0 unless defined \$type && \$type =~ m\{\^\(\?:audio\|video\|image\)\/\}/,
	'the FUSE streamer serves images as well as audio and video');
my $part04 = source('lib/JawnOS/Manager/Part04.pm');
my $fuse_calls = () = $part04 =~ /if \(\$file && \$file =~ m\{\^\/\(\?:sdcard\|storage\)\/\} && &stream_fuse_media\(\$c, \$file, \$play_range\)\) \{ return; \}/g;
cmp_ok($fuse_calls, '>=', 2, 'plain and sealed file paths both stream FUSE media instead of render_file');

my $remote = source('lib/JawnOS/Domain/Remote.pm');
like($remote, qr/signatorial => \$remote_uuid/,
	'a file relay resolves a merged entry that carries the peer signatorial');
like($remote, qr/where signatorial = \?/, 'and the priority queue does too');

done_testing();
