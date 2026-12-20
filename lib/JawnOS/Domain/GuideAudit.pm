package subs;

# GuideAudit: extracted from subroutines.pl (package subs). Loaded on demand by
# lib/JawnOS/Domain/Loader.pm.
#
# The Guide's turn-ledger audit, on the same settings pattern as the locator
# audit: a cadence in the house settings, a run-now button, and a report kept
# in this machine's own `__president` setting. A setting is chosen over a table
# on purpose - it is synced with the house, it is small, and it needs no schema,
# migration or seed change. The audit itself stays strictly read-only: this
# module writes only its own report setting and the two schedule settings.
use strict;
use warnings;
use utf8;
use JSON::PP ();
use Mojo::JSON qw(encode_json);

# The master switch for the scheduled audit, separate from the cadence: off
# pauses the butler without losing the frequency, and Run audit now still
# works. The turn ledger keeps recording; this gates the audit only.
sub guide_audit_enabled {
	my $v = &subs::setting_grabber({ app => '__president', setting => 'guide_audit_enabled', device => 'all' });
	return 1 unless defined $v && length $v;
	return 0 if $v =~ /^(?:0|off|no|false|disabled)$/i;
	return 1;
}

sub guide_audit_cadence {
	my $c = &subs::setting_grabber({ app => '__president', setting => 'guide_audit_cadence', device => 'all' });
	return $c if defined $c && grep { $_ eq $c } qw/off hourly daily weekly monthly yearly/;
	return 'off';
}

sub guide_audit_interval {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 3600 * 1000 if $cadence eq 'hourly';
	return 86400 * 1000 if $cadence eq 'daily';
	return 7 * 86400000 if $cadence eq 'weekly';
	return 30 * 86400000 if $cadence eq 'monthly';
	return 365 * 86400000 if $cadence eq 'yearly';
	return 0;
}

# How far back the report looks. A scheduled run reads a window at least as
# long as its own cadence, so two runs never leave a gap; the button on an off
# cadence reads the script's own seven-day default.
sub guide_audit_days {
	my ($cadence) = @_;
	$cadence = '' unless defined $cadence;
	return 30 if $cadence eq 'monthly';
	return 365 if $cadence eq 'yearly';
	return 7;
}

# The display label for each cache device key, built from the house's own
# machine table. guide_turn.device records the class a machine ran as
# ('computer', 'mobile', 'server') far more often than a signatorial, so the raw
# key reads as jargon beside a machine name on the Sys card. The rules are the
# table's:
#
#   - a signatorial key takes its machine's name, and is never doubled;
#   - the class this machine runs takes this machine's name, "Dev (computer)" -
#     the report lists that key first as this machine's own share;
#   - a class exactly one peer carries takes that peer's name, "Phone (mobile)";
#   - a class two machines carry, or a key no machine claims, stays raw.
#
# device_labels() is the app's own signatorial -> name map (the movement picker
# reads it too) and remote_machine_lister() is the machine table the Sys panel
# already reads, so this adds no second identity. A failure to read either is an
# empty map, never a broken audit: the label is a courtesy, not a figure.
sub guide_audit_device_labels {
	my %labels;
	my $names = eval { &subs::device_labels() };
	$names = {} unless ref $names eq 'HASH';
	my $rows = eval { &subs::remote_machine_lister({ self => 'yes', mirrors => 'none' }) };
	$rows = [] unless ref $rows eq 'ARRAY';

	my $self_sig   = eval { &subs::signatorial_designer() } || '';
	my $self_class = eval { &subs::device_setter() } || '';
	my $self_name  = (length $self_sig && defined $names->{$self_sig}) ? "$names->{$self_sig}" : '';
	if (!length $self_name || $self_name eq 'this device') {
		my $machine = eval { &subs::machine_name() } || '';
		$self_name = $machine if length $machine;
	}
	$self_name = eval { &subs::ui('this device') } || 'this device'
		unless length $self_name && $self_name ne 'this device';

	# The class this machine runs is this machine's own share, whatever other
	# machines carry the same class: the report puts that key first for the same
	# reason. A name that already is the class is left raw, never doubled.
	if (length $self_class && length $self_name && $self_name ne $self_class) {
		$labels{$self_class} = "$self_name ($self_class)";
	}

	my (%by_class, %seen);
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $sig = (defined $row->{'signatorial'} && !ref $row->{'signatorial'})
			? "$row->{'signatorial'}" : '';
		next unless length $sig;
		next if $seen{$sig}++;
		my $local = length($self_sig) && $sig eq $self_sig;
		my $name = $local ? $self_name : $names->{$sig};
		if (!defined $name || !length $name || $name eq 'me') {
			my $host = (defined $row->{'hostname'} && !ref $row->{'hostname'})
				? "$row->{'hostname'}" : '';
			$name = $host if length $host && $host ne 'me';
		}
		$name = $sig unless defined $name && length $name;
		# a signatorial key is its machine's name, never "name (signatorial)"
		$labels{$sig} = $name;
		next if $local;
		my $class = (defined $row->{'device'} && !ref $row->{'device'}) ? "$row->{'device'}" : '';
		next unless length $class;
		next if length $self_class && $class eq $self_class;
		next if $name eq $class;
		$by_class{$class} ||= [];
		push @{ $by_class{$class} }, $name
			unless grep { $_ eq $name } @{ $by_class{$class} };
	}
	foreach my $class ( sort keys %by_class ) {
		my @names = @{ $by_class{$class} };
		next unless scalar @names == 1;
		next if $names[0] eq $class;
		$labels{$class} = $names[0] . " ($class)";
	}
	return \%labels;
}

