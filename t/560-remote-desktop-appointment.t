# tests-for: lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Manager/Part14.pm templates/apps/remote.html.ep public/js/manager/remote/01_viewer_iife.js public/js/manager/manager/13_remote_access.js perl/help/topics_web.pl perl/help/topics_features.pl
# covers:    A live remote-desktop session is a regular start/stop appointment
#            with subtype desktop on the app whose Connect group opened the
#            viewer (Remote screen when the page was opened directly). It starts
#            on the agent's hello, closes on Stop or a lost transport, and keeps
#            the whole regular appointment logic.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root js_source template_source help_source);

my $root = repo_root();

sub source_body {
	my ($src, $name) = @_;
	my ($body) = $src =~ /(sub \Q$name\E\b.*?)(?=\nsub [A-Za-z_]\w*\b|\z)/s;
	return $body || '';
}

# --------------------------------------------------------------- controller
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc2.pm");
my $page = source_body($controller, 'action_9301');

like($page, qr/param\('appt_app'\)/, 'the viewer page reads the appointment app from its query');
like($page, qr/&subs::unformat_name\(\$c->param\('appt_app'\)/, 'the app is normalised like any press');
like($page, qr/remote_appt_app = 'remote' unless length \$remote_appt_app/, 'a page opened directly records under Remote screen');
like($page, qr/remote_appt_app => \$remote_appt_app/, 'the app is handed to the template');

# ---------------------------------------------------------------- template
my $template = template_source('apps/remote');
like($template, qr/data-remote-appt="<%= \$remote_appt_app \|\| 'remote' %>"/,
	'the viewer page carries the appointment app');

# -------------------------------------------------------------------- panel
my $access = read_file("$root/public/js/manager/manager/13_remote_access.js");
like($access, qr/appt_app: r\.app \|\| control\.attr\('app'\)/,
	'Confirm tells the viewer which appointment opened it');

# ------------------------------------------------------------------- viewer
my $js = js_source('public/js/manager/remote.js');
like($js, qr/apptApp: 'remote'/, 'the viewer remembers the app it records on');
like($js, qr/data-remote-appt/, 'and reads it from the page');
like($js, qr/type: 'start', subtype: 'desktop'/, 'a live session starts a regular start row with subtype desktop');
like($js, qr/type: 'stop', uuid: uuid/, 'the same row is closed by name, so the regular stop logic runs');
like($js, qr/startDeskAppointment\(\);/, 'the session starts on the agent hello');
like($js, qr/stopDeskAppointment\(notify === true\)/, 'a teardown closes it, using a beacon when the page is leaving');
like($js, qr/sendBeacon\('\/manager\/reset'/, 'the unload path uses a beacon');
like($js, qr/stopDeskAppointment\(true\)/, 'the pagehide path closes it');
like($js, qr/stopDeskAppointment\(\);/, 'a transport close or an agent leave closes it');

# ------------------------------------------------------------------- server
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
like($part14, qr/param\('subtype'\)/, 'a press may name its subtype');
like($part14, qr/my \$subtype = \(\(\$c->param\('subtype'\) \/\/ ''\) eq 'desktop'\)/,
	'only the desktop subtype this build writes is accepted');
like($part14, qr/subtype => \(length \$subtype \? \$subtype : undef\)/, 'the regular start row carries it');
like($part14, qr/!length \$subtype/, 'a desktop start is not deduped against an unrelated open start');
like($part14, qr/if \(\$type eq 'start' \|\| \$type eq 'record'\) \{/, 'the regular start branch still writes the row');
like($part14, qr/elsif \(\$type eq 'stop'\) \{/, 'and the regular stop branch closes it');

# --------------------------------------------------------------------- help
my $help = help_source();
like($help, qr/subtype desktop/, 'the remote help says a live session is a desktop-subtype start');

done_testing();
