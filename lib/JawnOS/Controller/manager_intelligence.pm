package Manager;

# GET /manager/intelligence
#
# The Intelligence app: the AI token ledger, the daily rollup, the house's daily
# purse, the cached provider balances and their drop chart, the evaluation
# schedule, and the Guide's rules and runtime commands. It reads the panels and
# writes only the evaluation cadence a person changes here; the cadence route is
# the only POST and it calls the same schedule arranger the app's own controls
# use, so the setting and the queue cannot drift. The window draws only the pill
# a person has open - the section is remembered in the browser and named in the
# request - and every other pill is fetched by /manager/intelligence/section when
# it is pressed, so opening the window never reads the whole ledger. The Rules
# pill's lists are read here as-is; the browser writes them back through the
# shared setting setter, so an entry the panel does not understand rides along.
use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json);

my %INTELLIGENCE_SECTION = map { $_ => 1 } qw(overview agents evaluations providers cost rules history);

# One pill's own data. The window and the section route both come through here,
# so an open pill and a reloaded pill are drawn from the same reads rather than
# from two drifting copies. Overview is the only one that needs the whole-house
# summary, and that summary needs the same short agent, evaluation and
# recent-call lists its cards show.
sub _intelligence_section_data {
	my ($section) = @_;
	$section = 'overview' unless defined $section && $INTELLIGENCE_SECTION{$section};

	if ($section eq 'overview') {
		my $agents      = eval { &subs::intelligence_agents() } || [];
		my $evaluations = eval { &subs::intelligence_evaluations() } || [];
		my $recent      = eval { &subs::intelligence_recent(25) } || [];
		return {
			summary => eval { &subs::intelligence_summary($agents, $evaluations, $recent) } || {},
			recent  => $recent,
		};
	}

	if ($section eq 'agents') {
		return { agents => eval { &subs::intelligence_agents() } || [] };
	}

	if ($section eq 'evaluations') {
		return { evaluations => eval { &subs::intelligence_evaluations() } || [] };
	}

	if ($section eq 'providers') {
		return { providers => eval { &subs::intelligence_providers() } || { rows => [], total => {}, external => undef } };
	}

	if ($section eq 'cost') {
		return { ai_balance => eval { &subs::ai_balance_report() } || { rows => [] } };
	}

	if ($section eq 'rules') {
		# The Guide's two editable lists are house settings. They are read raw so
		# the Rules pill can draw every entry as a readable row; the array is passed
		# through as-is, because an entry the panel does not understand must survive
		# an edit or a delete somewhere else.
		my $rules_raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_rules', device => 'all' }) } || '';
		my $rules = eval { decode_json($rules_raw) } || [];
		$rules = [] unless ref $rules eq 'ARRAY';
		my $verbs_raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_verbs', device => 'all' }) } || '';
		my $verbs = eval { decode_json($verbs_raw) } || [];
		$verbs = [] unless ref $verbs eq 'ARRAY';
		return { rules => $rules, verbs => $verbs };
	}

	my %history;
	foreach my $range (qw(24h 7d 30d 90d 1y all)) {
		$history{$range} = eval { &subs::intelligence_history($range) }
			|| { range => $range, days => [], totals => { tokens => 0, calls => 0 } };
	}
	return { history => \%history };
}

sub action_92001 {
	my $c = shift;
	my $section = $c->param('section') // '';
	$section = 'overview' unless $INTELLIGENCE_SECTION{$section};
	my $data = _intelligence_section_data($section);

	my $content = $c->render_to_string(
		template => 'apps/intelligence',
		intel => $data,
		active_section => $section,
		only_section => '',
	);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'intelligence',
		title => 'Intelligence',
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(json => { window => $contents });
}

# GET /manager/intelligence/section
#
# One pill, drawn on demand when its tab is pressed. The window only carries the
# pill that was open, so pressing another pill (or the one already open) asks
# here for that pill alone. The answer is the pill's own HTML, not a window, and
# the browser swaps it into the section it already has.
sub action_92006 {
	my $c = shift;
	my $section = $c->param('section') // '';
	return $c->render(text => '', status => 400) unless $INTELLIGENCE_SECTION{$section};
	my $data = _intelligence_section_data($section);
	$c->render(text => $c->render_to_string(
		template => 'apps/intelligence',
		intel => $data,
		only_section => $section,
		active_section => $section,
	));
}

