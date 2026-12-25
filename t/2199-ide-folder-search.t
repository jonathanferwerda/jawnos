# tests-for: lib/JawnOS/Manager/Part24.pm
# covers:    the IDE folder selector's search - the tree walk includes folders,
#           so the content read in ide_opener must read only regular files and
#           survive an unreadable file instead of dying with 'Is a directory'
#           and answering 500 on /manager/ide/folder_selector.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

my $part24 = read_file("$root/lib/JawnOS/Manager/Part24.pm");
my ($opener) = $part24 =~ /sub\s+ide_opener\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
ok(length($opener // ''), 'found ide_opener');

like($opener, qr/if \(-f \$fi\) \{\s*\$contents = eval \{ read_file\(\$fi\) \} \/\/ '';/,
	'the search reads only regular files, guarded against a read error');
unlike($opener, qr/if \(-e \$fi\) \{\s*\$contents = read_file\(\$fi\);/,
	'the search no longer calls read_file on an existing directory');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
like($controller, qr/search => \$search/, 'the folder selector route forwards the search to ide_opener');

done_testing();
