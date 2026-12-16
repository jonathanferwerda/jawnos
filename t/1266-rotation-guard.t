# tests-for: lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Folders.pm
# covers:    A key pulled from a peer is only a rotation when it differs from the
#            key this machine already names - a locked vault is unreadable, not
#            stale, and re-sealing every file to discover that is pure wear. A
#            sliced walk resumes at the cursor it recorded instead of starting
#            over, and the last slice finalizes even when it ran out of time.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

# ---- guard 1: a pull is not a rotation --------------------------------------
is(&subs::vault_pull_rekey_needed(undef, 'k', 1, 1), 0,
	'a locked vault that pulls the key the canary already names needs no re-seal');
is(&subs::vault_pull_rekey_needed('k', 'k', 1, 1), 0,
	'the same key twice needs no re-seal');
is(&subs::vault_pull_rekey_needed('old', 'new', 1, 1), 1,
	'a different key this machine could read is a real catch-up');
is(&subs::vault_pull_rekey_needed(undef, 'new', 0, 1), 1,
	'a key the canary does not name is a rotation');
is(&subs::vault_pull_rekey_needed(undef, 'new', 1, 0), 1,
	'no vault row at all may still hold content under a lost key');
is(&subs::vault_pull_rekey_needed('k', undef, 1, 1), 0,
	'no pulled key means there is nothing to adopt');
is(&subs::vault_pull_rekey_needed('k', '', 1, 1), 0,
	'an empty pulled key is not a key');

# ---- guard 2a: a resumed walk starts where it stopped ------------------------
is(&subs::rotation_resume_cursor({ phase => 'files', cursor => '/x/y', at => 200 }, 100), '/x/y',
	'a files-phase cursor is resumed');
is(&subs::rotation_resume_cursor({ phase => 'sweeping', cursor => '/x/y', at => 200 }, 100), '',
	'a sweeping phase has no file cursor to resume');
is(&subs::rotation_resume_cursor({ phase => 'files', at => 200 }, 100), '',
	'no cursor, no resume');
is(&subs::rotation_resume_cursor({ phase => 'files', cursor => '/x/y', at => 50 }, 100), '',
	'a cursor older than this rotation belongs to the previous one');
is(&subs::rotation_resume_cursor({ phase => 'files', cursor => '/x/y' }, 100), '/x/y',
	'a cursor with no stamp is still this walk when the marker has one');
is(&subs::rotation_resume_cursor(undef, 100), '', 'no progress row, no resume');
is(&subs::rotation_resume_cursor({ phase => 'files', cursor => '/x/y', at => 200 }, 0), '/x/y',
	'a marker with no start stamp resumes');

# ---- guard 2b: the last slice is the end ------------------------------------
ok(&subs::rotation_walk_finished(1, 0, 0, 0, 0),
	'the last slice finalizes when no follow-up was queued');
ok(!&subs::rotation_walk_finished(1, 1, 0, 0, 0),
	'a queued follow-up is not the end');
ok(!&subs::rotation_walk_finished(1, 0, 1, 0, 0),
	'a cancelled walk keeps its marker for a later resume');
ok(!&subs::rotation_walk_finished(1, 0, 0, 1, 0),
	'the controller loop finalizes after its push, not here');
ok(!&subs::rotation_walk_finished(1, 0, 0, 0, 1),
	'a running key job holds the marker');
ok(!&subs::rotation_walk_finished(0, 0, 0, 0, 0),
	'a walk with no rotation tag never finalizes');


# ---- guard 3: a marker the sync handed back is not work ---------------------
ok(&subs::rotation_marker_stale({ before => 100 }, { at => 200 }),
	'a marker older than the last completed rotation is stale');
ok(!&subs::rotation_marker_stale({ before => 300 }, { at => 200 }),
	'a marker newer than the last completion is live work');
ok(!&subs::rotation_marker_stale({ before => 200 }, { at => 200 }),
	'a marker stamped with the completion is not older than it');
ok(!&subs::rotation_marker_stale({}, { at => 200 }),
	'a marker with no start stamp is not judged stale');
ok(!&subs::rotation_marker_stale({ before => 100 }, {}),
	'no completed record, nothing to compare against');
ok(!&subs::rotation_marker_stale(undef, { at => 200 }), 'no marker at all');
is(&subs::rotation_last_read(), undef, 'a house with no completed rotation reads none');

done_testing();