# POST /manager/intelligence/cadence
#
# Change one scope's frequency from the Evaluations table. The setting is the
# wish and the schedule is the mechanism, so this saves the weekdays (when the
# request carries them), applies the cadence and answers with what now exists
# rather than what was asked for. One request means a weekday change cannot be
# saved without the cron being rebuilt from it.
sub action_92002 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app')) || '__president';
	my $cadence = $c->param('cadence');
	$cadence = 'off' unless defined $cadence && length $cadence;
	my $days_param = $c->param('days');
	my $write_error;
	my $write_value;
	if (defined $days_param) {
		my %seen;
		my @keep = sort { $a <=> $b } grep { !$seen{$_}++ } grep { /^[0-6]$/ } split /,/, $days_param;
		$write_value = @keep ? join(',', @keep) : 'none';
		# Read the setting back before arranging the schedule. A failed write must
		# stop here: applying the cadence against the old days is exactly the drift
		# the single request exists to prevent.
		my $saved = eval {
			&subs::setting_setter({ app => $app, setting => 'nightly_evaluation_days', value => $write_value });
			&subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days' });
		};
		if ($@ || !defined $saved) { $write_error = 'Could not save the evaluation days.'; }
		else {
			my @saved = sort { $a <=> $b } grep { /^[0-6]$/ } split /,/, $saved;
			my $saved_value = @saved ? join(',', @saved) : 'none';
			$write_error = 'Could not save the evaluation days.' unless $saved_value eq $write_value;
		}
	}
	# The days answer is the normalised wish the row should show: a blank legacy
	# value is every day, and the literal none is no day at all.
	my $current_days = eval { &subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days' }) };
	my $none = (defined $current_days && $current_days =~ /^\s*none\s*$/i) ? 1 : 0;
	my @shown = $none ? () : sort { $a <=> $b } grep { /^[0-6]$/ } split /,/, (defined $current_days ? $current_days : '');
	@shown = ( 0 .. 6 ) unless $none || @shown;
	my $days_answer = @shown ? join(',', @shown) : 'none';
	if ($write_error) {
		$c->render(json => {
			ok      => 0,
			error   => $write_error,
			app     => $app,
			cadence => &subs::evaluation_cadence($app),
			days    => $days_answer,
		});
		return;
	}
	my $schedule = &subs::evaluation_cadence_apply($app, $cadence);
	# After applying, the stored days are the ones the fresh schedule read.
	my $after = eval { &subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days' }) };
	my $after_none = (defined $after && $after =~ /^\s*none\s*$/i) ? 1 : 0;
	my @after_days = $after_none ? () : sort { $a <=> $b } grep { /^[0-6]$/ } split /,/, (defined $after ? $after : '');
	@after_days = ( 0 .. 6 ) unless $after_none || @after_days;
	$c->render(json => {
		ok       => 'yes',
		app      => $app,
		cadence  => &subs::evaluation_cadence($app),
		days     => (@after_days ? join(',', @after_days) : 'none'),
		next_run => $schedule ? $schedule->{'next_run'} : undef,
	});
}

# POST /manager/intelligence/spread
#
# The Evaluations panel's Spread button: give every timed scope its own slot
# across the week, the month and the quiet window. The domain writes the
# settings and rebuilds each scope's Minion schedule, so the answer is a count
# rather than a second read: the window the button runs in refreshes itself.
sub action_92003 {
	my $c = shift;
	my $result = eval { &subs::intelligence_spread() };
	if ($@) {
		$c->render(json => { ok => 0, error => &subs::ui('Could not spread the evaluations.') });
		return;
	}
	my $n = (ref $result eq 'HASH' && defined $result->{'spread'}) ? $result->{'spread'} : 0;
	$c->render(json => {
		ok      => 'yes',
		spread  => $n,
		summary => &subs::ui('Spread') . ' ' . $n . ' ' . &subs::ui('evaluations'),
	});
}

# GET /manager/intelligence/cost_period
#
# One period of the Cost pill's Balance drop chart, drawn when its arrows step
# away from now. A past period comes from the stored samples; a future one is
# projected from the same history's burn rate, so it is a runway rather than a
# reading. The plot HTML is rendered from the same partial the pill includes, so
# the arrows change the period without duplicating the chart's markup.
sub action_92005 {
	my $c = shift;
	my $provider = $c->param('provider') // '';
	my $window = $c->param('window') // '1d';
	my $offset = $c->param('offset');
	$offset = 0 unless defined $offset && $offset =~ /^-?\d+$/;
	$offset = -400 if $offset < -400;
	$offset = 400 if $offset > 400;
	$offset += 0;
	my $chart = &subs::ai_balance_chart(&subs::ai_balance_report(), undef, $offset);
	my ($series) = grep { ($_->{'provider'} || '') eq $provider } @{ $chart->{'series'} || [] };
	return $c->render(json => { ok => 0, error => 'provider not charted' }) unless $series;
	my $wd = $series->{'windows'}->{$window};
	return $c->render(json => { ok => 0, error => 'window not charted' }) unless $wd;
	my $html = $c->render_to_string(
		template => 'apps/intelligence/cost_plot',
		series => $series,
		window => $window,
		wd => $wd,
		series_currency => ($series->{'currency'} || $chart->{'base'} || ''),
		window_label => { '1h' => 'configure.last_hour', '1d' => 'configure.last_day', '1w' => 'configure.last_week', '1m' => 'configure.last_month', '1y' => 'configure.last_year' },
		hidden => 0,
	);
	$c->render(json => {
		ok => 1,
		provider => $provider,
		window => $window,
		offset => $offset,
		label => ($wd->{'period_label'} || ''),
		projected => ($wd->{'projected'} ? 1 : 0),
		can_prev => ($wd->{'can_prev'} ? 1 : 0),
		can_next => ($wd->{'can_next'} ? 1 : 0),
		html => $html,
	});
}

# POST /manager/intelligence/balance_source
#
# Where the Cost pill reads the Ollama balance: its local daemon (which keeps no
# balance) or the ollama.com account. The choice is one house setting, so the
# laptop, phone and tablet open the same view. A manual read here counts as the
# house reading: it is captured into the shared, synced balance row, so the same
# balance reaches every machine, phone included. The periodic reader is elected
# by Crew; this fills the row now instead of waiting for that reader's next tick.
sub action_92007 {
	my $c = shift;
	my $source = $c->param('source') // '';
	$source = ($source eq 'cloud') ? 'cloud' : 'local';
	my $saved = eval {
		&subs::setting_setter({ app => '__president', setting => 'ai_ollama_source', device => 'all', value => $source });
		&subs::setting_grabber({ app => '__president', setting => 'ai_ollama_source', device => 'all' });
	};
	$saved =~ s/^\s*"(.*)"\s*$/$1/s if defined $saved;
	if ($@ || !defined $saved || $saved ne $source) {
		$c->render(json => { ok => 0, error => &subs::ui('Could not save the Ollama balance source.') });
		return;
	}
	eval { &subs::ai_balance_capture() };
	my $report = &subs::ai_balance_report();
	$c->render(json => { ok => 1, source => $source, at => $report->{'at'} });
}

1;
