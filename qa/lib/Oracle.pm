package Oracle;

# jawn-oracle: the shared UI taste judge.
#
# Every UI probe emits the same report shape and this module turns one report
# into engine-agnostic findings. The Chromium breadth probe (qa/ui/probe.js),
# the Qt WebEngine probe (qa/ui/webkit_probe.py) and the native jawn-web probe
# (engine/crates/jawn-web/examples/oracle_probe.rs) measure; judge() is the one
# place that decides what counts as a finding. A new engine joins the oracle by
# emitting the same report, not by copying thresholds and messages.
#
# A report is either:
#   - a flat probe report ({ title, url, buttons, unlabeled, ... }) as the Qt
#     WebEngine and jawn-web probes write, or
#   - a Chromium page object ({ url, probe => { ... }, consoleErrors => [...],
#     badAssets => [...], failed => [...] }).
# judge() normalizes both. Each finding is a hash:
#   { rule, level, detail, count }
# and is warn-level: the oracle reports, it does not fail a run. The caller
# decides which findings are fatal for its layer.

use strict;
use warnings;

our @RULES = qw(
	console_errors bad_assets failed_requests overflow
	unlabeled_controls unlabeled_inputs image_alt small_targets
	copy_help_bloat visual_flat_palette
);

my %REMEDIATION = (
	'console_errors'      => 'fix the script error before shipping the page',
	'bad_assets'          => 'point the page at an existing asset or remove the reference',
	'failed_requests'     => 'make the request succeed or drop the call',
	'overflow'            => 'let content wrap inside the viewport instead of widening the page',
	'unlabeled_controls'  => 'give every button an accessible name',
	'unlabeled_inputs'    => 'associate every input with a label, placeholder or title',
	'image_alt'           => 'add alt text to every image',
	'small_targets'       => 'make clickable targets at least 24px in each dimension',
	'copy_help_bloat'     => 'cut repeated or verbose help to one short line per control',
	'visual_flat_palette' => 'add a deliberate accent colour instead of an all-neutral palette',
);

sub _short {
	my ($text, $max) = @_;
	$max = 110 unless defined $max;
	$text = '' unless defined $text;
	$text = "$text";
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return length($text) > $max ? substr($text, 0, $max) . '...' : $text;
}

# Normalize a report: the nested Chromium page and the flat probe report both
# answer to the same accessor.
sub normalize {
	my ($report) = @_;
	$report = {} unless ref $report eq 'HASH';
	my $probe = ref $report->{'probe'} eq 'HASH' ? $report->{'probe'} : $report;
	my $engine = (defined $report->{'engine'} && !ref $report->{'engine'} && length "$report->{'engine'}")
		? "$report->{'engine'}"
		: ((defined $probe->{'engine'} && !ref $probe->{'engine'} && length "$probe->{'engine'}")
			? "$probe->{'engine'}" : 'unknown');
	my $url = (defined $probe->{'url'} && !ref $probe->{'url'} && length "$probe->{'url'}")
		? "$probe->{'url'}"
		: ((defined $report->{'url'} && !ref $report->{'url'}) ? "$report->{'url'}" : '');
	return {
		probe => $probe,
		page => $report,
		engine => $engine,
		url => $url,
	};
}

