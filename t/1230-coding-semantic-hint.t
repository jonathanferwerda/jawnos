# tests-for: lib/JawnOS/Domain/Coding.pm
# covers:    when the automatic code-index hint is worth its prompt tokens. A
#            vague first ask gets the hint; a task that already names a path or
#            a symbol does not need it, and a follow-up already has the thread.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Coding;

ok(subs::coding_semantic_hint_wanted('show the companion menu', 0),
	'a vague first ask wants the hint');

ok(!subs::coding_semantic_hint_wanted('fix lib/JawnOS/Companion.pm', 0),
	'a repo path suppresses the hint');
ok(!subs::coding_semantic_hint_wanted('update t/1229-code-index.t', 0),
	'a test path suppresses the hint');
ok(!subs::coding_semantic_hint_wanted('edit Coding.pm', 0),
	'a bare file name with a source extension suppresses the hint');

ok(!subs::coding_semantic_hint_wanted('public/js/x.js', 0),
	'a JS path suppresses the hint');
ok(!subs::coding_semantic_hint_wanted('fix coding_run_job', 0),
	'a snake_case symbol suppresses the hint');
ok(subs::coding_semantic_hint_wanted('fix the on/off toggle', 0),
	'a bare on/off is prose, not a path, so it still wants the hint');

ok(!subs::coding_semantic_hint_wanted('thejawnCompanionMenuShow is broken', 0),
	'a camelCase identifier suppresses the hint');
ok(!subs::coding_semantic_hint_wanted('code_index_enabled should default off', 0),
	'a snake_case identifier suppresses the hint');

ok(!subs::coding_semantic_hint_wanted('show the companion menu', 3),
	'a follow-up already has the thread and skips the hint');
ok(subs::coding_semantic_hint_wanted('show the companion menu', 0),
	'the same ask on a first turn still wants it');

done_testing();
