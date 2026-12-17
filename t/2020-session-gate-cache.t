# tests-for: lib/JawnOS/Manager/Part33.pm lib/JawnOS/Domain/Resolve.pm
# covers:    a live session's positive gate answer is held in its worker for at
#            most five seconds, so an idle tab stops paying a roster and
#            padlock read on every request; the bound is named and tested, and
#            only an admitted answer is ever stored.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

# ---- the freshness bound ---------------------------------------------------
my $resolve = read_file("$root/lib/JawnOS/Domain/Resolve.pm");
my ($fresh_body) = $resolve =~ /(sub session_gate_memo_fresh\s*\{.*?\n\})/s;
ok($fresh_body, 'Resolve.pm defines session_gate_memo_fresh') or BAIL_OUT('cannot pin the memo helper');
{
	no warnings 'redefine';
	eval $fresh_body;
	is($@, '', 'the memo helper compiles') or diag($@);
}

SKIP: {
	skip 'session_gate_memo_fresh did not compile', 7 unless defined &main::session_gate_memo_fresh;

	ok(!main::session_gate_memo_fresh(undef, 10_000), 'no memo is not fresh');
	ok(!main::session_gate_memo_fresh({}, 10_000), 'a memo without a stamp is not fresh');
	ok(main::session_gate_memo_fresh({ at => 10_000 }, 10_000), 'a memo just made is fresh');
	ok(main::session_gate_memo_fresh({ at => 10_000 }, 15_000), 'and stays fresh through five seconds');
	ok(!main::session_gate_memo_fresh({ at => 10_000 }, 15_001), 'past five seconds it is stale');
	ok(!main::session_gate_memo_fresh({ at => 10_000 }, 9_000), 'a clock stepped backwards is stale');
	ok(main::session_gate_memo_fresh({ at => 10_000 }, 15_000, 5_000), 'the caller may name the span');
}

# ---- the gate consults it before the roster read ---------------------------
my $part33 = read_file("$root/lib/JawnOS/Manager/Part33.pm");
like($part33, qr/our %session_gate_fast_memo;/, 'Part33 keeps the memo per worker');
like($part33, qr/my \$gate_memo_key = join "\\x1f"/, 'the memo key is built from the trust');
like($part33, qr/\$person_uuid, \$device_uuid,/, 'which names the person and the device');
like($part33, qr/ticket_uuid/, 'and the ticket');
like($part33, qr/suds_id/, 'and the vault');
like($part33, qr/\$gate_fresh && &subs::session_gate_memo_fresh\(\$session_gate_fast_memo\{\$gate_memo_key\}, \$server_time, 5000\)/,
	'the memo is asked for a five-second answer');
like($part33, qr/\$gate_fresh = \(\$authentication eq 'approved' && \$c->session\('server_time'\) > \$server_time - 5100\)/,
	'only a live approved session may use it');
like($part33, qr/%session_gate_fast_memo = \(\) if keys\(%session_gate_fast_memo\) > 256/,
	'the memo is bounded');
like($part33, qr/if \(\$authentication eq 'approved' && !\$locked_now\) \{\s*\n\s*%session_gate_fast_memo = \(\) if keys\(%session_gate_fast_memo\) > 256;\s*\n\s*\$session_gate_fast_memo\{\$gate_memo_key\} = \{ at => \$server_time \};/,
	'only an approved, unlocked request stores the answer');

# The memo check must come before the roster/padlock read, or it saves nothing.
my $memo_at = index($part33, 'session_gate_memo_fresh');
my $read_at = index($part33, 'session_principal_active');
ok($memo_at >= 0 && $read_at > $memo_at, 'the memo is consulted before the principal read');

# A memo hit still keeps the session alive and slides its warranty, or a tab
# that only sends cheap requests would lapse at its fixed deadline.
my ($memo_block) = $part33 =~ /(if \(\$gate_fresh && &subs::session_gate_memo_fresh.*?\n\t\})/s;
ok($memo_block, 'the memo hit path is readable');
like($memo_block, qr/\$c->session\('server_time' => \$server_time\)/, 'a memo hit refreshes the session clock');
like($memo_block, qr/session_warranty_slide/, 'and slides the warranty');
like($memo_block, qr/return \$authentication;/, 'then admits the request');

done_testing();
