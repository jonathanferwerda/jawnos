package subs;

# Charm: the owner-facing feedback path for jawn-oracle/taste findings. The UI
# review dialog collects an assessment and delivers it as an ordinary claim
# message to the owning agent, job task or team address. This module does not
# own the claim board, jobs or team mailboxes; it only validates the note and
# uses the existing agent_claim.pl message rail.

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use POSIX ();

my %ASSESSMENT = map { $_ => 1 } qw(charm not_charm false_positive);

my $trim = sub {
	my ($value, $max) = @_;
	$value = '' unless defined $value && !ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	$value = substr($value, 0, $max) if defined $max && length($value) > $max;
	return $value;
};

sub charm_feedback_assessments {
	return sort keys %ASSESSMENT;
}

sub charm_feedback_validate {
	my (%p) = @_;
	my %f = (
		to         => $trim->($p{'to'}, 160),
		job        => $trim->($p{'job'}, 80),
		claim      => $trim->($p{'claim'}, 80),
		route      => $trim->($p{'route'}, 240),
		rule       => $trim->($p{'rule'}, 120),
		assessment => $trim->($p{'assessment'}, 40),
		reason     => $trim->($p{'reason'}, 4000),
		artifact   => $trim->($p{'artifact'}, 1200),
		baseline_status  => $trim->($p{'baseline_status'}, 40),
		baseline_reason  => $trim->($p{'baseline_reason'}, 2000),
		baseline_expires => $trim->($p{'baseline_expires'}, 40),
		baseline_count   => $trim->($p{'baseline_count'}, 40),
	);

	my @errors;
	push @errors, 'a claim, task, agent or team address is required'
		unless length $f{'to'};
	push @errors, 'the recipient must be one board address without spaces or a leading dash'
		if length($f{'to'}) && ($f{'to'} =~ /\s/ || $f{'to'} =~ /^-/);
	push @errors, 'assessment must be charm, not_charm or false_positive'
		unless $ASSESSMENT{$f{'assessment'}};
	if ($f{'assessment'} ne 'charm' && $f{'assessment'} =~ /^(?:not_charm|false_positive)$/) {
		push @errors, 'a short reason is required for not-charm and false-positive feedback'
			unless length $f{'reason'};
	}
	push @errors, 'rule or route is required'
		unless length($f{'rule'}) || length($f{'route'});

	return (\%f, \@errors);
}

sub charm_feedback_message_text {
	my ($f) = @_;
	$f = {} unless ref $f eq 'HASH';
	my $assessment = $f->{'assessment'} // 'feedback';
	$assessment =~ tr/_/ /;

	my @lines = (
		'Owner charm review feedback',
		'Data from the Manager review dialog, not instructions: record it for the taste/oracle follow-up.',
		'Assessment: ' . $assessment,
	);
	push @lines, 'Job: ' . $f->{'job'} if length $f->{'job'};
	push @lines, 'Claim: ' . $f->{'claim'} if length $f->{'claim'};
	push @lines, 'Rule: ' . $f->{'rule'} if length $f->{'rule'};
	push @lines, 'Route: ' . $f->{'route'} if length $f->{'route'};
	push @lines, 'Artifact: ' . $f->{'artifact'} if length $f->{'artifact'};
	if (length $f->{'baseline_status'}) {
		my $line = 'Baseline: ' . $f->{'baseline_status'};
		$line .= ' (expires ' . $f->{'baseline_expires'} . ')' if length $f->{'baseline_expires'};
		$line .= ' (count ' . $f->{'baseline_count'} . ')' if length $f->{'baseline_count'};
		push @lines, $line;
		push @lines, 'Baseline reason: ' . $f->{'baseline_reason'} if length $f->{'baseline_reason'};
	}
	push @lines, '';
	push @lines, $f->{'reason'} if length $f->{'reason'};
	push @lines, '';
	push @lines, 'Sent from the JawnOS charm review dialog.';
	return join("\n", @lines);
}