# When the Guide audit was last performed, house-wide. The marker dates the
# window a later audit starts from: turns before it are already reviewed, so a
# default audit looks only after it unless the caller names a window. The row
# rides the `all` device like the audit cadence, so every machine refers to the
# same moment. Returns 0 when no audit has run yet.
sub guide_audit_marker {
	my $v = &subs::setting_grabber({
		app => '__president', setting => 'guide_audit_marker', device => 'all',
	});
	return (defined $v && !ref $v && "$v" =~ /^\d+$/ && $v > 0) ? 0 + $v : 0;
}

sub guide_audit_marker_set {
	my ($when) = @_;
	$when = &subs::rightNow()
		unless defined $when && !ref $when && "$when" =~ /^\d+$/ && $when > 0;
	my $saved = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'guide_audit_marker',
			device => 'all',
			value => "$when",
		});
	};
	return $saved ? 1 : 0;
}

# Read this machine's stored report. Settings carry the machine in `device`,
# so a peer's report never replaces this machine's copy.
sub guide_audit_report {
	my $me = &ai_house_me() || 'me';
	my $raw = &subs::setting_grabber({
		app => '__president', setting => 'guide_audit_report',
		device => $me,
	});
	return {} unless defined $raw && length $raw;
	my $report = eval { JSON::PP->new->utf8->decode($raw) };
	return {} unless ref $report eq 'HASH';
	$report->{'machine'} = $me if defined $me && length $me;
	return $report;
}

# Store a report as this machine's own setting. Update in place: a settings
# write keeps the row and the peer sync sees the new server_time.
sub guide_audit_bank {
	my ($report) = @_;
	return 0 unless ref $report eq 'HASH';
	my $me = &ai_house_me() || 'me';
	my $saved = eval {
		&subs::setting_setter({
			app => '__president',
			setting => 'guide_audit_report',
			device => $me,
			value => encode_json($report),
		});
	};
	return $saved ? 1 : 0;
}

sub guide_audit_next {
	return 0 unless &guide_audit_enabled();
	my $interval = &guide_audit_interval(&guide_audit_cadence());
	return 0 unless $interval;
	my $at = (&guide_audit_report()->{'at'} || 0) + 0;
	return $at ? $at + $interval : 0;
}

sub guide_audit_due {
	return 0 unless &guide_audit_enabled();
	my $interval = &guide_audit_interval(&guide_audit_cadence());
	return 0 unless $interval;
	my $report  = &guide_audit_report();
	my $at      = ($report->{'at'} || 0) + 0;
	my $attempt = ($report->{'attempt'} || 0) + 0;
	my $now     = &subs::rightNow();
	# A failed run leaves `at` where it was; the attempt marker keeps the tick
	# from retrying a broken script every minute.
	return 0 if $attempt && !$report->{'ok'} && ($now - $attempt) < 5 * 60 * 1000;
	return 1 unless $at;
	return $now >= $at + $interval ? 1 : 0;
}