# A pure function over one probe report: returns an arrayref of findings.
sub judge {
	my ($report, %opt) = @_;
	my $n = normalize($report);
	my ($p, $page) = ($n->{'probe'}, $n->{'page'});
	my @findings;
	my $add = sub {
		my ($rule, $detail, $count, $evidence) = @_;
		my %finding = (
			rule => $rule,
			level => 'warn',
			detail => _short($detail),
			count => (defined $count ? int($count) : 0),
			remediation => $REMEDIATION{$rule},
		);
		$finding{'evidence'} = $evidence if ref $evidence eq 'HASH';
		push @findings, \%finding;
	};
	my $evidence = sub {
		my ($extra) = @_;
		my %ev = %{ $extra || {} };
		my $shot = $page->{'screenshot'};
		$shot = $p->{'screenshot'} if !defined $shot || ref $shot;
		$ev{'screenshot'} = "$shot" if defined $shot && !ref $shot && length "$shot";
		my $url = $n->{'url'};
		$ev{'report'} = "$url" if defined $url && length $url;
		return \%ev;
	};

	my $list = sub {
		my ($key) = @_;
		my $value = $page->{$key};
		$value = $p->{$key} if ref $value ne 'ARRAY';
		return ref $value eq 'ARRAY' ? $value : [];
	};

	my $console = $list->('consoleErrors');
	$add->('console_errors', 'JS error: ' . _short($console->[0]), scalar @{$console})
		if @{$console};

	my $assets = $list->('badAssets');
	$add->('bad_assets', 'bad asset: ' . _short($assets->[0]), scalar @{$assets})
		if @{$assets};

	my $failed = $list->('failed');
	$failed = $list->('errors') unless @{$failed};
	$add->('failed_requests', 'failed request: ' . _short($failed->[0]), scalar @{$failed})
		if @{$failed};

	if ($p->{'overflow'}) {
		$add->('overflow', 'horizontal page overflow', 1);
	}

	my $buttons = int($p->{'unlabeled'} || 0);
	$add->('unlabeled_controls', "$buttons unlabelled button(s)", $buttons) if $buttons > 0;

	my $inputs = int($p->{'unlabeledInputs'} || 0);
	$add->('unlabeled_inputs', "$inputs unlabelled input(s)", $inputs) if $inputs > 0;

	my $imgs = int($p->{'imgsNoAlt'} || 0);
	$add->('image_alt', "$imgs image(s) without alt text", $imgs) if $imgs > 0;

	my $small = int($p->{'smallTargets'} || 0);
	$add->('small_targets', "$small clickable target(s) under 24px", $small) if $small > 0;

	my $help = $p->{'help'};
	if (ref $help eq 'HASH') {
		my $controls = ref $help->{'controls'} eq 'ARRAY' ? $help->{'controls'} : [];
		my $count = int($help->{'count'} || 0);
		$count = scalar @{$controls} if !$count && @{$controls};
		my $with_help = int($help->{'withHelp'} || 0);
		my $avg = (defined $help->{'avgChars'} && !ref $help->{'avgChars'})
			? $help->{'avgChars'} + 0 : undef;
		my $max = int($help->{'maxChars'} || 0);
		my $dupes = int($help->{'duplicateDescriptions'} || 0);
		my $same = int($help->{'duplicateLabelHelp'} || 0);
		my @why;
		push @why, "help averages $avg chars over $count control(s)"
			if defined $avg && $count > 0 && $avg >= 80;
		push @why, "help text reaches $max chars" if $max >= 160;
		push @why, "duplicated help on $dupes control(s)" if $dupes >= 2;
		push @why, "label repeats its help on $same control(s)" if $same >= 2;
		if (@why) {
			my ($worst) = sort {
				length($b->{'description'} // '') <=> length($a->{'description'} // '')
			} grep { ref $_ eq 'HASH' } @{$controls};
			my $ev = $evidence->({});
			if ($worst) {
				$ev->{'selector'} = $worst->{'selector'} if defined $worst->{'selector'};
				$ev->{'element'} = $worst->{'tag'} if defined $worst->{'tag'};
				$ev->{'rect'} = $worst->{'rect'} if ref $worst->{'rect'} eq 'ARRAY';
			}
			my $offending = $with_help > 0 ? $with_help : ($dupes > 0 ? $dupes : $count);
			$add->('copy_help_bloat', join('; ', @why), $offending, $ev);
		}
	}

	my $palette = $p->{'palette'};
	if (ref $palette eq 'HASH') {
		my $colors = ref $palette->{'colors'} eq 'ARRAY' ? $palette->{'colors'} : [];
		my $distinct = int($palette->{'distinct'} || scalar @{$colors});
		my $ratio = (defined $palette->{'neutralRatio'} && !ref $palette->{'neutralRatio'})
			? $palette->{'neutralRatio'} + 0 : undef;
		my $max_sat = (ref $palette->{'saturation'} eq 'HASH'
			&& defined $palette->{'saturation'}{'max'} && !ref $palette->{'saturation'}{'max'})
			? $palette->{'saturation'}{'max'} + 0 : undef;
		my $flat = 0;
		$flat = 1 if defined $ratio && $ratio >= 0.9 && $distinct >= 2;
		$flat = 1 if defined $max_sat && $max_sat < 0.2 && $distinct >= 2;
		if ($flat) {
			my $pct = defined $ratio ? int($ratio * 100 + 0.5) : 100;
			my $detail = "$pct% neutral palette across $distinct colour(s)";
			$detail .= '; no focus-visible style'
				if defined $palette->{'focusVisible'} && !$palette->{'focusVisible'};
			my $ev = $evidence->({});
			for my $key (qw(background text border accent)) {
				$ev->{$key} = $palette->{$key}
					if defined $palette->{$key} && !ref $palette->{$key};
			}
			$ev->{'colors'} = [ map { $_->{'value'} } grep { ref $_ eq 'HASH' } @{$colors} ]
				if @{$colors};
			$add->('visual_flat_palette', $detail, $distinct, $ev);
		}
	}

	return \@findings;
}

# Human one-liner for a finding, used by the runner and tests.
sub format_finding {
	my ($finding, $path) = @_;
	$finding = {} unless ref $finding eq 'HASH';
	my $rule = defined $finding->{'rule'} ? $finding->{'rule'} : 'finding';
	my $detail = defined $finding->{'detail'} ? $finding->{'detail'} : '';
	my $where = (defined $path && length "$path") ? " $path" : '';
	return "warn $rule$where: $detail";
}

1;
