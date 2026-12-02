# tests-for: lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm perl/junderground.pl templates/appointment_wrapper.html.ep templates/apps/remote.html.ep public/js/manager/manager/13_remote_access.js public/js/manager/remote/01_viewer_iife.js public/css/manager.css perl/help/topics_web.pl perl/help/topics_features.pl
# covers:    The operator half of Remote access: the switch helpers, the three
#            /manager/remote_access routes, the appointment Connect-group panel,
#            and the viewer query-param start. The live switch is not available,
#            so this pins source shape, not a live call.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root js_source template_source help_source);
use Probe;

my $root = repo_root();

sub action_body {
	my ($src, $name) = @_;
	my ($body) = $src =~ /(sub \Q$name\E\b.*?)(?=\nsub [A-Za-z_]\w*\b|\z)/s;
	return $body || '';
}

# ------------------------------------------------------------------- routes
my $routes = Probe::routes($root);
my %at = map { lc($_->{'method'}) . ' ' . $_->{'path'} => $_ } @$routes;

is($at{'post /manager/remote_access/generate'}{'action'}, 'action_9307', 'generate route reaches its action');
is($at{'get /manager/remote_access/pending'}{'action'}, 'action_9308', 'pending route reaches its action');
is($at{'post /manager/remote_access/confirm'}{'action'}, 'action_9309', 'confirm route reaches its action');

# --------------------------------------------------------------- controller
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc2.pm");
my $generate = action_body($controller, 'action_9307');
my $pending  = action_body($controller, 'action_9308');
my $confirm  = action_body($controller, 'action_9309');
my $page     = action_body($controller, 'action_9301');

for my $pair (['generate', $generate], ['pending', $pending], ['confirm', $confirm]) {
	like($pair->[1], qr/session\('privilege'\) .* eq 'citizen'|privilege.*?eq 'citizen'/s,
		"$pair->[0] is citizen-only");
}