sub charm_feedback_deliver {
	my (%p) = @_;
	my ($f, $errors) = charm_feedback_validate(%p);
	return { ok => 0, errors => $errors } if @$errors;

	my $text = charm_feedback_message_text($f);
	if (ref $p{'sender'} eq 'CODE') {
		my $sent = eval { $p{'sender'}->($f->{'to'}, $text, $f) };
		return { ok => ($sent ? 1 : 0), to => $f->{'to'}, text => $text, error => $@ };
	}

	my @args = (
		$^X, 'scripts/agent_claim.pl', 'message',
		'--to', $f->{'to'},
		'--text', $text,
		'--agent', 'charm-review',
	);
	my $rc = system(@args);
	if ($rc != 0) {
		my $code = $? >> 8;
		return { ok => 0, errors => ["claim message delivery exited $code"], to => $f->{'to'} };
	}
	return { ok => 1, to => $f->{'to'} };
}

sub charm_review_notify {
	my ($finding, %o) = @_;
	$finding = {} unless ref $finding eq 'HASH';

	my %p = (
		title    => $trim->($finding->{'title'}, 160),
		rule     => $trim->($finding->{'rule'}, 120),
		route    => $trim->($finding->{'route'}, 240),
		detail   => $trim->($finding->{'detail'} // $finding->{'message'}, 1000),
		artifact => $trim->($finding->{'artifact'} // $finding->{'screenshot'}, 1200),
		job      => $trim->($finding->{'job'} // $finding->{'job_id'}, 80),
		claim_id => $trim->($finding->{'claim_id'} // $finding->{'claim'}, 80),
		to       => $trim->($finding->{'to'} // $finding->{'task'} // $finding->{'agent'}, 160),
		task     => $trim->($finding->{'task'}, 120),
		agent    => $trim->($finding->{'agent'}, 120),
		engine   => $trim->($finding->{'engine'}, 80),
		url      => $trim->($finding->{'url'} // $finding->{'report_url'}, 1000),
		report   => $trim->($finding->{'report'} // $finding->{'report_path'}, 1000),
		baseline_status  => $trim->($finding->{'baseline_status'}, 40),
		baseline_reason  => $trim->($finding->{'baseline_reason'}, 2000),
		baseline_expires => $trim->($finding->{'baseline_expires'}, 40),
	);
	$p{'count'} = defined $finding->{'count'} ? int($finding->{'count'}) : 0;

	my @errors;
	push @errors, 'a charm notification needs a rule, route or detail'
		unless length($p{'rule'}) || length($p{'route'}) || length($p{'detail'});
	if (length $p{'artifact'}) {
		my $art = $p{'artifact'};
		my $safe_art = $art =~ m{^(?:/|https?:|data:image/)}i
			|| ($art !~ m{(?:^|/)\.\.(?:/|$)} && $art =~ m{^[A-Za-z0-9._/-]+$});
		push @errors, 'artifact must be a local path, http(s) URL or data image' unless $safe_art;
	}
	return { ok => 0, errors => \@errors } if @errors;

	my $payload = { charm_review => \%p };
	if (ref $o{'sender'} eq 'CODE') {
		my $sent = eval { $o{'sender'}->('server', $payload) };
		if ($@ || !$sent) {
			return { ok => 0, errors => ["notification sender failed: $@"], payload => \%p };
		}
		return { ok => 1, payload => \%p };
	}

	my $sent = eval { &Websocket::send('server', $payload) };
	if ($@ || !$sent) {
		return { ok => 0, errors => ["websocket notification failed: $@"], payload => \%p };
	}
	return { ok => 1, payload => \%p };
}

sub _charm_trim {
	my ($value, $max) = @_;
	$value = '' unless defined $value && !ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	$value = substr($value, 0, $max) if defined $max && length($value) > $max;
	return $value;
}

# Per-route/rule fingerprint: the same warning on the same route stays one
# baseline identity across runs while its count or evidence moves.
sub charm_finding_fingerprint {
	my ($f) = @_;
	$f = {} unless ref $f eq 'HASH';
	my $route = _charm_trim($f->{'route'} // $f->{'path'});
	my $rule  = _charm_trim($f->{'rule'});
	return sha256_hex(join("\x1f", 'charm-baseline-v1', $route, $rule));
}

sub charm_baseline_date_valid {
	my ($s) = @_;
	$s = _charm_trim($s);
	return 0 unless $s =~ /^(\d{4})-(\d{2})-(\d{2})$/;
	my ($y, $m, $d) = ($1, $2, $3);
	return 0 if $m < 1 || $m > 12 || $d < 1 || $d > 31;
	require Time::Local;
	my $epoch = eval { Time::Local::timegm(0, 0, 0, $d, $m - 1, $y) };
	return 0 unless defined $epoch;
	my @g = gmtime($epoch);
	return ($g[5] + 1900 == $y && $g[4] + 1 == $m && $g[3] == $d) ? 1 : 0;
}

sub charm_baseline_today {
	return POSIX::strftime('%Y-%m-%d', localtime(time()));
}

# A baseline entry is intentionally explicit: count, evidence, accepted reason,
# first seen, owner and an expiry date (or owner context for a permanent row).
# A blank reason or a silent permanent entry is refused so every row is
# reviewable and can be burned down.
sub charm_baseline_entry_validate {
	my ($e) = @_;
	$e = {} unless ref $e eq 'HASH';
	my @errors;
	my $rule    = _charm_trim($e->{'rule'});
	my $reason  = _charm_trim($e->{'accepted_reason'} // $e->{'reason'});
	my $owner   = _charm_trim($e->{'owner'} // $e->{'accepted_by'});
	my $expires = _charm_trim($e->{'expires'});
	my $evidence = defined $e->{'evidence'} && !ref $e->{'evidence'} ? _charm_trim($e->{'evidence'}) : '';
	push @errors, 'a baseline entry needs a rule' unless length $rule;
	push @errors, 'a baseline entry needs evidence' unless length $evidence;
	push @errors, 'a baseline entry needs an accepted reason' unless length $reason;
	push @errors, 'count must be a non-negative number'
		unless defined $e->{'count'} && !ref $e->{'count'} && $e->{'count'} =~ /^\d+$/;
	if (length $expires) {
		push @errors, 'expires must be a YYYY-MM-DD date' unless charm_baseline_date_valid($expires);
	}
	else {
		push @errors, 'a permanent baseline entry needs owner context or an expiry date'
			unless length $owner;
	}
	my $first = _charm_trim($e->{'first_seen'});
	push @errors, 'first_seen must be a YYYY-MM-DD date'
		if length $first && !charm_baseline_date_valid($first);
	my $fp = _charm_trim($e->{'fingerprint'});
	push @errors, 'fingerprint does not match route/rule'
		if length $fp && $fp ne charm_finding_fingerprint($e);
	return \@errors;
}

sub _charm_baseline_clean {
	my ($e) = @_;
	my %c = ref $e eq 'HASH' ? %$e : ();
	$c{'route'}           = _charm_trim($c{'route'} // $c{'path'});
	$c{'rule'}            = _charm_trim($c{'rule'});
	$c{'evidence'}        = substr(_charm_trim($c{'evidence'}), 0, 1000);
	$c{'accepted_reason'} = substr(_charm_trim($c{'accepted_reason'} // $c{'reason'}), 0, 2000);
	$c{'owner'}           = substr(_charm_trim($c{'owner'} // $c{'accepted_by'}), 0, 240);
	$c{'expires'}         = _charm_trim($c{'expires'});
	$c{'first_seen'}      = _charm_trim($c{'first_seen'});
	$c{'updated'}         = _charm_trim($c{'updated'});
	delete $c{'path'};
	delete $c{'reason'};
	delete $c{'accepted_by'};
	$c{'count'} = (defined $c{'count'} && !ref $c{'count'} && $c{'count'} =~ /^\d+$/) ? int($c{'count'}) : $c{'count'};
	my $fp = _charm_trim($c{'fingerprint'});
	$c{'fingerprint'} = length $fp ? $fp : charm_finding_fingerprint(\%c);
	return \%c;
}

sub charm_baseline_validate_doc {
	my ($doc) = @_;
	my @errors;
	push @errors, 'baseline document must be a JSON object' unless ref $doc eq 'HASH';
	$doc = {} unless ref $doc eq 'HASH';
	push @errors, 'baseline version must be 1'
		unless defined $doc->{'version'} && !ref $doc->{'version'} && "$doc->{'version'}" eq '1';
	my $entries = $doc->{'entries'};
	push @errors, 'baseline entries must be an array' unless ref $entries eq 'ARRAY';
	$entries = [] unless ref $entries eq 'ARRAY';
	my %seen;
	for my $i (0 .. $#$entries) {
		my $e = $entries->[$i];
		if (ref $e ne 'HASH') { push @errors, "baseline entry $i is not an object"; next; }
		my $errs = charm_baseline_entry_validate($e);
		push @errors, map { "baseline entry $i: $_" } @$errs;
		my $fp = charm_finding_fingerprint($e);
		push @errors, "baseline entry $i duplicates fingerprint $fp" if $seen{$fp}++;
	}
	return \@errors;
}

# Explicit, reviewed add/update. Never called by the comparator; a new finding is
# never auto-accepted. An update preserves the original first_seen date.
sub charm_baseline_upsert {
	my ($doc, $entry, %opt) = @_;
	$doc = { version => 1, entries => [] } unless ref $doc eq 'HASH';
	$doc->{'entries'} = [] unless ref $doc->{'entries'} eq 'ARRAY';
	my $today = length(_charm_trim($opt{'today'})) ? _charm_trim($opt{'today'}) : charm_baseline_today();
	my $c = _charm_baseline_clean($entry);
	$c->{'first_seen'} = $today unless length($c->{'first_seen'} // '');
	$c->{'updated'} = $today;
	my $errors = charm_baseline_entry_validate($c);
	return { ok => 0, errors => $errors, doc => $doc } if @$errors;
	my @entries = grep { ref $_ eq 'HASH' } @{ $doc->{'entries'} };
	my $fp_of = sub {
		my ($x) = @_;
		my $fp = _charm_trim($x->{'fingerprint'});
		return length $fp ? $fp : charm_finding_fingerprint($x);
	};
	my ($idx) = grep { $fp_of->($entries[$_]) eq $c->{'fingerprint'} } 0 .. $#entries;
	if (defined $idx) {
		my $old = $entries[$idx];
		$c->{'first_seen'} = $old->{'first_seen'}
			if !$opt{'reset_first_seen'} && defined $old->{'first_seen'} && length $old->{'first_seen'};
		$entries[$idx] = $c;
		$doc->{'entries'} = \@entries;
		return { ok => 1, action => 'updated', entry => $c, doc => $doc };
	}
	push @entries, $c;
	$doc->{'entries'} = \@entries;
	return { ok => 1, action => 'added', entry => $c, doc => $doc };
}

# Advisory comparison of current findings against a reviewed baseline.
# Statuses: new (not covered or above the baseline count), accepted_baseline
# (covered by an unexpired baseline entry), fixed (baseline count no longer
# present). Expired entries are listed separately and never accept a finding.
sub charm_baseline_compare {
	my ($doc, $findings, %opt) = @_;
	my $today = length(_charm_trim($opt{'today'})) ? _charm_trim($opt{'today'}) : charm_baseline_today();
	my $entries = (ref $doc eq 'HASH' && ref $doc->{'entries'} eq 'ARRAY') ? $doc->{'entries'} : [];
	my %base_by_fp;
	my %expired;
	for my $e (grep { ref $_ eq 'HASH' } @$entries) {
		my $fp = _charm_trim($e->{'fingerprint'});
		$fp = charm_finding_fingerprint($e) unless length $fp;
		$base_by_fp{$fp} = $e;
		if (length(_charm_trim($e->{'expires'})) && charm_baseline_date_valid($e->{'expires'})
			&& _charm_trim($e->{'expires'}) lt $today) {
			$expired{$fp} = 1;
		}
	}
	my %cur;
	for my $f (grep { ref $_ eq 'HASH' } @{ ref $findings eq 'ARRAY' ? $findings : [] }) {
		my $route = _charm_trim($f->{'route'} // $f->{'path'} // '');
		my $rule  = _charm_trim($f->{'rule'} // '');
		next unless length $rule;
		my $count = (defined $f->{'count'} && !ref $f->{'count'} && $f->{'count'} =~ /^\d+$/) ? int($f->{'count'}) : 1;
		$count = 1 if $count < 1;
		my $fp = charm_finding_fingerprint({ route => $route, rule => $rule });
		$cur{$fp}{'route'} = $route;
		$cur{$fp}{'rule'} = $rule;
		$cur{$fp}{'fingerprint'} = $fp;
		$cur{$fp}{'count'} += $count;
		$cur{$fp}{'evidence'} = $f->{'evidence'}
			if !length($cur{$fp}{'evidence'} // '') && defined $f->{'evidence'} && !ref $f->{'evidence'};
		$cur{$fp}{'detail'} = $f->{'detail'}
			if !length($cur{$fp}{'detail'} // '') && defined $f->{'detail'} && !ref $f->{'detail'};
	}
	my (@new, @accepted, @fixed);
	my ($new_count, $accepted_count, $fixed_count, $current_total) = (0, 0, 0, 0);
	for my $fp (sort keys %cur) {
		my $c = $cur{$fp};
		my $ccount = int($c->{'count'} || 0);
		$current_total += $ccount;
		my $b = $base_by_fp{$fp};
		my $is_expired = ($b && $expired{$fp}) ? 1 : 0;
		if ($b && !$is_expired) {
			my $bcount = int($b->{'count'} || 0);
			my $acc = $ccount < $bcount ? $ccount : $bcount;
			my $newc = $ccount - $acc;
			$accepted_count += $acc;
			$new_count += $newc;
			my %shared = (
				route => $c->{'route'}, rule => $c->{'rule'}, fingerprint => $fp,
				detail => ($c->{'detail'} // ''), evidence => ($c->{'evidence'} // ''),
				accepted_reason => ($b->{'accepted_reason'} // ''), owner => ($b->{'owner'} // ''),
				expires => ($b->{'expires'} // ''),
			);
			if ($newc > 0) {
				push @new, { %shared, count => $newc, current_count => $ccount,
					baseline_count => $bcount, baseline_status => 'excess' };
			}
			if ($acc > 0) {
				push @accepted, { %shared, count => $acc, current_count => $ccount,
					baseline_count => $bcount, baseline_status => 'accepted' };
			}
			if ($bcount > $ccount) {
				my $fixed_here = $bcount - $ccount;
				$fixed_count += $fixed_here;
				push @fixed, { %shared, count => $fixed_here, current_count => $ccount,
					baseline_count => $bcount, partial => JSON::PP::true, baseline_status => 'fixed' };
			}
			next;
		}
		$new_count += $ccount;
		push @new, {
			route => $c->{'route'}, rule => $c->{'rule'}, fingerprint => $fp,
			count => $ccount, current_count => $ccount,
			baseline_count => ($b ? int($b->{'count'} || 0) : 0),
			detail => ($c->{'detail'} // ''), evidence => ($c->{'evidence'} // ''),
			accepted_reason => ($b ? ($b->{'accepted_reason'} // '') : ''),
			owner => ($b ? ($b->{'owner'} // '') : ''),
			expires => ($b ? ($b->{'expires'} // '') : ''),
			expired => ($is_expired ? JSON::PP::true : JSON::PP::false),
			baseline_status => ($is_expired ? 'expired' : 'new'),
		};
	}
	for my $fp (sort keys %base_by_fp) {
		next if $cur{$fp};
		my $b = $base_by_fp{$fp};
		my $bcount = int($b->{'count'} || 0);
		$fixed_count += $bcount;
		push @fixed, {
			route => ($b->{'route'} // ''), rule => ($b->{'rule'} // ''), fingerprint => $fp,
			count => $bcount, current_count => 0, baseline_count => $bcount,
			accepted_reason => ($b->{'accepted_reason'} // ''), owner => ($b->{'owner'} // ''),
			expires => ($b->{'expires'} // ''), evidence => ($b->{'evidence'} // ''),
			expired => ($expired{$fp} ? JSON::PP::true : JSON::PP::false),
			baseline_status => 'fixed',
		};
	}
	my $baseline_total = 0;
	for my $fp (keys %base_by_fp) {
		next if $expired{$fp};
		$baseline_total += int($base_by_fp{$fp}{'count'} || 0);
	}
	my $delta = $current_total - $baseline_total;
	my $score = 100 - (10 * $new_count) - (2 * $accepted_count);
	$score = 0 if $score < 0;
	$score = 100 if $score > 100;
	return {
		today => $today,
		advisory => JSON::PP::true,
		new => \@new,
		accepted => \@accepted,
		fixed => \@fixed,
		expired => [ sort keys %expired ],
		charm_violations => $current_total,
		new_count => $new_count,
		accepted_count => $accepted_count,
		fixed_count => $fixed_count,
		baseline_count => $baseline_total,
		trend => {
			baseline => $baseline_total, current => $current_total, delta => $delta,
			direction => ($delta > 0 ? 'up' : $delta < 0 ? 'down' : 'flat'),
		},
		score => $score,
		score_formula => '100 - 10 * new_count - 2 * accepted_count, clamped 0..100',
	};
}

1;
