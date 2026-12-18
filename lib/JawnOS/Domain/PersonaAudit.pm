package subs;

# PersonaAudit: the scheduled persona audit. The report itself is
# scripts/persona_audit.pl, strictly read-only; this module is the schedule and
# the banked copy, on the same settings pattern as the Guide audit: a master
# switch, a cadence, and a report in this machine's own `__president` setting.
# Off pauses the schedule without losing the frequency, and a manual run still
# works. The slow loop calls persona_audit_tick once a minute; the due check
# turns it into one run per cadence on the house dispatcher.
use strict;
use warnings;
use utf8;
use JSON::PP ();

sub persona_audit_enabled {
	my $v = &subs::setting_grabber({ app => '__president', setting => 'persona_audit_enabled', device => 'all' });
	return 1 unless defined $v && length $v;
	return 0 if $v =~ /^(?:0|off|no|false|disabled)$/i;
	return 1;
}

sub persona_audit_cadence {
	my $c = &subs::setting_grabber({ app => '__president', setting => 'persona_audit_cadence', device => 'all' });
	return $c if defined $c && grep { $_ eq $c } qw/off daily weekly monthly/;
	return 'daily';
}

sub persona_audit_interval {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 86400 * 1000 if $cadence eq 'daily';
	return 7 * 86400000 if $cadence eq 'weekly';
	return 30 * 86400000 if $cadence eq 'monthly';
	return 0;
}

# How far back the report looks. A daily or weekly run reads a week so the two
# never leave a gap; a monthly run reads the month.
sub persona_audit_days {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 30 if $cadence eq 'monthly';
	return 7;
}

# Read this machine's stored report. Settings carry the machine in `device`, so
# a peer's report never replaces this machine's copy.
sub persona_audit_report {
	my $me = &ai_house_me() || 'me';
	my $raw = &subs::setting_grabber({
		app => '__president', setting => 'persona_audit_report',
		device => $me,
	});
	return {} unless defined $raw && length $raw;
	my $report = eval { JSON::PP->new->utf8->decode($raw) };
	return {} unless ref $report eq 'HASH';
	$report->{'machine'} = $me if defined $me && length $me;
	return $report;
}

sub persona_audit_bank {
	my ($report) = @_;
	return 0 unless ref $report eq 'HASH';
	my $me = &ai_house_me() || 'me';
	my $saved = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'persona_audit_report',
			device => $me,
			value => JSON::PP->new->utf8->encode($report),
		});
	};
	return $saved ? 1 : 0;
}

sub persona_audit_next {
	return 0 unless &persona_audit_enabled();
	my $interval = &persona_audit_interval(&persona_audit_cadence());
	return 0 unless $interval;
	my $at = (&persona_audit_report()->{'at'} || 0) + 0;
	return $at ? $at + $interval : 0;
}

sub persona_audit_due {
	return 0 unless &persona_audit_enabled();
	my $interval = &persona_audit_interval(&persona_audit_cadence());
	return 0 unless $interval;
	my $report = &persona_audit_report();
	my $at = ($report->{'at'} || 0) + 0;
	my $attempt = ($report->{'attempt'} || 0) + 0;
	my $now = &subs::rightNow();
	# A failed run leaves `at` where it was; the attempt marker keeps the tick
	# from retrying a broken script every minute.
	return 0 if $attempt && !$report->{'ok'} && ($now - $attempt) < 5 * 60 * 1000;
	return 1 unless $at;
	return $now >= $at + $interval ? 1 : 0;
}

sub persona_audit_tick {
	return 0 unless &persona_audit_due();
	return 0 unless &ai_house_dispatcher() eq &ai_house_me();
	return &persona_audit_run({ reason => 'schedule' }) ? 1 : 0;
}

sub persona_audit_run {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = &subs::rightNow();
	my $minion = eval { &subs::minion_grabber() };
	return 0 unless $minion && $minion->lock('persona_audit_run', 120);

	# The lock guards a hung run, not a cooldown: release it as soon as the run
	# finishes so the button works again at once.
	my $finish = sub {
		my ($result) = @_;
		eval { $minion->unlock('persona_audit_run') };
		return $result;
	};

	my $previous = &persona_audit_report();
	my $repo = &subs::home('~/jawnos');
	my $script = "$repo/scripts/persona_audit.pl";
	my $fail = sub {
		my ($why) = @_;
		&persona_audit_bank({ %{$previous}, attempt => $now, ok => 0, error => $why });
		return 0;
	};
	return $finish->($fail->('the checkout has no scripts/persona_audit.pl')) unless -f $script;

	my $days = &persona_audit_days(&persona_audit_cadence());
	my ($out, $code) = ('', 1);
	eval {
		open(my $fh, '-|', $^X, $script, '--json', '--days', $days) or die "open: $!\n";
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
	my $banked = &persona_audit_bank($data);
	&subs::log_writer('persona audit: the report could not be banked') unless $banked;
	return $finish->($banked ? 1 : 0);
}

1;