like($generate, qr/jg_room_register/, 'generate registers a switch room');
like($generate, qr/jg_room_pass/, 'generate mints the one-use pass');
like($generate, qr/max => 2/, 'the room keeps the two-person remote shape');
like($generate, qr/REMOTE_PASS_TTL_OK/, 'generate only accepts a listed pass lifetime');
like($generate, qr/random_string_creator\(8, 'A-Z0-9'\)/, 'the code is 8 characters from A-Z0-9');
like($generate, qr/jg_remote_register/, 'generate registers the code with the switch');
like($generate, qr/context => 'remote_access'/, 'generate stores a remote_access cache row');
like($generate, qr/subcontext => \$code/, 'the row is keyed by the code');
like($generate, qr/data => encode_json\(\{\s*app => \$app,\s*label => \$label,\s*room => \$room,\s*expires => \$pass_until,\s*revoke_id => \$revoke_id,/s,
	'the stored data is {app,label,room,expires,revoke_id}');
unlike($generate, qr/data => encode_json\(\{[^}]*pass =>/s, 'the stored data never carries the pass');
like($generate, qr/context => 'remote_revoke'/, 'generate mirrors the one-use revoke row');
like($generate, qr/jti => \$pass_jti/, 'the revoke row keeps the switch jti behind the id');
like($generate, qr/url => 'https:\/\/thejunderground\.com'/, 'generate names the customer site');
like($generate, qr/revoke_id => \$revoke_id/, 'generate returns the revoke id');
like($generate, qr/ok => 0, error => \$switch_error->\(\$registered/, 'a failed switch call is not success');
like($generate, qr/log_writer\('remote access generate: room register failed: ' \. \$switch_error->\(\$made/,
	'generate logs a failed room register with its switch code');
like($generate, qr/log_writer\('remote access generate: pass mint failed: ' \. \$switch_error->\(\$pass/,
	'generate logs a failed pass mint with its switch code');
like($generate, qr/log_writer\('remote access generate: code register failed: ' \. \$switch_error->\(\$registered/,
	'generate logs a failed code register with its switch code');
unlike($generate, qr/log_writer\([^)]*\$pass_token/, 'generate never logs the pass token');

like($pending, qr/context => 'remote_access'/, 'pending reads the local remote_access rows');
like($pending, qr/jg_remote_pending/, 'pending reads the switch waiting list');
like($pending, qr/\$local\{\$code\}/, 'pending matches switch requests by code');
like($pending, qr/requests => \\\@requests/, 'pending returns a requests list');
unlike($pending, qr/\{'pass'\}|pass =>/, 'pending never returns the pass');

like($confirm, qr/jg_join\(\$c, \$handle, \$room, ''\)/, 'confirm joins the room as the House');
like($confirm, qr/jg_remote_confirm\(\$c, \$code\)/, 'confirm tells the switch');
like($confirm, qr/context => 'remote_access', subcontext => \$code/, 'confirm reads the local code row');
like($confirm, qr/my \$revoke_id = \$data->\{'revoke_id'\}/, 'confirm reads the revoke id from its own row');
unlike($confirm, qr/context => 'remote_revoke'/, 'confirm does not scan remote_revoke rows');
like($confirm, qr/db_update\('cache'/, 'confirm marks the local row');
like($confirm, qr/viewer_ws =>/, 'confirm returns the viewer socket');
like($confirm, qr/grant => \$grant/, 'confirm returns the grant');
like($confirm, qr/revoke_id => \$revoke_id/, 'confirm returns the revoke id for the viewer');

like($page, qr/param\('ws'\)/, 'the viewer page reads a ws query param');
like($page, qr/remote_ws =>/, 'the ws is stashed for the template');
like($page, qr/param\('grant'\)/, 'the viewer page reads a grant query param');

# --------------------------------------------------------- the switch client
my $jg = read_file("$root/perl/junderground.pl");
my $register = action_body($jg, 'jg_remote_register');
my $sw_pending = action_body($jg, 'jg_remote_pending');
my $sw_confirm = action_body($jg, 'jg_remote_confirm');
like($jg, qr/sub jg_remote_register/, 'the switch client has jg_remote_register');
like($jg, qr/sub jg_remote_pending/, 'the switch client has jg_remote_pending');
like($jg, qr/sub jg_remote_confirm/, 'the switch client has jg_remote_confirm');
like($register, qr{/v1/houses/\$h/remote/codes}, 'register posts to the codes route');
like($register, qr/code => \$code,/, 'register sends the code');
like($register, qr/pass => \$info\{'pass'\}/, 'register sends the pass');
like($register, qr/\\A\[A-Z0-9\]\{8\}\\z/, 'register refuses a code that is not 8 from A-Z0-9');
like($register, qr/1\);/, 'register signs the call');
like($sw_pending, qr{/v1/houses/\$h/remote/requests}, 'pending reads the requests route');
like($sw_confirm, qr{remote/requests/\$code/confirm}, 'confirm posts to the request confirm route');
like($sw_confirm, qr/\$jg_json->encode\(\{\}\), 1\)/, 'confirm signs a {} body call');
unlike($sw_confirm, qr/'', 1\)/, 'confirm no longer sends an empty body');

# The switch's error atom (bad_signature, ...) lives only in the answer, so
# jg_call names it on the way out - one line, deduped, never the body or a
# credential. The live switch is not available, so this pins the source shape.
my $call = action_body($jg, 'jg_call');
my $log_fail = action_body($jg, 'jg_log_failure');
like($jg, qr/sub jg_log_failure/, 'the switch client has a failure logger');
like($call, qr/&jg_log_failure\(\$method, \$path, \$http, \$decoded->\{'error'\}, \$ts, \$nonce\)/,
	'jg_call names the failed call with its method, path, http and signing facts');
like($call, qr/if \$http >= 400 \|\| \$decoded->\{'error'\}/s,
	'jg_call logs an HTTP error or a decoded error');
like($log_fail, qr/switch call failed: \$method \$path http=\$http error=\$code/,
	'the failure line carries method, path, http and the error code');
like($log_fail, qr/ref \$error eq 'HASH' \? \(\$error->\{'code'\} \/\/ ''\)/,
	'the error code is normalised from a hashref');
like($log_fail, qr/\$line \.= " ts=\$ts nonce=\$nonce" if defined \$ts && defined \$nonce/,
	'a signed call adds its timestamp and nonce, an unsigned read omits them');
like($jg, qr/our %jg_failure_logged/, 'the failure log dedupes through a package hash');
like($log_fail, qr/\$jg_failure_logged\{\$key\}\+\+/, 'only the first of an identical failure is logged');
like($log_fail, qr/&subs::log_writer\(\$line\)/, 'the switch client logs through subs::log_writer');
unlike($log_fail, qr/\$body|\$pass|\$token|\$grant|\$priv/,
	'the failure log never interpolates the body or a credential');
unlike($jg, qr/(?:log_writer|jg_log_failure|switch call failed)[^\n]*(?:\$pass|\$token|\$grant|\$priv)/,
	'the switch client never logs the pass or a credential');

# ----------------------------------------------------------------- template
my $wrapper = template_source('appointment_wrapper');
like($wrapper, qr/class="remote_access_launcher"/, 'the Connect group has a Remote access control');
like($wrapper, qr/class="remote_access_panel"/, 'the control opens a panel');
like($wrapper, qr/class="remote_access_generate"/, 'the panel has Generate code');
like($wrapper, qr/class="remote_access_code"/, 'the panel shows the code');
like($wrapper, qr/class="remote_access_copy"/, 'the panel copies the code');
like($wrapper, qr/class="remote_access_speak"/, 'the panel reads the code aloud');
like($wrapper, qr/class="remote_access_list"/, 'the panel has a Waiting list');
like($wrapper, qr/Nothing is shared until you confirm/, 'the panel says nothing is shared until Confirm');
like($wrapper, qr/subs::ui\('Remote access'\)/, 'the control label is translatable');
like($wrapper, qr/subs::ui\('Generate code'\)/, 'the generate label is translatable');

my $remote_tpl = template_source('apps/remote');
like($remote_tpl, qr/data-remote-ws="<%= \$remote_ws \|\| '' %>"/, 'the viewer page carries the confirmed ws');
like($remote_tpl, qr/data-remote-grant=/, 'the viewer page carries the grant');
like($remote_tpl, qr/data-remote-revoke=/, 'the viewer page carries the revoke id');

# --------------------------------------------------------------------- script
my $panel_js = "$root/public/js/manager/manager/13_remote_access.js";
ok(-f $panel_js, 'the panel script exists');
my $panel = read_file($panel_js);
like($panel, qr#/manager/remote_access/generate#, 'the panel posts to generate');
like($panel, qr#/manager/remote_access/pending#, 'the panel reads the waiting list');
like($panel, qr#/manager/remote_access/confirm#, 'the panel posts to confirm');
like($panel, qr/url: '\/manager\/remote'/, 'Confirm opens the existing Remote screen');
like($panel, qr/ws: r\.viewer_ws/, 'the viewer opens pre-filled with the returned socket');
like($panel, qr/grant: r\.grant/, 'the viewer opens pre-filled with the grant');
like($panel, qr/windowMaker/, 'the viewer opens as a manager window');
like($panel, qr/jawnosT/, 'the panel text goes through the translation helper');
like($panel, qr/speechSynthesis/, 'the code can be read aloud');
unlike($panel, qr/console\.log|\.pass\b/, 'the panel never logs or holds the pass');
like($panel, qr/var redeemed = !!req\.redeemed/, 'the panel reads the redemption state');
like($panel, qr/\.prop\('disabled', !redeemed\)/, 'Confirm is disabled until the code is redeemed');

my $viewer = read_file("$root/public/js/manager/remote/01_viewer_iife.js");
like($viewer, qr/function startFromPage/, 'the viewer starts itself from the pre-filled page');
like($viewer, qr/data-remote-ws/, 'the viewer reads the confirmed socket');
like($viewer, qr/data-remote-revoke/, 'the viewer reads the revoke id');

my $node = qx(command -v node 2>/dev/null);
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 2 unless $node && -x $node;
	is(system($node, '--check', $panel_js), 0, 'the panel script parses');
	is(system($node, '--check', "$root/public/js/manager/remote/01_viewer_iife.js"), 0, 'the viewer script parses');
}

# --------------------------------------------------------------------- help
require "$root/perl/help.pl";
my $topic = $help::topic{'remote'};
ok(ref $topic eq 'HASH', 'the help registry has the remote topic');
my $body = join(' ', @{ $topic->{'body'} || [] });
like($body, qr/Remote access/, 'the remote topic names the appointment panel');
like($body, qr/Waiting list/, 'the remote topic names the Waiting list');
like($body, qr/Nothing is shared until you press Confirm|Confirm joins/, 'the remote topic says nothing is shared until Confirm');

my $appt = $help::topic{'appointment_windows'};
ok(ref $appt eq 'HASH', 'the appointment windows topic exists');
my $appt_body = join(' ', @{ $appt->{'body'} || [] });
like($appt_body, qr/Remote access/, 'the appointment topic names Remote access');
like($appt_body, qr/Generate code/, 'the appointment topic names Generate code');
ok(grep { $_ eq 'Remote access' } @{ $appt->{'controls'} || [] }, 'the appointment topic lists the Remote access control');
ok(grep { $_ eq 'Generate code' } @{ $appt->{'controls'} || [] }, 'the appointment topic lists Generate code');

like($wrapper, qr/hint="<%= &subs::ui\('Remote access'\) %>"/, 'Remote access is a translated hint');
like($wrapper, qr/hint="<%= &subs::ui\('Generate code'\) %>"/, 'Generate code is a translated hint');

done_testing();
