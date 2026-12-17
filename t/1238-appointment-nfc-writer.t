# tests-for: templates/configure/appointment_list.html.ep public/js/manager/configure/05_database_records.js public/js/manager/manager/02_web_nfc.js lib/JawnOS/Controller/manager_misc4.pm lib/JawnOS/Routes/manager_misc4.pm
# covers:    the appointment-list NFC writer stays wired: the tag card offers
#           the write button, the click reaches nfcWriter, the Web NFC bridge
#           posts /manager/nfc/write with the row identity, and the route
#           stamps the write and returns the 12-character prefix the tag holds.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $tmpl = read_file("$FindBin::Bin/../templates/configure/appointment_list.html.ep");
like($tmpl, qr/class="nfc_btn nfc_appt_writer"/, 'the tag card has a writer button');
like($tmpl, qr/class="nfc_setting"/, 'and the per-tag control');
like($tmpl, qr/class="nfc_write_status"/, 'and a status line');

my $web = read_file("$FindBin::Bin/../public/js/manager/manager/02_web_nfc.js");
like($web, qr{url: '/manager/nfc/write'}, 'the bridge stamps the write on the server');
like($web, qr/uuid: msg\.uuid, app: msg\.app, type: msg\.type/, 'with the row identity');

my $bind = read_file("$FindBin::Bin/../public/js/manager/configure/05_database_records.js");
like($bind, qr/\$\(document\)\.on\('click', '\.nfc_appt_writer'.*?nfcWriter\(msg,a\)/s,
	'the click reaches nfcWriter');

my $routes = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_misc4.pm");
like($routes, qr{/manager/nfc/write}, 'the write route is registered');

my $ctl = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_misc4.pm");
like($ctl, qr/\$n->\{'written'\} = &subs::rightNow\(\)/, 'the route stamps the write');
like($ctl, qr/substr\(\$n->\{'uuid'\}, 0, 12\)/, 'and returns the 12-character tag prefix');

done_testing();
