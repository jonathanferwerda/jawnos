# tests-for: lib/JawnOS/Manager/Part14.pm lib/JawnOS/Domain/Web.pm
# covers:    a resumed session's children are reopened completely, not left as type=start with stop_seen set; a resume only considers sessions that had started by the press; a session resumed after its parent ended detaches, so the parent's stop cannot close it again

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

# A resume reopens the session a stop closed. The parent is reopened with
# stop_seen and stop_timestamp cleared; its model/option children must be too.
# Flipping only type to 'start' left a child reading as running (type=start) yet
# closed (stop_seen=yes, old stop_timestamp), which is the half-reopened state
# Renew produced on BzTWNDws's radio/cbc_radio/programming/vibe_coding rows.

my $root   = repo_root();
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");

# manager_reset's renew branch closes its elsif at column 0, so a regex that
# stops at the first \n}\n truncates the sub before resume. Read the branch
# straight out of the file instead.
my ($resume_branch) = $part14 =~ /(\telsif \(\$type eq 'resume'\) \{.*?\n\t\}\n\telsif \(\$type eq 'add'\) \{)/s;
ok($resume_branch, 'the resume branch is one block');

like($resume_branch, qr/stop_seen => undef/,
	'the resumed parent clears its own stop flag');

like($resume_branch, qr/&subs::db_update\('appointments', \{ type => 'start', stop_seen => undef, stop_timestamp => undef, server_time => \$server_time \}, \{ source_uuid => \$so->\{'source_uuid'\}, uuid => \$so->\{'uuid'\}, app => \$so->\{'app'\} \}\);/,
	'the resumed children clear stop_seen and stop_timestamp too');

unlike($resume_branch, qr/&subs::db_update\('appointments', \{ type => 'start', server_time => \$server_time \}, \{ source_uuid => \$so->\{'source_uuid'\}/,
	'no child is reopened by type alone');

# --- a resume is bounded by the press ---------------------------------------
# The selection is the newest stop/cancel by its START timestamp, but only a
# session that had already started at the press can be the one this press is
# reopening. Both the pre-relay resolution (whose uuid travels to every peer)
# and the older fallback apply the bound; a press that carries no timestamp
# means now.

my ($resolve_block) = $part14 =~ /(if \(\$type eq 'resume' && !\$target_uuid\) \{.*?&remote_relay_request)/s;
ok($resolve_block, 'manager_reset resolves a resume before the relay');
like($resolve_block, qr/my \$resume_at = \$timestamp \|\| &subs::rightNow\(\);/,
	'a resume with no timestamp treats the press as now');
like($resolve_block, qr/and timestamp <= \? order by timestamp DESC LIMIT 1/,
	'the pre-relay resolution takes the newest start at or before the press');

like($resume_branch, qr/and timestamp <= \? order by timestamp DESC LIMIT 1/,
	'the resume branch fallback applies the same bound');

# --- a resume detaches from a parent that has already ended ----------------
# The resumed row keeps its source_uuid only while that parent still runs. If
# the parent has ended, the row continues on its own, so a later merge of the
# parent's stop cannot close it again.

like($resolve_block, qr/source_parent_ended/, 'the pre-relay resolution asks whether the parent has ended');
like($resolve_block, qr/detach_source/, 'and relays that answer to every peer');
like($resume_branch, qr/source_parent_ended/, 'the resume branch can answer for itself');
like($resume_branch, qr/source_uuid => undef/, 'an ended parent is detached from the resumed row');

# --- a resume enables the toggle at the press's own moment ------------------
# The stop that closed the session is newer than the session's original start,
# so a toggle-on stamped with that start is refused as an older event and the
# app reads stopped after a resume. The toggle is written and the automation is
# driven at the press timestamp instead.
like($resume_branch, qr/&subs::setting_setter\(\{ app => \$old->\[0\]->\{'app'\}, setting => 'toggle', value => 'on', timestamp => \$timestamp \}\) if \$seen eq 'yes';/,
	'a resume enables the toggle at the press timestamp');
like($resume_branch, qr/&subs::intelligent_automation_toggle\(\{ appt_uuid => \$uuid, app => \$old->\[0\]->\{'app'\}, 'state' => 'on', timestamp => \$timestamp \}\);/,
	'the resumed session drives its automation on at the press timestamp');
unlike($resume_branch, qr/&subs::intelligent_automation_toggle\([^;]*timestamp => \$old->\[0\]->\{'timestamp'\}/,
	'not at the original start timestamp older than the stop');
like($resume_branch, qr/&subs::intelligent_automation_toggle\(\{ appt_uuid => \$so->\{'uuid'\}, app => \$so->\{'app'\}, 'state' => 'on', timestamp => \$timestamp \}\);/,
	'resumed children drive their automation on at the press timestamp');

# The derived toggle follows the open row's own write moment, so a late header
# render after a resume (whose server_time is the reopen) enables it.
my $web = read_file("$root/lib/JawnOS/Domain/Web.pm");
like($web, qr/\$tog_write\{'timestamp'\} = \$open->\{'server_time'\} \|\| \$open->\{'timestamp'\} if \$open;/,
	'the derived toggle is stamped with the open row\'s write moment');

# Behaviour: a row reopened at a write moment newer than the stored off timestamp
# flips the toggle on; the original start would have been refused.
{
	my $dir = JawnOSTest::isolate();
	my $now = &subs::rightNow();
	&subs::setting_setter({ app => 'rsmtest', setting => 'toggle', value => 'off', timestamp => $now - 60_000 });
	&subs::db_insert('appointments', {
		app => 'rsmtest', uuid => 'rsm-row', type => 'start', status => 'start',
		timestamp => $now - 600_000, server_time => $now - 1000, stop_seen => undef,
		warranty => '-1h',
	});
	my $got = &subs::appt_toggle_checker('rsmtest');
	is($got, 'on', 'a reopened row derives the toggle on');
	is(&subs::setting_grabber({ app => 'rsmtest', setting => 'toggle' }), 'on', 'and the toggle setting is enabled');
}

done_testing();
