# tests-for: public/js/manager/clothesline.js public/js/manager/websocket/01_message_handler.js
# covers:    the rail takes a pushed head through a settle, so a press and the
#            machines that synced the same press land as one redraw and never
#            move a pill under a finger; the direct hang is only the fallback.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $clothes = read_file("$root/public/js/manager/clothesline.js");
my $handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");

# --- the settle keeps a burst to one redraw ----------------------------------
# A step reaches every machine, and each machine that recomputed answered the
# same press: two or three heads landed seconds apart and the rail moved under
# the finger. The newest line waits for a quiet moment and for the pointer to be
# up before it is drawn.
like($clothes, qr/function clotheslineHeadApply\(clothes\) \{.*?setTimeout\(clotheslineHeadSettle, 400\)/s,
	'a pushed head waits a settle before it is drawn');
like($clothes, qr/var clotheslineHeadPending = null;.*?var clotheslineHeadDown = 0;/s,
	'the line and the pointer are held between pushes');
like($clothes, qr/if \(clotheslineHeadDown\) \{ return; \}/,
	'a pointer down keeps the line still');
like($clothes, qr/addEventListener\('pointerdown'.*?clotheslineHeadDown = 1/s,
	'and the desk watches the pointer go down');
like($clothes, qr/addEventListener\('pointerup'.*?clotheslineHeadApply\(clotheslineHeadPending\)/s,
	'the held line lands once the finger lifts');
like($clothes, qr/addEventListener\('pointercancel'.*?clotheslineHeadApply\(clotheslineHeadPending\)/s,
	'and a cancelled gesture lands it too');
like($clothes, qr/function clotheslineHeadSettle\(\).*?clotheslineHanger\(clothes\)/s,
	'the settle draws through the one hanger');

# --- the pushed line goes through the settle --------------------------------
like($handler, qr/data\['type'\] == 'clothesline'.*?typeof clotheslineHeadApply === 'function'.*?clotheslineHeadApply\(data\['clothesline'\] \|\| \[\]\)/s,
	'a pushed line goes through the settle');
like($handler, qr/else if \(typeof clotheslineHanger === 'function'\)/,
	'and the direct hang is only the fallback');

# --- both files parse --------------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	foreach my $file ( "$root/public/js/manager/clothesline.js", "$root/public/js/manager/websocket/01_message_handler.js" ) {
		my $out = `$node --check "$file" 2>&1`;
		my $status = $?;
		diag($out) if $status != 0;
		is($status, 0, 'node --check accepts ' . $file);
	}
}

done_testing();