sub guide_audit_tick {
	return 0 unless &guide_audit_due();
	return 0 unless &ai_house_dispatcher() eq &ai_house_me();
	return &guide_audit_run({ reason => 'schedule' }) ? 1 : 0;
}

sub guide_audit_run {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now    = &subs::rightNow();
	my $minion = eval { &subs::minion_grabber() };
	return 0 unless $minion && $minion->lock('guide_audit_run', 120);

	# The lock is a guard against a hung run, not a cooldown: release it as soon
	# as the run finishes so the button works again at once.
	my $finish = sub {
		my ($result) = @_;
		eval { $minion->unlock('guide_audit_run') };
		return $result;
	};

	my $previous = &guide_audit_report();
	my $repo     = &subs::home('~/jawnos');
	my $script   = "$repo/scripts/guide_audit.pl";
	my $fail     = sub {
		my ($why) = @_;
		&guide_audit_bank({ %{$previous}, attempt => $now, ok => 0, error => $why });
		return 0;
	};
	return $finish->($fail->('the checkout has no scripts/guide_audit.pl')) unless -f $script;

	my $days = &guide_audit_days(&guide_audit_cadence());
	my @args = ('--json', '--days', $days);

	my ($out, $code) = ('', 1);
	eval {
		open(my $fh, '-|', $^X, $script, @args) or die "open: $!\n";
		local $/;
		$out = <$fh> // '';
		close $fh;
		$code = $? >> 8;
		1;
	} or return $finish->($fail->('the audit could not start'));
	return $finish->($fail->('the audit did not return a report')) if $code != 0;

	my $data = eval { JSON::PP->new->utf8->decode($out) };
	return $finish->($fail->('the audit returned invalid JSON')) unless ref $data eq 'HASH';

	# The completion/loop audit rides on the same run and the same window. A
	# failure here is recorded inside the report but never fails the Guide
	# audit: the speed/quality report still banks, and the panel shows the
	# completion error beside it. The completion JSON already bounds every
	# excerpt, so it is kept as the script prints it.
	#
	# guide_audit.pl folds the completion audit into its own JSON, so that
	# report is used directly and the sibling script is not spawned a second
	# time. An older checkout whose guide_audit.pl has no completion field (or
	# one whose folded audit failed) keeps the fallback subprocess.
	my $completion;
	if (ref $data->{'completion'} eq 'HASH' && $data->{'completion'}{'ok'}) {
		$completion = $data->{'completion'};
	}
	else {
		my $completion_script = "$repo/scripts/guide_completion_audit.pl";
		$completion = { ok => 0, error => 'the checkout has no scripts/guide_completion_audit.pl' };
		if (-f $completion_script) {
			my ($cout, $ccode) = ('', 1);
			my $started = eval {
				open(my $cfh, '-|', $^X, $completion_script, '--json', '--days', $days) or die "open: $!\n";
				local $/;
				$cout = <$cfh> // '';
				close $cfh;
				$ccode = $? >> 8;
				1;
			};
			if (!$started) {
				$completion = { ok => 0, error => 'the completion audit could not start' };
			}
			elsif ($ccode != 0) {
				$completion = { ok => 0, error => 'the completion audit did not return a report' };
			}
			else {
				my $cdata = eval { JSON::PP->new->utf8->decode($cout) };
				if (ref $cdata eq 'HASH') {
					$cdata->{'ok'} = 1;
					$completion = $cdata;
				}
				else {
					$completion = { ok => 0, error => 'the completion audit returned invalid JSON' };
				}
			}
		}
	}
	$data->{'completion'} = $completion;

	$data->{'at'}      = $now;
	$data->{'attempt'} = $now;
	$data->{'ok'}      = 1;
	$data->{'reason'}  = $opt->{'reason'} || 'manual';
	delete $data->{'error'};
	# A successful report moves the audit marker to the moment it read. The
	# script already writes its own marker when it runs directly; writing it
	# here too keeps a banked report and the marker in step even when a test or
	# an older script supplied the JSON.
	my $marker = (defined $data->{'marker'} && "$data->{'marker'}" =~ /^\d+$/ && $data->{'marker'} > 0)
		? 0 + $data->{'marker'} : $now;
	&guide_audit_marker_set($marker);
	my $banked = &guide_audit_bank($data);
	&subs::log_writer('guide audit: the report could not be banked') unless $banked;
	return $finish->($banked ? 1 : 0);
}

1;
