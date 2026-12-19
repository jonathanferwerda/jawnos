# tests-for: lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Controller/manager_misc5.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Domain/Sync.pm lib/JawnOS/Manager/Part36.pm public/js/manager/manager/06_appointment_distance.js public/js/manager/camera.js templates/apps/app_file.html.ep
# covers:    A photo write must reach the other machines while the writing one
#            is still awake, not on the next two-minute sync beat. The upload
#            route now announces the finished row, the action forwards the row's
#            own server_time (so the 30-second digest cache cannot hide it), and
#            the uploader shows the chosen picture before the answer lands.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use feature 'signatures';
no warnings 'experimental::signatures';

my $root = repo_root();

my $embedded = read_file("$root/lib/JawnOS/Domain/Embedded.pm");
my ($announce_body) = $embedded =~ /(sub remote_available_announce \{.*?\n\})/s;
my ($action_body) = $embedded =~ /(sub remote_available_announce_action \{.*?\n\})/s;
ok(defined $announce_body, 'remote_available_announce is present');
ok(defined $action_body, 'remote_available_announce_action is present');

# --- the announce action forwards the row's own stamp ----------------------
{
	package Mojo::IOLoop;
	sub reset { return 1 }
	package TestSubs;
	our ($got, $runs);
	sub subprocessor {
		my ($code, $params) = @_;
		$runs++;
		$code->();
	}
	sub remote_available_announce {
		$got = $_[0];
		return 0;
	}
	package TestController;
	sub new {
		my ($class, $params) = @_;
		return bless { stash => {}, params => $params || {} }, $class;
	}
	sub stash {
		my ($self, $key, $value) = @_;
		if (@_ >= 3) { $self->{'stash'}->{$key} = $value; return $value; }
		return $self->{'stash'}->{$key};
	}
	sub param {
		my ($self, $key) = @_;
		return $self->{'params'}->{$key};
	}
	package main;
}

my $compiled = eval "package TestSubs;\n$action_body\n1;";
is($@, '', 'the extracted announce action compiles against the stubs');

my $c = TestController->new({});
is(TestSubs::remote_available_announce_action($c, { newest => 1797193532503 }), 1,
	'a local write asks the peers to pull');
is($TestSubs::got->{'newest'}, 1797193532503, 'the action hands the row stamp to the announce');
is($TestSubs::runs, 1, 'the announce runs once');
is(TestSubs::remote_available_announce_action($c, { newest => 2 }), 0,
	'a second call in the same request stays quiet');
is($TestSubs::runs, 1, 'the second call does not fork another announce');

my $relay = TestController->new({ relay_id => 'relay-1' });
is(TestSubs::remote_available_announce_action($relay, { newest => 3 }), 0,
	'a relayed write does not announce');

