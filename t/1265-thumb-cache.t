# tests-for: lib/JawnOS/Manager/Part03.pm lib/JawnOS/Manager/Part04.pm
# covers:    A thumbnail is cached under a name the file itself gives it, so a
#            request that names only the path (no appointment row, no stamp)
#            finds the stored thumb instead of decrypting the photo, drawing a
#            thumb and shredding the plaintext again on every redraw.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

require "$FindBin::Bin/../lib/JawnOS/Manager/Part03.pm";

ok(Manager->can('thumb_cache_path'), 'the cache name comes from a Manager helper');

is(Manager::thumb_cache_path('/home/jawn/Pictures/customs/A1b2C3d4.jpg.enc'),
	'/home/jawn/Pictures/customs/.thumbs/A1b2C3d4.jpg.png.enc',
	'an image thumb sits in .thumbs beside its file, named after it');

is(Manager::thumb_cache_path('/home/jawn/Videos/logo/zz99.webm.enc'),
	'/home/jawn/Videos/logo/.thumbs/zz99.webm.png.enc',
	'the same name rule covers a sealed video');

is(Manager::thumb_cache_path('/a/b/c.png.enc'), '/a/b/.thumbs/c.png.png.enc',
	'the extension is kept, so two files that share a stem cannot collide');

is(Manager::thumb_cache_path('/a/b/c.png'), undef, 'an unsealed path has no sealed cache');
is(Manager::thumb_cache_path('/a/b/.hidden.enc'), undef, 'a dot file is not keyed');
is(Manager::thumb_cache_path('plain.jpg.enc'), undef, 'a path with no folder is refused');
is(Manager::thumb_cache_path(''), undef, 'an empty path is refused');
is(Manager::thumb_cache_path(undef), undef, 'an undefined path is refused');
is(Manager::thumb_cache_path('/home/jawn/Pictures/customs/.thumbs/R4nd0m.png.enc'), undef,
	'a thumb never gets a cache of its own');

# The name is stable: two requests for the same file must agree, or the write
# lands somewhere the next read never looks.
is(Manager::thumb_cache_path('/p/app/x.jpg.enc'), Manager::thumb_cache_path('/p/app/x.jpg.enc'),
	'the same file always maps to the same cache name');

done_testing();
