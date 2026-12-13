# tests-for: lib/JawnOS/Domain/Key.pm lib/JawnOS/Controller/manager_misc5.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Controller/manager_configure3.pm lib/JawnOS/Manager/Part32.pm lib/JawnOS/Manager/Part05.pm
# covers:    Every change to a picture's record must move its server_time, or a
#            peer's pull can skip the edit as an old row. Uploads and camera
#            captures rely on db_update's automatic stamp; the palette save and
#            copy, file information, the image function, deletion and the
#            appointment writer name it explicitly.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

my $key = read_file("$root/lib/JawnOS/Domain/Key.pm");
like($key, qr/\$data->\{'server_time'\} = &subs::rightNow\(\) unless \$data->\{'server_time'\};/,
	'db_update stamps a row that names no server_time, so uploads and captures move');

my $palette = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my $palette_stamps = () = $palette =~ /server_time => &subs::rightNow\(\)/g;
ok($palette_stamps >= 2, 'the palette save and copy both stamp the row');

my $info = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
like($info, qr/db_update\('appointments', \{ server_time => &subs::rightNow\(\)/,
	'file information stamps the row');

my $functions = read_file("$root/lib/JawnOS/Controller/manager_configure3.pm");
like($functions, qr/\$appt->\{'server_time'\} = &subs::rightNow\(\);/,
	'the image function stamps the row');

my $delete = read_file("$root/lib/JawnOS/Manager/Part32.pm");
like($delete, qr/db_update\('appointments', \{ server_time => &subs::rightNow\(\), file => \$jfiles \}/,
	'deleting a file stamps the row');

my $upload = read_file("$root/lib/JawnOS/Controller/manager_misc5.pm");
like($upload, qr/db_update\('appointments', \{/,
	'the upload route writes through db_update');

my $capture = read_file("$root/lib/JawnOS/Controller/manager_misc.pm");
like($capture, qr/server_time => &subs::rightNow\(\)/,
	'a camera capture names the row stamp');

my $writer = read_file("$root/lib/JawnOS/Manager/Part05.pm");
like($writer, qr/\$app->\{'server_time'\} = \$app->\{'server_time'\} \|\| \$c->param\('server_time'\) \|\| &subs::rightNow\(\);/,
	'the appointment writer stamps a row it creates');

done_testing();