# --- the announce uses the supplied stamp without the digest scan ---------
{
	package subs;
	no warnings 'redefine';
	sub random_string_creator { return 'b' x 30 }
	sub peer_retry_blocked { return 0 }
	sub peer_retry_ok { return 1 }
	sub peer_retry_failed { return 1 }
	package AnnounceRows;
	sub new { return bless { rows => $_[1] || [] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package AnnouncePeer;
	sub new { return bless { posted => [] }, $_[0] }
	sub connect_timeout { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub post {
		my ($self, $url, %args) = @_;
		push @{$self->{'posted'}}, { url => $url, json => $args{'json'} };
		return AnnounceReply->new;
	}
	package AnnounceReply;
	sub new { return bless { pull => 1 }, $_[0] }
	sub result { return $_[0] }
	sub is_success { return 1 }
	sub body { return '{"pull":1}' }
	package AnnounceSubs;
	our ($digest_calls, $peers, $ua, $held);
	$peers = [];
	sub signatorial_designer { return 'a' x 32 }
	sub sync_digest_map { $digest_calls++; return { appointments => { max => 777 } } }
	sub rightNow { return 1000000 }
	sub db_select { return AnnounceRows->new($peers) }
	sub peer_useragent { return ($ua, { manager => 'http://peer' }) }
	sub decode_json { return { pull => 1 } }
	sub cache_set { $held = $_[1] }
	sub wake_hold_touch { return 1 }
	package main;
}

$compiled = eval "package AnnounceSubs;\n$announce_body\n1;";
is($@, '', 'the extracted announce compiles against the stubs');

$AnnounceSubs::digest_calls = 0;
AnnounceSubs::remote_available_announce({ newest => 12345 });
is($AnnounceSubs::digest_calls, 0, 'a supplied stamp skips the cached digest scan');

$AnnounceSubs::digest_calls = 0;
AnnounceSubs::remote_available_announce();
is($AnnounceSubs::digest_calls, 1, 'no stamp still reads the digest');

$AnnounceSubs::peers = [ { signatorial => 'c' x 32, connection => 'active', server_time => 999 } ];
$AnnounceSubs::ua = AnnouncePeer->new;
is(AnnounceSubs::remote_available_announce({ newest => 4242, table => 'appointments' }), 1, 'a peer that needs the rows says pull');
is($AnnounceSubs::ua->{'posted'}->[0]->{'json'}->{'newest'}, 4242, 'the peer hears the row stamp');
is($AnnounceSubs::ua->{'posted'}->[0]->{'json'}->{'table'}, 'appointments', 'the peer hears which table moved');
ok($AnnounceSubs::held, 'a peer pull holds the writing machine up');

# --- the media routes and the writer announce at the right moment ----------
my $upload = read_file("$root/lib/JawnOS/Controller/manager_misc5.pm");
like($upload,
	qr/file_encrypter\(\{ app => .*?remote_available_announce_action\(\$c, \{ newest => &subs::rightNow\(\), table => 'appointments' \}\).*?my \$written_row/s,
	'the upload announces after the files are sealed and the row is final');
like($upload, qr/if \(\(\$c->param\('cv'\) \|\| ''\) eq 'yes'\)/,
	'the full window render is opt-in');

my $capture = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
like($capture, qr/remote_available_announce_action\(\$c, \{ newest => &subs::rightNow\(\), table => 'appointments' \}\)/,
	'a camera capture announces its finished row');
like($capture, qr/unless \(\(\$file \/\/ ''\) eq 'denial'\)/,
	'a refused capture announces nothing');

my $writer = read_file("$root/lib/JawnOS/Manager/Part05.pm");
like($writer, qr/remote_available_announce_action\(\$c, \{ newest => \$app->\{'server_time'\}, table => 'appointments' \}\)/,
	'an ordinary appointment write announces its own stamp');
like($writer, qr/unless \$mirror.*?'measure'.*?\$app->\{'file'\}/s,
	'a mirror, a measure and a media row keep the announce for their own path');
like($writer, qr/remote_available_announce_action\(\$c, \{ newest => \$app->\{'server_time'\}, table => 'appointments' \}\)\s*\}\s*\n\s*unless \$mirror/,
	'a quiet child announces its row too; only its window render is skipped');

my $available = read_file("$root/lib/JawnOS/Controller/manager_misc13.pm");
like($available, qr/context => 'sync_priority'/, 'the receiving machine remembers which table moved');
like($available, qr/table => \$table,/, 'and hands the hint on over the relay');
like($available, qr/context => 'sync_row'/, 'the announce also remembers the row time');
like($available, qr/my \$hinted = \(length \$table && \$newest > 0\)/, 'and nudges a pull even below the watermark');
my $sync = read_file("$root/lib/JawnOS/Domain/Sync.pm");
like($sync, qr/\$rank\{\$priority\} = -1/, 'the capped pull can give the hinted table the slot when it is the oldest waiting');
like($sync, qr/sub sync_row_hint/, 'and can add the row cut to the plan');
my $part36 = read_file("$root/lib/JawnOS/Manager/Part36.pm");
like($part36, qr/context => 'sync_priority'/, 'the pull reads the table hint for its peer');
like($part36, qr/sync_plan_step\(\$plan, 1, \$seen, \$priority_table\)/, 'and passes it to the plan step');
like($part36, qr/sync_row_hint\(\$plan, \$row_hint\)/, 'the pull reads the row cut too');

# --- the uploader shows the picture before the answer ----------------------
my $js = read_file("$root/public/js/manager/manager/06_appointment_distance.js");
like($js, qr/function jawnUploadPreviewAdd/, 'the uploader has an instant preview');
like($js, qr/formData\.append\('cv', 'yes'\)/, 'an appointment upload asks for the window redraw');
like($js, qr/centreViewWriter\(response\.cv\)/, 'the uploader uses the redraw it asked for');
like($js, qr/appointmentDetailGrabber\(response\.app, response\.uuid\)/,
	'an appointment upload redraws the row it just changed');
like($upload, qr/&Websocket::send\('tab', \{ console => &Websocket::console_command\('appointmentDetailGrabber'/,
	'the upload push goes on the tab channel the page listens to');
my $app_file = read_file("$root/templates/apps/app_file.html.ep");
like($app_file, qr/class="app_file_block".*?app_uuid=.*?file_uuid=/s,
	'every file carries one wrapper with both ids');
like($app_file, qr/<\/div>\s*\n\s*<% \} %>/,
	'and the wrapper closes inside the per-file loop');

my $camera = read_file("$root/public/js/manager/camera.js");
like($camera, qr/jawnUploadPreviewAdd/, 'a webcam capture keeps its frame on screen while it uploads');
like($camera, qr/jawnUploadPreviewClear\(preview\)/, 'the capture preview is cleared when the upload answers');

done_testing();
