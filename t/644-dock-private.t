# tests-for: lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Controller/manager_misc7.pm public/js/manager/manager/04_search.js public/js/manager/search.js public/js/universal/03_unlock_requests_media_locks.js perl/help/topics_features.pl
# covers: the dock's own app index follows the same private grant as the Search
#         window: a revealed app returns, the version notices the grant change,
#         and the grant write drops the visibility memo.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part21 = read_file("$root/lib/JawnOS/Manager/Part21.pm");
my $part27 = read_file("$root/lib/JawnOS/Manager/Part27.pm");
my $misc7  = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my $dock   = read_file("$root/public/js/manager/manager/04_search.js");
my $js     = read_file("$root/public/js/manager/search.js");
my $uni    = read_file("$root/public/js/universal/03_unlock_requests_media_locks.js");
my $help   = read_file("$root/perl/help/topics_features.pl");

# --- the index version notices the grant -----------------------------------
like($part21, qr/sub search_index_signature\(\$device = undef\)/, 'the index version is told the screen');
like($part21, qr/private_revealed\(\$device\)/, 'and includes the private grant');

# --- the dock index admits a revealed app ----------------------------------
like($misc7, qr/my \$unlock_device = eval \{ &media_unlock_device\(\$c\) \}/, 'the index reads the screen');
like($misc7, qr/search_index_signature\(\$unlock_device\)/, 'and versions by it');
like($misc7, qr/help_app_visible\(\$app, \$unlock_device\)/, 'and admits a revealed app');
like($misc7, qr/help_app_visible\(\$row->\{'app'\}, \$unlock_device\)/, 'the keyup search follows too');

# --- a grant change drops the visibility memo ------------------------------
like($part27, qr/visibility_cache_clear/, 'the grant write clears the memo');

# --- the client names the screen and refreshes both surfaces ---------------
like($dock, qr/function dockDeviceUuid\(\)/, 'the dock reads the device id');
like($dock, qr/device_uuid: dockDeviceUuid\(\)/, 'and sends it on the index reads');
like($uni, qr/jawnosSearchRefresh\(\)/, 'the padlock refresh redraws the dock index');
like($uni, qr/jawnosSearchWindowRefresh/, 'and the Search window');
like($js, qr/window\.jawnosSearchWindowRefresh/, 'the window hook has its own name');
like($help, qr/dock\\'s own search follows the same grant/, 'the help topic says the dock follows');

done_testing();
