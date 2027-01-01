#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Log.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Calendar.pm lib/JawnOS/Domain/Budget.pm lib/JawnOS/Domain/Headless.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Domain/Generate.pm lib/JawnOS/Domain/File.pm lib/JawnOS/Controller/Root_misc.pm lib/JawnOS/Controller/manager_ws.pm lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Domain/Warehouse.pm public/js/manager/websocket/03_watchdog.js lib/JawnOS/Domain/Embedded2.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Domain/Device.pm
# covers:    every optional row field these warnings came from is compared
#            with a defined default. A row that lacks the column used to write
#            a warning per call (26,662 in one phone log); the comparison now
#            treats the missing value as the empty string or zero, which is
#            what it already evaluated to without the warning. The watchdog
#            also probes twice before it rebuilds the sockets.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

my %src;
foreach my $f (qw(
	lib/JawnOS/Domain/Log.pm
	lib/JawnOS/Controller/manager_misc3.pm
	lib/JawnOS/Domain/Remote.pm
	lib/JawnOS/Domain/Calendar.pm
	lib/JawnOS/Domain/Budget.pm
	lib/JawnOS/Domain/Headless.pm
	lib/JawnOS/Domain/Name.pm
	lib/JawnOS/Domain/Appointment.pm
	lib/JawnOS/Domain/Generate.pm
	lib/JawnOS/Domain/File.pm
	lib/JawnOS/Controller/Root_misc.pm
	lib/JawnOS/Controller/manager_ws.pm
	lib/JawnOS/Controller/manager_misc6.pm
	lib/JawnOS/Domain/Warehouse.pm
	lib/JawnOS/Domain/Embedded2.pm
	lib/JawnOS/Domain/Device.pm
	lib/JawnOS/Controller/manager_misc7.pm
	public/js/manager/websocket/03_watchdog.js
)) {
	$src{$f} = read_file("$root/$f");
}

sub has     { my ($f, $n) = @_; return index($src{$f}, $n) >= 0 ? 1 : 0 }
sub has_not { my ($f, $n) = @_; return index($src{$f}, $n) < 0  ? 1 : 0 }

# Log: the sort selector, a duration that was never computed, and 'NaN'
ok(has('lib/JawnOS/Domain/Log.pm', "(\$sorts || '') eq 'server_time'"),
	'the log sort selector defaults to an empty string');
ok(has_not('lib/JawnOS/Domain/Log.pm', "\$sorts eq 'server_time'"),
	'and the bare comparison is gone');
ok(has('lib/JawnOS/Domain/Log.pm', "abs((\$a->{'duration'} || 0)) / 1000"),
	'a missing duration is formatted as zero, not as undef');
ok(has('lib/JawnOS/Domain/Log.pm', "(\$a->{'duration'} || '') eq 'NaN'"),
	'the NaN check tolerates a missing duration');

# The sync rail: a peer request carries no session
ok(has('lib/JawnOS/Controller/manager_misc3.pm', "(\$c->session('authentication') || '') eq 'approved'"),
	'the sync routes treat a session-less peer request as not approved');
ok(has_not('lib/JawnOS/Controller/manager_misc3.pm', "\$c->session('authentication') eq 'approved'"),
	'and no sync route compares the raw session');

# Remote: a relay that names no override, and a probe that names no auth test
ok(has('lib/JawnOS/Domain/Remote.pm', "(\$c->param('remoted') || '') eq 'yes'"),
	'a missing remoted flag is not a warning');
ok(has('lib/JawnOS/Domain/Remote.pm', "(\$extra_params->{'override'} || '') eq 'manual'"),
	'a missing override is not a warning');
ok(has('lib/JawnOS/Domain/Remote.pm', "my \$auth_test = \$data->{'auth_test'} || '';"),
	'a missing auth test names the empty string');

# Calendar: the optional stop and duty times
ok(has('lib/JawnOS/Domain/Calendar.pm', "defined \$next_appt->{'stop_timestamp'} && \$next_appt->{'stop_timestamp'} >= \$last_moment"),
	'a row with no stop time is skipped by the next-values scan');
