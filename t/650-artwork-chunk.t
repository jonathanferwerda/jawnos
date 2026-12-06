# tests-for: public/js/manager/artwork.js
# covers: the artwork batch keeps a screenful, hands the pictures to the renderer a few at a time, and releases the next batch only after the delivery

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $art  = read_file("$root/public/js/manager/artwork.js");

like($art, qr/var BATCH_MAX = 24;/, 'a batch stays a screenful');
like($art, qr/var DELIVER_CHUNK = 6;/, 'the pictures are handed over in small turns');
like($art, qr/setTimeout\(deliver, 16\);/, 'one animation frame at a time');
like($art, qr/var release = function \(\)/, 'the next batch is released by the delivery');
like($art, qr/timeout: 30000/, 'a batch that never answers releases');
unlike($art, qr/complete: function \(\) \{\s*batched = false;/, 'a new batch is not released mid-delivery');
like($art, qr/Release the direct slot before waiting/, 'a placeholder retry releases its direct slot');
like($art, qr/item\.url = url;\s*\n\s*queueDirect\(item\);/, 'and re-queues the card with the retry address');
unlike($art, qr/if \(!done && img\.isConnected\) \{ img\.src = url; \}/, 'it no longer holds a slot through the wait');

done_testing();
