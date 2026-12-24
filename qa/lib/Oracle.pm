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
		my ($rule, $detail, $count) = @_;
		push @findings, {
			rule => $rule,
			level => 'warn',
			detail => _short($detail),
			count => (defined $count ? int($count) : 0),
		};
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
