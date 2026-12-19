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
			remote_uuid => 'peeruuid', remote_peer => 'peeruuid',
		} ]), encryption_standard => '' } ]);
	};
	my ($f, $thumb, $std, $remote) = Manager::attachment_resolve({ uuid => 'u1', f => '/missing/x.jpg' });
	is($f, '/sdcard/x.jpg', 'the appointment filing resolves the missing attachment path');
	is($thumb, '/sdcard/.thumbs/x.png', 'and its thumb');
	is($remote, 'peeruuid', 'and its remote source');
}

my $app_file = source('templates/apps/app_file.html.ep');
like($app_file, qr/-f "templates\/apps\/image_functions\/\$img_fn\.html\.ep"/,
	'the appointment file block only includes a function partial that exists');
my $message = source('templates/mail/message.html.ep');
like($message, qr/Manager::attachment_resolve\(\$att\)/, 'the chat bubble resolves the attachment filing');
like($message, qr/&remote_uuid=/, 'and asks for the remote copy when the bytes are elsewhere');
like($message, qr/my \$local_thumb = .*-e \$athumb/s, 'preferring a local thumb when this machine has it');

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