ok(has('lib/JawnOS/Domain/Calendar.pm', "defined \$next_appt->{'next_duty'} && \$next_appt->{'next_duty'} >= \$last_moment"),
	'and so is a row with no next duty');

# Budget: a cached window that has not been built yet
ok(has('lib/JawnOS/Domain/Budget.pm', "->{'timestamp'} || 0) == \$timestamp"),
	'an unbuilt budget window compares as zero');

# Headless: a navigation row with no placement, and a cache flag
ok(has('lib/JawnOS/Domain/Headless.pm', "(\$hp->{'placement'} || '') eq 'within'"),
	'a home-plate row with no placement is not a warning');
ok(has('lib/JawnOS/Domain/Headless.pm', "(\$data->{'cache'} || '') eq 'yes'"),
	'a missing cache flag is not a warning');

# Name: a settings row with no source, and a row with no setting name
ok(has('lib/JawnOS/Domain/Name.pm', "(\$settings->{'source'} || '') eq 'panel'"),
	'a settings row with no source is not a warning');
ok(has('lib/JawnOS/Domain/Name.pm', "next unless defined \$s->{'setting'};"),
	'a settings row with no name is skipped, not used as a hash key');

# Appointment: the same navigation rows, and a cache that may be absent
ok(has('lib/JawnOS/Domain/Appointment.pm', "(\$hp->{'placement'} || '') eq 'without'"),
	'a trip row with no placement is not a warning');
ok(has('lib/JawnOS/Domain/Appointment.pm', "\$cache && (\$cache->{'timestamp'} || 0) + 5000"),
	'an absent navigation cache is not a warning');

# Generate: the save switches
ok(has('lib/JawnOS/Domain/Generate.pm', "(\$m->{'save_app'} || '') eq 'on'"),
	'a model with no save switch is not a warning');
ok(has('lib/JawnOS/Domain/Generate.pm', "(\$ch->{'save_appt'} || '') eq 'on'"),
	'a character with no save switch is not a warning');

# Root: a signatorial that did not decrypt
ok(has('lib/JawnOS/Controller/Root_misc.pm', '$remote_signatorial eq $signatorial'),
	'a signatorial claim is compared, never decrypted');

# File: the cache table may not exist yet
ok(has('lib/JawnOS/Domain/File.pm', 'my $results = $query ? $query->hashes : [];'),
	'cache_get tolerates a query that returned nothing');
ok(has('lib/JawnOS/Domain/File.pm', "my \$json_data = \$result ? \$result->{'data'} : undef;"),
	'and a result that is not there');

# Watchdog: two unanswered probes before a rebuild
my $watch = 'public/js/manager/websocket/03_watchdog.js';
ok(has($watch, 'var wsWatchdogProbeWait = 8000;'), 'a probe waits longer for its answer');
ok(has($watch, "socket['probeCount'] = 1;"), 'the first unanswered probe is counted');
ok(has($watch, "if ((socket['probeCount'] || 1) < 2) {"), 'a second probe is sent, not a rebuild');
ok(has($watch, "delete ws[app]['probeCount'];"), 'any heard frame clears the count');

# Log's reader is called without a scope or a timestamp too
ok(has('lib/JawnOS/Domain/Log.pm', "my \$scope = \$data->{'scope'} || '';"),
	'a log read with no scope names the empty scope');
ok(has('lib/JawnOS/Domain/Log.pm', "my \$timestamp = \$data->{'timestamp'} || 0;"),
	'a log read with no timestamp compares against zero');

# Remote: a relay parameter with no value
ok(has('lib/JawnOS/Domain/Remote.pm', "(\$extra_params->{\$ep} || '')"),
	'an empty relay parameter is the empty string');

# Warehouse: a task duration with no settings row
ok(has('lib/JawnOS/Domain/Warehouse.pm', 'defined $dur_text ? abs &subs::time_abbrev_translator($dur_text) : 0'),
	'a task with no settings duration is zero, not a warning');

# The websocket controller's log_me setting may be absent
ok(has('lib/JawnOS/Controller/manager_ws.pm', "my \$log_me = \$me_settings->{'log_me'} || '';"),
	'a missing log_me setting is the empty string');

