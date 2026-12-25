package subs;

# Charm: the owner-facing feedback path for jawn-oracle/taste findings. The UI
# review dialog collects an assessment and delivers it as an ordinary claim
# message to the owning agent, job task or team address. This module does not
# own the claim board, jobs or team mailboxes; it only validates the note and
# uses the existing agent_claim.pl message rail.

use strict;
use warnings;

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

1;
