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
	copy_help_bloat visual_flat_palette low_contrast focus_not_visible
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
	'low_contrast'        => 'raise text/background contrast to at least 4.5:1 (3:1 for large text)',
	'focus_not_visible'   => 'add a visible :focus-visible outline or ring to controls',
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

		if (defined $palette->{'focusVisible'} && !ref $palette->{'focusVisible'}
			&& !$palette->{'focusVisible'}) {
			my $ev = $evidence->({});
			$ev->{'colors'} = [ map { $_->{'value'} } grep { ref $_ eq 'HASH' } @{$colors} ]
				if @{$colors};
			$add->('focus_not_visible', 'no :focus-visible style on the page', 1, $ev);
		}

		my $contrast = $palette->{'contrast'};
		if (ref $contrast eq 'HASH' && ref $contrast->{'pairs'} eq 'ARRAY') {
			my @low = sort { ($a->{'ratio'} // 99) <=> ($b->{'ratio'} // 99) }
				grep {
					ref $_ eq 'HASH' && defined $_->{'ratio'} && !ref $_->{'ratio'}
						&& $_->{'ratio'} + 0 < 4.5
				} @{ $contrast->{'pairs'} };
			if (@low) {
				my $worst = $low[0];
				my $ratio = sprintf('%.2f', $worst->{'ratio'});
				my $detail = "contrast $ratio:1 below 4.5:1 on " . scalar(@low) . ' pair(s)';
				$detail .= " (foreground $worst->{'foreground'} on $worst->{'background'})"
					if defined $worst->{'foreground'} && defined $worst->{'background'};
				my $ev = $evidence->({});
				$ev->{'selector'} = $worst->{'selector'} if defined $worst->{'selector'};
				$ev->{'foreground'} = $worst->{'foreground'} if defined $worst->{'foreground'};
				$ev->{'background'} = $worst->{'background'} if defined $worst->{'background'};
				$ev->{'ratio'} = $worst->{'ratio'} + 0;
				$add->('low_contrast', $detail, scalar(@low), $ev);
			}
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

# The form payload one finding sends to the live charm review route.
sub notify_payload {
	my ($finding, %opt) = @_;
	$finding = {} unless ref $finding eq 'HASH';
	my $ev = ref $finding->{'evidence'} eq 'HASH' ? $finding->{'evidence'} : {};
	my $route = defined $opt{'route'} ? $opt{'route'}
		: ($finding->{'route'} // $finding->{'path'} // '');
	my $rule = $finding->{'rule'} // '';
	my %form = (
		title => defined $opt{'title'} ? $opt{'title'}
			: ($rule . (length $route ? " on $route" : '')),
		rule => $rule,
		route => $route,
		detail => $finding->{'detail'} // '',
		count => defined $finding->{'count'} ? int($finding->{'count'}) : 0,
		engine => $opt{'engine'} // '',
		url => $opt{'url_label'} // '',
		artifact => $ev->{'screenshot'} // $opt{'artifact'} // '',
		report => $opt{'report'} // '',
		baseline_status => $opt{'baseline_status'} // '',
		baseline_reason => $opt{'baseline_reason'} // '',
		baseline_expires => $opt{'baseline_expires'} // '',
		job => $opt{'job'} // '',
		claim_id => $opt{'claim_id'} // '',
		to => $opt{'to'} // '',
		task => $opt{'task'} // '',
		agent => $opt{'agent'} // '',
	);
	for my $k (keys %form) {
		$form{$k} = '' unless defined $form{$k} && !ref $form{$k};
		$form{$k} = "$form{$k}";
	}
	return \%form;
}

sub notify_endpoint {
	my ($url) = @_;
	$url = defined $url ? "$url" : '';
	return '' unless length $url;
	return $url if $url =~ m{/manager/intelligence/claims/charm/notify/?$};
	$url =~ s{/+$}{};
	return "$url/manager/intelligence/claims/charm/notify";
}

# Opt-in push of oracle findings to the live Manager charm review dialog.
# No URL configured (--notify-url or JAWNOS_ORACLE_NOTIFY_URL) means nothing is
# sent; isolated test/CI runs stay silent unless a caller asks.
sub notify_findings {
	my ($findings, %opt) = @_;
	my $url = defined $opt{'url'} && length $opt{'url'}
		? "$opt{'url'}"
		: ($ENV{'JAWNOS_ORACLE_NOTIFY_URL'} // '');
	unless (length $url) {
		return {
			ok => 0, skipped => 1, sent => 0, errors => [],
			reason => 'no charm notify URL (pass --notify-url or set JAWNOS_ORACLE_NOTIFY_URL)',
		};
	}
	my $endpoint = notify_endpoint($url);
	require HTTP::Tiny;
	my $cookie = defined $opt{'cookie'} && length $opt{'cookie'}
		? "$opt{'cookie'}"
		: ($ENV{'JAWNOS_ORACLE_NOTIFY_COOKIE'} // '');
	my $http = HTTP::Tiny->new(timeout => (defined $opt{'timeout'} ? $opt{'timeout'} : 5));
	my @sent;
	my @errors;
	my $limit = defined $opt{'limit'} ? int($opt{'limit'}) : 20;
	for my $f (@{ ref $findings eq 'ARRAY' ? $findings : [] }) {
		last if $limit >= 0 && @sent >= $limit;
		my $form = notify_payload($f, %opt);
		my %args = length $cookie ? (headers => { Cookie => $cookie }) : ();
		my $res = $http->post_form($endpoint, $form, \%args);
		if ($res->{'success'}) {
			push @sent, { rule => $form->{'rule'}, route => $form->{'route'} };
		}
		else {
			my $status = defined $res->{'status'} ? $res->{'status'} : '?';
			my $body = defined $res->{'content'} ? _short($res->{'content'}, 160) : '';
			push @errors, "$form->{'rule'}: HTTP $status $body";
		}
	}
	return {
		ok => (@errors ? 0 : 1),
		skipped => 0,
		sent => scalar(@sent),
		errors => \@errors,
		url => $endpoint,
	};
}

1;
