#!/usr/bin/perl
# tests-for: templates/configure/misc_setting_list.html.ep public/js/manager/configure/20_privacy_filter.js public/js/manager/configure.js perl/help/topics_configure.pl docs/privacy-filter.md lib/JawnOS/Domain/PrivacyFilter.pm
# covers:    Configure -> Misc -> Privacy filter edits the common outbound filter
#            switches and lists, saves them as the house JSON setting without
#            dropping its other options, and the help and reference document the
#            card, the local Ollama risk and the short CLI settings cache.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $tpl  = read_file("$root/templates/configure/misc_setting_list.html.ep");
my $js   = read_file("$root/public/js/manager/configure/20_privacy_filter.js");
my $idx  = read_file("$root/public/js/manager/configure.js");
my $help = read_file("$root/perl/help/topics_configure.pl");
my $doc  = read_file("$root/docs/privacy-filter.md");

# --- the card is on Configure -> Misc ---------------------------------------
like($tpl, qr/data-acc="misc-privacy-filter"/, 'Misc carries a Privacy filter section');
like($tpl, qr/privacy_filter_config\(&subs::setting_grabber\(\{ app => '__president', setting => 'privacy_filter', device => 'all' \}\)\)/,
	'the card reads the house privacy_filter row');
like($tpl, qr/id="privacy_filter_enabled"/, 'the card has the enabled switch');
like($tpl, qr/id="privacy_filter_mode"/, 'the card has the mode picker');
like($tpl, qr/<option value="remote"/, 'Remote providers only is offered');
like($tpl, qr/<option value="all"/, 'All models, including local is offered');
like($tpl, qr/id="privacy_filter_known_names"/, 'the card can turn known names off');
like($tpl, qr/id="privacy_filter_media_audio"/, 'the card can allow raw audio');
like($tpl, qr/id="privacy_filter_extra_terms"/, 'the card edits extra terms');
like($tpl, qr/id="privacy_filter_known_places"/, 'the card edits known places');
like($tpl, qr/id="privacy_filter_sensitive_terms"/, 'the card edits sensitive terms');
like($tpl, qr/id="privacy_filter_save"/, 'the card has a save button');
like($tpl, qr/data-config="<%= &subs::html_text\(encode_json\(\$privacy_cfg\)\) %>"/,
	'the full stored config rides in data-config so other options survive a save');
like($tpl, qr/&subs::ui\('Privacy filter'\)/, 'the card label is translatable');

# --- the JS merges and saves the whole object -------------------------------
like($js, qr/data-config/, 'the JS reads the stored config');
like($js, qr/url: '\/manager\/setting_setter'/, 'it saves through the plain setter');
like($js, qr/setting: 'privacy_filter'/, 'for the privacy_filter setting');
like($js, qr/app: '__president'/, 'on the house app');
like($js, qr/device: 'all'/, 'on the house row');
like($js, qr/cfg\.media\.audio/, 'it writes media.audio');
like($js, qr/cfg\.extra_terms/, 'it writes extra_terms');
like($js, qr/cfg\.known_places/, 'it writes known_places');
like($js, qr/cfg\.sensitive_terms/, 'it writes sensitive_terms');
like($js, qr/cfg\.known_names/, 'it writes known_names');
like($js, qr/cfg\.mode/, 'it writes mode');
like($idx, qr/\b20_privacy_filter\.js\b/, 'the split manifest names the new part');

# --- help and docs are updated in the on-screen words -----------------------
like($help, qr/Misc -> Privacy filter controls what leaves this house/,
	'the Configure help explains the Privacy filter card');
like($help, qr/Save privacy filter/, 'the help names the button');
like($help, qr/Remote providers only leaves local Ollama unfiltered/,
	'the help states the local Ollama mode and its risk');
like($doc, qr/Configure -> Misc ->\s+Privacy filter/, 'the reference names the Configure card');
like($doc, qr/daemon log and any\s+`OLLAMA_HOST` listener/, 'the reference warns about the local daemon log and LAN');
like($doc, qr/JAWNOS_PRIVACY_SETTINGS_TTL/, 'the reference documents the settings cache override');

done_testing();
