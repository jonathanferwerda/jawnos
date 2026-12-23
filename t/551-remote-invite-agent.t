# tests-for: lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm perl/junderground.pl lib/JawnOS/Manager/Part30.pm perl/hooks.pl templates/apps/remote.html.ep public/js/manager/remote/01_viewer_iife.js perl/help/topics_web.pl remote/launcher/ installer/remote/
# covers:    The customer invite: a public one-time code route the launcher
#            redeems for a switch room and pass; the launcher's Rust core; the
#            agent-only Inno installer; and the viewer's short-code card. Every
#            assertion reads source, so it runs with no House, no switch and no
#            Windows box.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root template_source js_source help_source);
use Probe;

my $root = repo_root();

sub slurp { my ($rel) = @_; return read_file("$root/$rel"); }

sub action_body {
	my ($src, $name) = @_;
	my ($body) = $src =~ /(sub \Q$name\E\b.*?)(?=\nsub [A-Za-z_]\w*\b|\z)/s;
	return $body || '';
}

# ---------------------------------------------------------------- the route
my $routes = Probe::routes($root);
my %at = map { lc($_->{'method'}) . ' ' . $_->{'path'} => $_ } @$routes;

ok(exists $at{'get /invite/:code'}, 'the public invite route exists');
is($at{'get /invite/:code'}{'action'} // '', 'action_9305', 'the invite route reaches its action');

# The route index and the action name must each be unique across every controller,
# or the later load silently wins and a route answers the wrong handler.
my %idx;
my @dup;
for my $r (@$routes) { push @dup, $r->{'line'} if $idx{ $r->{'line'} }++ }
is(scalar @dup, 0, 'no route index is used twice')
	or diag('reused: ' . join(', ', @dup));

my %seen_action;
open(my $ctrlfh, '-|', 'git', '-C', $root, 'grep', '-h', '-E', 'sub +action_[0-9]+', '--', 'lib/JawnOS/Controller')
	or die 'git grep failed';
my @acts = <$ctrlfh>;
close $ctrlfh;
for my $line (@acts) {
	next unless $line =~ /\bsub\s+(action_\d+)/;
	$seen_action{$1}++;
}
my @redef = sort grep { $seen_action{$_} > 1 } keys %seen_action;
is(scalar @redef, 0, 'no controller action is defined twice')
	or diag('redefined: ' . join(', ', @redef));

# ------------------------------------------------------------- the controller
my $controller = slurp('lib/JawnOS/Controller/manager_misc2.pm');
my $start = action_body($controller, 'action_9302');
my $invite_route = action_body($controller, 'action_9305');
my $create = action_body($controller, 'remote_invite_create');
my $redeem = action_body($controller, 'remote_invite_redeem');

like($start, qr/&remote_invite_create\(\$c/, 'Start mints an invite beside the pass');
like($start, qr/invite_code => /, 'Start returns the short code to the viewer');
like($start, qr/invite_url => /, 'Start returns the code as a URL as well');

like($invite_route, qr/&remote_invite_redeem\(\$c/, 'the public action redeems the code');
like($invite_route, qr/render\(json => /, 'the public action answers JSON');

# a high-entropy code from a CSPRNG, eight characters of upper-case and digits
like($create, qr/random_string_creator\(8, 'A-Z0-9'\)/, 'the code is eight characters of [A-Z0-9] from the CSPRNG');
like($create, qr/remote_invite'/, 'an invite is stored under its own cache context');
like($create, qr/room\s*=>/, 'the invite stores the room');
like($create, qr/pass\s*=>/, 'the invite stores the pass');

# one use, expiry, rate limit and a secret-free audit line
like($redeem, qr/db_delete\('cache',/, 'redeeming deletes the invite row');
like($redeem, qr/->rows/, 'one use acts on the affected-row count, so a race cannot double-spend');
like($redeem, qr/expires/, 'redeeming enforces the expiry');
like($redeem, qr/remote_invite_hit/, 'redeeming keeps a per-caller rate budget');
like($redeem, qr/status => 429|429/, 'a caller over the budget is told to wait');
like($redeem, qr/\[A-Z0-9\]\{8\}/, 'a malformed code is rejected before the database');
like($redeem, qr/log_writer/, 'redeeming writes an audit line');
my ($audit_line) = $redeem =~ /(log_writer\([^;]*;)/s || '';
unlike($audit_line, qr/\bpass\b|\$data->\{'pass'\}/, 'the audit line never names the pass');

# The agent's pass is a bearer URL accepted directly at the room socket and
# never spent there, so it gets its own short life, separate from the room and
# the viewer grant (two hours). An expired pass must not be redeemable.
my $whole = slurp('lib/JawnOS/Controller/manager_misc2.pm');
like($whole, qr/our \$REMOTE_PASS_TTL = 900/, 'the default pass life is fifteen minutes');
like($whole, qr/our \@REMOTE_PASS_TTL_CHOICES = \(60, 900, 1800, 2700, 3600, 4500, 5400, 6300, 7200\)/,
	'the choices run from one minute to two hours in even 15-minute steps');
like($whole, qr/our %REMOTE_PASS_TTL_OK/, 'only a listed lifetime is accepted');
like($start, qr/my \$pass_ttl = \$c->param\('pass_ttl'\)/, 'Start reads the chosen pass lifetime');
like($start, qr/my \$pass_until = time \+ \$pass_ttl/, 'the pass has the chosen expiry');
like($start, qr/\$REMOTE_PASS_TTL_OK\{\$pass_ttl \+ 0\}/,
	'an unlisted lifetime falls back to the default');
like($start, qr/jg_room_pass\(\$c, \$handle, \$room,\s*uses => 1, expires => \$pass_until/s,
	'Start mints the pass with the chosen expiry, not the two-hour room expiry');
like($start, qr/remote_invite_create\(\$c, \{.*?expires => \$pass_until/s,
	'the invite cache row stores the pass expiry');
like($create, qr/\$now - \(\$REMOTE_PASS_TTL_MAX \* 1000\)/,
	'the invite prune keeps the longest pass life');
like($create, qr/expires => \$info->\{'expires'\} \|\| \(time \+ \$REMOTE_PASS_TTL\)/,
	'the invite default expiry matches the pass life');
like($redeem, qr/\$now > \$data->\{'expires'\}/, 'an invite past the pass life is refused at redemption');

# The pass is revoked, not merely expired. The switch mints it beside a jti;
# the House keeps that jti behind a one-use row and spends the row on the agent's
# hello or on Stop.
my $jg = slurp('perl/junderground.pl');
like($jg, qr/sub jg_room_revoke/, 'the House has a signed pass-revoke helper');
like($jg, qr{/v1/rooms/\$h/\$r/revoke}, 'it calls the switch revoke route');
like($jg, qr/\\A\[A-Za-z0-9_-\]\{8,128\}\\z/, 'it refuses a malformed pass id');
like($start, qr/my \$pass_jti = \$pass->\{'jti'\}/, 'Start keeps the switch jti of the pass');
like($start, qr/context => 'remote_revoke'/, 'Start stores a one-use revoke row');
like($start, qr/revoke_id => \$revoke_id/, 'Start hands the viewer a revoke id');
like($whole, qr/sub action_9306/, 'the revoke route has its action');
like($whole, qr/context => 'remote_revoke'/, 'the action reads the same row');
like($whole, qr/jg_room_revoke/, 'the action calls the switch');
like($whole, qr/db_delete\('cache', \{ uuid => \$row/, 'the row is spent before the call');
my $remote_viewer = slurp('public/js/manager/remote/01_viewer_iife.js');
like($remote_viewer, qr/function revokePass/, 'the viewer spends the revoke id once');
like($remote_viewer, qr/sendBeacon\('\/manager\/remote\/revoke'/, 'a pagehide uses a beacon');
like($remote_viewer, qr/R\.live = true;[\s\S]{0,400}revokePass\(\)/, 'the agent hello revokes the pass');


# ------------------------------------------------------------- the two gates
my $public = slurp('lib/JawnOS/AuthPolicy.pm');
like($public, qr{\^/invite\(\?:/\|\$\)}, 'the app gate exempts /invite in the shared table');

my $hooks = slurp('perl/hooks.pl');
like($public, qr{\^/invite\(\?:/\|\$\)}, 'the login gate steps aside for /invite');
like($hooks, qr{\$path !~ m\{\^/invite\(\?:/\|\$\)\} &&}, 'the locker gate lets an invite through too');

# ----------------------------------------------------------------- the viewer
my $template = template_source('apps/remote');
like($template, qr/id="remote_invite_code"/, 'the card shows the short invite code');
like($template, qr/id="remote_copy_invite"/, 'the card has a Copy code button');
like($template, qr/id="remote_speak_invite"/, 'the card has a Read aloud button');
like($template, qr/subs::ui\('Copy code'\)/, 'the new labels go through the translation helper');

my $js = slurp('public/js/manager/remote/01_viewer_iife.js');
like($js, qr/function speakInvite/, 'the viewer can spell the code aloud');
like($js, qr/remote_invite_code/, 'the viewer reads and copies the invite code');
like($js, qr/invite_code\]?\s*=\s*r\.invite_code|r\.invite_code/, 'showPass takes the code from the start reply');
like($js, qr/copyField\('remote_invite_code'\)/, 'the Copy code button copies the code');
like($js, qr/speechSynthesis/, 'speaking is best-effort through the browser');

# The launcher asks for two things - the House address and the code - and never
# for the switch room URL or the pass. The card must therefore name the address
# the customer types, and it must be one the customer can reach: the House's
# crest origin, not the loopback address the desktop shell opens the page at.
like($whole, qr/sub remote_house_origin/, 'the House derives the customer address in one place');
like($whole, qr/&subs::crest_origin\(\)/, 'the customer address prefers the crest origin');
like($start, qr/my \$house_origin = &remote_house_origin\(\$c\)/, 'Start asks for the House address');
like($start, qr/house_address => \$house_origin/, 'Start returns the address to the viewer');
like($start, qr/origin => \$house_origin/, 'Start hands the same origin to the invite');
like($create, qr/\$info->\{'origin'\}/, 'the invite URL uses that origin, not the request base');
like($template, qr/id="remote_house_address"/, 'the card shows the address to give the customer');
like($template, qr/id="remote_copy_house"/, 'the address has a Copy address button');
like($template, qr/subs::ui\('Give the customer this address'\)/, 'the address label is translatable');
like($js, qr/r\.house_address/, 'the viewer takes the address from the start reply');
like($js, qr/copyField\('remote_house_address'\)/, 'the Copy address button copies the address');

# the viewer script still parses, when node is available
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && -x $node;
	my $rc = system($node, '--check', "$root/public/js/manager/remote/01_viewer_iife.js");
	is($rc, 0, 'the viewer IIFE parses');
}

# ------------------------------------------------------------------- the help
my $help = help_source();
like($help, qr/\$topic\{'remote'\}/, 'the remote topic still lives in a help part');
like($help, qr/invite code/, 'the help topic describes the invite code');

# --------------------------------------------------------------- the launcher
my $launcher_dir = "$root/remote/launcher";
ok(-f "$launcher_dir/Cargo.toml", 'the launcher is a cargo crate');
my $cargo = -f "$launcher_dir/Cargo.toml" ? read_file("$launcher_dir/Cargo.toml") : '';
like($cargo, qr/name\s*=\s*"jawnos-remote-launcher"/, 'the launcher crate is named for its binary');
like($cargo, qr/native-tls/, 'the launcher fetches over the platform TLS stack');
unlike($cargo, qr/reqwest|ureq/, 'the launcher keeps a small dependency set');

my $lib = -f "$launcher_dir/src/lib.rs" ? read_file("$launcher_dir/src/lib.rs") : '';
like($lib, qr/fn validate_code/, 'the code is validated in a pure function');
like($lib, qr/fn build_invite_url/, 'the invite URL is built in a pure function');
like($lib, qr/fn parse_invite/, 'the invite reply is parsed in a pure function');
like($lib, qr/fn agent_args/, 'the agent command line is built in a pure function');
like($lib, qr/strip_prefix\("http:\/\/"\)/, 'a plain http:// house is recognised');
like($lib, qr/https/, 'the URL builder upgrades to https');
like($lib, qr/#\[cfg\(test\)\]/, 'the launcher core carries its own unit tests');

my $http = -f "$launcher_dir/src/http.rs" ? read_file("$launcher_dir/src/http.rs") : '';
like($http, qr/TlsConnector/, 'the fetch uses native-tls');
like($http, qr/fn parse_response/, 'the response parser is pure and testable');
like($http, qr/#\[cfg\(test\)\]/, 'the http module carries unit tests for the parser');

my $main = -f "$launcher_dir/src/main.rs" ? read_file("$launcher_dir/src/main.rs") : '';
like($main, qr/agent_args\(&invite\)/, 'the launcher builds the agent command line from the invite');
like($main, qr/--room|agent_args/, 'the agent is started with the room');
like($main, qr/Command::new\(&agent\)/, 'the launcher spawns the agent program');
	unlike($main, qr/(?:print|println|eprintln)!\([^;]*invite\.pass/, 'the launcher never prints the pass');

# --------------------------------------------------------------- the installer
my $iss = "$root/installer/remote/agent.iss";
ok(-f $iss, 'the agent-only installer script exists');
my $issrc = -f $iss ? read_file($iss) : '';
like($issrc, qr/AppName=JawnOS Remote Agent/, 'the installer names the agent');
like($issrc, qr/Source: "\{#AgentPayloadDir\}\\remote-agent\.exe"/, 'it installs the agent');
like($issrc, qr/Source: "\{#AgentPayloadDir\}\\jawnos-remote-launcher\.exe"/, 'it installs the launcher');
unlike($issrc, qr/runtime\\perl|JawnOS-\{#AppVersion\}|perl\.exe/, 'it never bundles the JawnOS tree');
	like($issrc, qr{name=""JawnOS Remote Agent"" dir=in action=allow.{0,120}protocol=udp}s, 'it adds the inbound UDP rule named JawnOS Remote Agent');
like($issrc, qr/\[Icons\][\s\S]*Filename: "\{app\}\\jawnos-remote-launcher\.exe"/, 'it adds a Start-menu shortcut to the launcher');
like($issrc, qr/\[UninstallRun\][\s\S]*delete rule name=""JawnOS Remote Agent""/, 'uninstall removes the firewall rule');
like($issrc, qr/\[UninstallDelete\]/, 'uninstall removes the files');
like($issrc, qr/SignTool=jawnos/, 'the setup is signed when a certificate is supplied');
like($issrc, qr/SignedUninstaller=yes/, 'the uninstaller is signed too');

my $build = "$root/installer/remote/build.ps1";
ok(-f $build, 'the installer build script exists');
my $buildsrc = -f $build ? read_file($build) : '';
like($buildsrc, qr/iscc/, 'the build runs Inno Setup');
like($buildsrc, qr/signtool sign/, 'the build signs with signtool');
like($buildsrc, qr/timestamp/i, 'signing is timestamped');
like($buildsrc, qr/CertThumbprint/, 'signing takes a certificate thumbprint (store or test cert)');
like($buildsrc, qr/remote-agent\.exe/, 'the build stages the agent');
like($buildsrc, qr/jawnos-remote-launcher\.exe/, 'the build stages the launcher');
like($buildsrc, qr/if \(-not \$AgentExe\)/, 'the build builds the agent when -AgentExe is omitted');
like($buildsrc, qr/remoteDir 'agent'[\s\S]*?cargo build --release/, 'running cargo in remote\\agent');
like($buildsrc, qr/remote-agent\.exe/, 'and locating the built agent executable');
like($buildsrc, qr/JawnOS Test Signing/i, 'the build documents the test certificate');
	unlike($buildsrc, qr/Copy-Item[^\n]*-Recurse/, 'the build stages two files, never a tree');
	unlike($buildsrc, qr/Copy-Item[^\n]*\bperl\.exe\b/, 'the build never stages the JawnOS runtime');

# -------------------------------------------------------------------- the doc
my $doc = "$root/docs/remote-agent-installer.md";
ok(-f $doc, 'the installer/invite runbook exists');
my $docsrc = -f $doc ? read_file($doc) : '';
like($docsrc, qr#/invite/<code>#, 'the doc describes the invite route');
like($docsrc, qr/CA step|CA-issued|Trusted Signing|SignPath/i, 'the doc names the real-trust (CA) step');
like($docsrc, qr/JawnOS Remote Agent/, 'the doc names the firewall rule');

done_testing();
