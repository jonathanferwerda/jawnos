# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Controller/manager_health_app.pm public/js/manager/health.js public/js/manager/soft_keyboard/01_scroll_dictate.js templates/apps/health.html.ep templates/soft_keyboard.html.ep perl/help/topics_apps.pl
# covers:    The soft keyboard's microphone choice: health/dictate_mic stored
#            house-wide as auto/webview/native (an unknown or absent value is
#            auto, a legacy per-device row is the fallback), the Mood selector
#            and its save op, the keyboard page's data-dictate-mic, the JS that
#            orders the three paths, and the help prose.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";
require "$root/lib/JawnOS/Domain/Loader.pm";

# --- the value the keyboard and the window share -----------------------------
is(&subs::health_dictate_mic('auto'), 'auto', 'auto stays auto');
is(&subs::health_dictate_mic('webview'), 'webview', 'the keyboard window stays webview');
is(&subs::health_dictate_mic('native'), 'native', 'the device recorder stays native');
is(&subs::health_dictate_mic('Native'), 'native', 'the value is case-folded');
is(&subs::health_dictate_mic('bogus'), 'auto', 'an unknown value is auto');
is(&subs::health_dictate_mic(''), 'auto', 'an empty value is auto');

# --- the read: house row first, legacy per-device fallback -------------------
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'device'} // '') eq 'all') ? 'native' : '';
	};
	is(&subs::health_dictate_mic(), 'native', 'the house row is read');
}
{
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		return (($opts->{'device'} // '') eq 'all') ? '' : 'webview';
	};
	is(&subs::health_dictate_mic(), 'webview', 'a legacy per-device row is the fallback');
}
{
	local *subs::setting_grabber = sub { return '' };
	is(&subs::health_dictate_mic(), 'auto', 'an absent setting is auto');
}

ok(subs::provides('health_dictate_mic'), 'the Loader maps the microphone choice');

# --- the controller saves it house-wide --------------------------------------
my $ctl = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
like($ctl, qr/if \(\$op eq 'dictate_mic'\)/, 'the wellness route handles the microphone op');
like($ctl, qr/setting => 'dictate_mic', value => \$value, device => 'all'/, 'and saves it house-wide');
like($ctl, qr/dictate_mic => \(\$permissive \? &subs::health_dictate_mic\(\) : 'auto'\)/, 'and the window renders the stored value');

# --- the selector, the keyboard attribute and the scripts --------------------
my $tpl = read_file("$root/templates/apps/health.html.ep");
like($tpl, qr/id="health_dictate_mic"/, 'the Mood panel draws the microphone selector');
like($tpl, qr/value="auto"/, 'it offers Auto');
like($tpl, qr/value="webview"/, 'it offers the keyboard window');
like($tpl, qr/value="native"/, 'it offers the device recorder');
like($tpl, qr/Microphone for dictation/, 'and labels it in on-screen words');

my $kb = read_file("$root/templates/soft_keyboard.html.ep");
like($kb, qr/data-dictate-mic="<%= &subs::health_dictate_mic\(\) %>"/, 'the keyboard page carries the choice');

my $health_js = read_file("$root/public/js/manager/health.js");
like($health_js, qr/#health_dictate_mic/, 'the window listens to the selector');
like($health_js, qr/op: 'dictate_mic'/, 'and posts the microphone op');
like($health_js, qr/value: \$\(this\)\.val\(\) \|\| 'auto'/, 'with the chosen value');

my $dict = read_file("$root/public/js/manager/soft_keyboard/01_scroll_dictate.js");
like($dict, qr/function softKbDictateMicMode\(\)/, 'the keyboard reads the choice');
like($dict, qr/mode === 'native'/, 'and asks the device recorder first in native mode');
like($dict, qr/mode !== 'webview'/, 'and skips the bridge in webview mode');

# --- the help names it --------------------------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Microphone for dictation chooses how the keyboard hears you/,
	'the help explains the microphone choice');
like($help, qr/Microphone for dictation/, 'and names the control');

done_testing();
