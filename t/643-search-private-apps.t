# tests-for: lib/JawnOS/Manager/Part21.pm lib/JawnOS/Controller/manager_misc7.pm public/js/manager/search.js perl/help/topics_features.pl
# covers: the Search Apps tab names a private app again after the screen's
#         private Unlock is live, and not before; the client names the screen
#         on the house reads so the same grant answers.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part   = read_file("$root/lib/JawnOS/Manager/Part21.pm");
my $action = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my $js     = read_file("$root/public/js/manager/search.js");
my $help   = read_file("$root/perl/help/topics_features.pl");

# --- the matcher re-admits a revealed private app --------------------------
like($part, qr/sub search_app_matches\(\$search, \$device = undef\)/, 'the matcher is told the screen');
like($part, qr/help_app_visible\(\$app, \$device\)/, 'it asks the visibility rule about a hidden app');
like($part, qr/help_app_hidden\(\$app\)/, 'the hidden rule is still the first gate');
like($action, qr/search_app_matches\(\$c->param\('search'\), &media_unlock_device\(\$c\)\)/, 'the Apps route passes the screen');

# --- the client names the screen -------------------------------------------
like($js, qr/function deviceUuid\(\)/, 'the window reads the device id');
like($js, qr/device_uuid: deviceUuid\(\)/, 'and sends it with the house reads');
like($js, qr/function recommend\(q\)[\s\S]*?device_uuid: device[\s\S]*?device_uuid: device/,
	'the recommendation reads name the screen too');
like($help, qr/until the records section\\'s Unlock has revealed it/, 'the help topic says when the app returns');

done_testing();