# The log reader's toggle, a duration that is not a number, and a background flag
ok(has('lib/JawnOS/Domain/Log.pm', "my \$appt_toggle = \$data->{'appt_view_toggle'} || '';"),
	'a missing appt_view_toggle is the empty string');
ok(has('lib/JawnOS/Domain/Log.pm', "if ((\$a->{'duration'} || '') !~ /[0-9]/)"),
	'a missing duration is tested as empty, not undef');
ok(has('lib/JawnOS/Controller/manager_misc6.pm', "(\$c->param('background_images') || '') eq 'on'"),
	'a missing background_images flag is the empty string');

# The budget calculator's missing budget (a poll hit it about 44 times per 4000
# log lines on the QA box) and the fallback setting
ok(has('lib/JawnOS/Domain/Budget.pm', "unless defined \$budget && \$budget =~ /[0-9]/"),
	'a missing budget is tested as undefined before the number test');
ok(has_not('lib/JawnOS/Domain/Budget.pm', "\$data->{'budget'} =~ /[0-9]/gi"),
	'and the bare comparison on the raw row field is gone');
ok(has('lib/JawnOS/Domain/Budget.pm', "\$budget = '' unless defined \$budget;"),
	'a budget that is still absent becomes the empty string before the split');

# The saved window box: vw/vh absent from the stored dimensions
ok(has('lib/JawnOS/Domain/Name.pm', "my %box = ( left => 0, top => 0, width => 0, height => 0, vw => 0, vh => 0 );"),
	'a stored window box starts with every dimension at zero');

# A view request with no source parameter
ok(has('lib/JawnOS/Controller/manager_misc7.pm', "my \$view_source = \$c->param('source') // '';"),
	'a missing view source is the empty string');
ok(has('lib/JawnOS/Controller/manager_misc7.pm', "if (\$view_source ne 'ws' && \$view_source ne 'prefetch')"),
	'the mirror guard compares the defaulted source');
ok(has_not('lib/JawnOS/Controller/manager_misc7.pm', "\$c->param('source') ne 'ws'"),
	'and the bare param comparison is gone');

# An embedded wiring row with no component or app
ok(has('lib/JawnOS/Domain/Embedded2.pm', "my \$wired_in = (\$gb::embedded_components->{\$op_d->{\$k}->{'component'} // ''} // {})->{'direction'} // '';"),
	'an embedded input row with no component reads as empty');
ok(has('lib/JawnOS/Domain/Embedded2.pm', "if (\$wired_in eq 'input') {"),
	'and the direction compare is on the defaulted value');
ok(has('lib/JawnOS/Domain/Embedded2.pm', "my \$wired_out = (\$gb::embedded_components->{\$op_d->{\$ko}->{'component'} // ''} // {})->{'direction'} // '';"),
	'an embedded output row with no component reads as empty');
ok(has_not('lib/JawnOS/Domain/Embedded2.pm', "\$op_d->{\$ko}->{'app'} eq \$op_d->{\$k}->{'app'}"),
	'and the wiring app compare is defaulted');

# The neighbour scan: rows with no tunnel flag or locked flag, and the grep
# that matched neighbours on ip (1335 of the last 4000 QA-box log lines)
ok(has('lib/JawnOS/Domain/Device.pm', "(\$n->{'tunnel'} // '') eq 'yes'"),
	'a neighbour with no tunnel flag reads as not a tunnel');
ok(has_not('lib/JawnOS/Domain/Device.pm', "\$n->{'tunnel'} eq 'yes'"),
	'and the bare tunnel comparison is gone');
ok(has('lib/JawnOS/Domain/Device.pm', "(\$_->{'ip'} // '') eq (\$n->{'ip'} // '')"),
	'a neighbour ip that is absent matches as the empty string');
ok(has('lib/JawnOS/Domain/Device.pm', "(\$g->{'locked'} // '') eq 'yes'"),
	'a neighbour with no locked flag reads as unlocked');
ok(has_not('lib/JawnOS/Domain/Device.pm', "\$g->{'locked'} eq 'yes'"),
	'and the bare locked comparison is gone');

done_testing();
