package subs;

# CodingToolsAudit: the scheduled pricing of the coding agent's search modes.
# The report itself is scripts/coding_tools_audit.pl, strictly read-only; this
# module is the schedule and the banked copy, on the same settings pattern as
# the RefreshRate report: a master switch, a cadence, and a report in this
# machine's own `__president` setting. Off pauses the schedule without losing
# the frequency, and a manual run still works. The slow loop calls
# coding_tools_audit_tick once a minute; the due check turns it into one run
# per cadence on the house dispatcher.
use strict;
use warnings;
use utf8;
use JSON::PP ();

sub coding_tools_audit_enabled {
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_tools_audit_enabled', device => 'all' });
	return 1 unless defined $v && length $v;
	return 0 if $v =~ /^(?:0|off|no|false|disabled)$/i;
	return 1;
}

sub coding_tools_audit_cadence {
	my $c = &subs::setting_grabber({ app => '__president', setting => 'coding_tools_audit_cadence', device => 'all' });
	return $c if defined $c && grep { $_ eq $c } qw/off daily weekly monthly/;
	return 'weekly';
}

sub coding_tools_audit_interval {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 86400 * 1000 if $cadence eq 'daily';
	return 7 * 86400000 if $cadence eq 'weekly';
	return 30 * 86400000 if $cadence eq 'monthly';
	return 0;
}

# The audit window is fixed at the last 7 days of runs: long enough for a
# handful of runs per mode on a busy house, short enough that a mode flip
# shows up in the next report.
sub coding_tools_audit_days { return 7; }

# Read this machine's stored report. Settings carry the machine in `device`, so
# a peer's report never replaces this machine's copy.
sub coding_tools_audit_report {
	my $me = &ai_house_me() || 'me';
	my $raw = &subs::setting_grabber({
		app => '__president', setting => 'coding_tools_audit_report',
		device => $me,
	});
	return {} unless defined $raw && length $raw;
	my $report = eval { JSON::PP->new->utf8->decode($raw) };
	return {} unless ref $report eq 'HASH';
	$report->{'machine'} = $me if defined $me && length $me;
	return $report;
}

sub coding_tools_audit_bank {
	my ($report) = @_;
	return 0 unless ref $report eq 'HASH';
	my $me = &ai_house_me() || 'me';
	my $saved = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'coding_tools_audit_report',
			device => $me,
			value => JSON::PP->new->utf8->encode($report),
		});
	};
	return $saved ? 1 : 0;
}

sub coding_tools_audit_next {
	return 0 unless &coding_tools_audit_enabled();
	my $interval = &coding_tools_audit_interval(&coding_tools_audit_cadence());
	return 0 unless $interval;
	my $at = (&coding_tools_audit_report()->{'at'} || 0) + 0;
	return $at ? $at + $interval : 0;
}

sub coding_tools_audit_due {
	return 0 unless &coding_tools_audit_enabled();
	my $interval = &coding_tools_audit_interval(&coding_tools_audit_cadence());
	return 0 unless $interval;
	my $report = &coding_tools_audit_report();
	my $at = ($report->{'at'} || 0) + 0;
	my $attempt = ($report->{'attempt'} || 0) + 0;
	my $now = &subs::rightNow();
	# A failed run leaves `at` where it was; the attempt marker keeps the tick
	# from retrying a broken script every minute.
	return 0 if $attempt && !$report->{'ok'} && ($now - $attempt) < 5 * 60 * 1000;
	return 1 unless $at;
	return $now >= $at + $interval ? 1 : 0;
}

sub coding_tools_audit_tick {
	return 0 unless &coding_tools_audit_due();
	return 0 unless &ai_house_dispatcher() eq &ai_house_me();
	return &coding_tools_audit_run({ reason => 'schedule' }) ? 1 : 0;
}

sub coding_tools_audit_run {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = &subs::rightNow();
	my $minion = eval { &subs::minion_grabber() };
	return 0 unless $minion && $minion->lock('coding_tools_audit_run', 120);

	# The lock guards a hung run, not a cooldown: release it as soon as the run
	# finishes so the button works again at once.
	my $finish = sub {
		my ($result) = @_;
		eval { $minion->unlock('coding_tools_audit_run') };
		return $result;
	};

	my $previous = &coding_tools_audit_report();
	my $repo = &subs::home('~/jawnos');
	my $script = "$repo/scripts/coding_tools_audit.pl";
	my $fail = sub {
		my ($why) = @_;
		&coding_tools_audit_bank({ %{$previous}, attempt => $now, ok => 0, error => $why });
		return 0;
	};
	return $finish->($fail->('the checkout has no scripts/coding_tools_audit.pl')) unless -f $script;

	my ($out, $code) = ('', 1);
	eval {
		open(my $fh, '-|', $^X, $script, '--json', '--days', &coding_tools_audit_days()) or die "open: $!\n";
		local $/;
		$out = <$fh> // '';
		close $fh;
		$code = $? >> 8;
		1;
	} or return $finish->($fail->('the audit could not start'));
	return $finish->($fail->('the audit did not return a report')) if $code != 0;

	my $data = eval { JSON::PP->new->utf8->decode($out) };
	return $finish->($fail->('the audit returned invalid JSON')) unless ref $data eq 'HASH';

	$data->{'at'} = $now;
	$data->{'attempt'} = $now;
	$data->{'ok'} = 1;
	$data->{'reason'} = $opt->{'reason'} || 'manual';
	delete $data->{'error'};
	my $banked = &coding_tools_audit_bank($data);
	&subs::log_writer('coding tools audit: the report could not be banked') unless $banked;
	return $finish->($banked ? 1 : 0);
}

1;
