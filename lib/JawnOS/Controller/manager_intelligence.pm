#!/usr/bin/perl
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

my %INTELLIGENCE_SECTION = map { $_ => 1 } qw(overview agents evaluations providers cost rules history guide);

# The Guide pill: the same persona/voice/cast reads the Health window used to
# build, gathered here so the section route and the window draw one copy. It is
# deliberately not behind the health media padlock: the Guide is house
# configuration, and the persona's own grant check (the_jawn_may) is the
# boundary on every write.
sub _intelligence_guide_data {
	my ($c) = @_;
	my $persona_state = _health_persona_state();
	my $voice_state   = _health_voice_state();
	my $character     = _health_guide_character();
	my $style         = &subs::guide_character_style();
	my $partial       = &subs::guide_character_partial($character, $style);
	my $data          = &subs::guide_character_data($character, $style);
	my $face_html = '';
	if (ref $c) {
		$face_html = eval {
			$c->render_to_string(
				template => $partial,
				($data && $partial eq 'persona/character') ? (character => $data) : ()
			);
		} || '';
	}
	my $speaking = eval { &subs::the_jawn_speaking_persona({ character => $character }) } || {};
	return {
		persona              => $persona_state->{'persona'},
		persona_versions     => $persona_state->{'versions'},
		persona_active_uuid  => $persona_state->{'active_uuid'},
		persona_mood         => $persona_state->{'mood'},
		persona_doing        => $persona_state->{'doing'},
		persona_grants       => _health_persona_grants_view(_health_persona_principal()),
		persona_principal    => _health_persona_principal(),
		guide_monitor        => _health_guide_monitor(),
		voice_ready          => $voice_state->{'ready'},
		voice_why            => $voice_state->{'why'},
		voice_look           => $voice_state->{'look'},
		voice_profiles       => $voice_state->{'profiles'},
		eye_tracking         => _health_eye_tracking_on(),
		face_tracking        => _health_face_tracking_on(),
		camera_shutter       => _health_camera_shutter_on(),
		eye_click            => _health_eye_click_on(),
		eye_pointer          => _health_eye_pointer_on(),
		eye_edge             => _health_eye_edge_on(),
		eye_drag             => _health_eye_drag_on(),
		eye_right_click      => _health_eye_right_click_on(),
		face_profiles        => _health_face_profiles(),
		subjects             => _health_subjects(),
		guide_character      => $character,
		guide_character_style => $style,
		guide_character_has_semi => &subs::guide_character_has_semi($character),
		guide_character_has_realistic => &subs::guide_character_has_realistic($character),
		guide_characters     => &subs::guide_characters_list(),
		guide_character_styles => &subs::guide_character_styles_list(),
		guide_character_transition => &subs::guide_character_transition(),
		guide_character_transitions => &subs::guide_character_transitions_list(),
		guide_character_relocate_transition => &subs::guide_character_relocate_transition() ? 1 : 0,
		guide_shuffle_minutes => &subs::guide_character_shuffle_minutes_list(),
		guide_shuffle_minutes_value => &subs::guide_character_shuffle_minutes(),
		guide_face_html      => $face_html,
		guide_speaking_name  => (ref $speaking eq 'HASH' && defined $speaking->{'name'} && !ref $speaking->{'name'}) ? $speaking->{'name'} : undef,
		guide_character_role => (ref $speaking eq 'HASH' && defined $speaking->{'role'} && !ref $speaking->{'role'}) ? $speaking->{'role'} : '',
		guide_app_hosts_on   => (&subs::guide_app_hosts_enabled() ? 1 : 0),
		guide_weather_clothes => _health_guide_weather_clothes_on(),
		guide_env_pad        => _health_guide_env_pad_on(),
		guide_camera_feedback => _health_guide_camera_feedback_on(),
		guide_gestures_watch  => _health_guide_gestures_watch_on(),
		guide_mirror_strength => _health_guide_mirror_strength(),
		guide_gestures        => &subs::guide_gestures_read(),
		thejawn_companion    => _health_thejawn_companion_on(),
		thejawn_companion_size => _health_thejawn_companion_size(),
	};
}

# One pill's own data. The window and the section route both come through here,
# so an open pill and a reloaded pill are drawn from the same reads rather than
# from two drifting copies. Overview is the only one that needs the whole-house
# summary, and that summary needs the same short agent, evaluation and
# recent-call lists its cards show.
sub _intelligence_section_data {
	my ($section, $c) = @_;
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
		return {
			agents => eval { &subs::intelligence_agents() } || [],
			
				
		};
	}

	if ($section eq 'evaluations') {
		return { evaluations => eval { &subs::intelligence_evaluations() } || [] };
	}

	if ($section eq 'providers') {
		return { providers => eval { &subs::intelligence_providers() } || { rows => [], total => {}, external => undef } };
	}

	if ($section eq 'cost') {
		return {
			ai_balance => eval { &subs::ai_balance_report() } || { rows => [] },
			ai_subscription => eval { &subs::ai_subscription_report() } || {},
		};
	}

	if ($section eq 'guide') {
		return _intelligence_guide_data($c);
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
	my $data = _intelligence_section_data($section, $c);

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

# Rendered board HTML keyed by the board signature (and house language): the
# poll sends the signature it already holds, so an unchanged board answers with
# the signature alone and never renders, and a changed board draws once per
# worker instead of once per poll.
my %_claim_board_html;
my @_claim_board_html_order;

# GET /manager/intelligence/claims
#
# The Agents pill's claim board, for the live refresh its open page polls. The
# answer is the board's own HTML plus the signature it was drawn from, so an
# unchanged board costs the page a tiny request and stores nothing, while a
# changed one replaces the chart in place with no scroll or tab jump.
sub action_92010 {
	my $c = shift;
	my $sig_param = $c->param('sig');
	my $want = defined $sig_param && !ref $sig_param ? "$sig_param" : '';
	my $board = eval { &subs::intelligence_claim_board(live => 1, prefer_cache => 1) }
		|| { ok => 0, error => 'The claim board could not be read.' };
	my $sig = $board->{'signature'} || '';
	my $ok = ($board->{'ok'} ? 1 : 0);
	if (length $want && $want eq $sig) {
		return $c->render(json => {
			ok => $ok,
			signature => $sig,
			changed => 0,
		});
	}
	my $lang = eval { &subs::language() } || '';
	my $key = $sig . '|' . $lang;
	my $html = $_claim_board_html{$key};
	if (!defined $html) {
		$html = $c->render_to_string(
			template => 'apps/intelligence/claim_board',
			board => $board,
		);
		$_claim_board_html{$key} = $html;
		push @_claim_board_html_order, $key;
		while (@_claim_board_html_order > 4) {
			my $old = shift @_claim_board_html_order;
			delete $_claim_board_html{$old} unless $old eq $key;
		}
	}
	$c->render(json => {
		ok => $ok,
		signature => $sig,
		changed => 1,
		html => $html,
	});
}

# GET /manager/intelligence/claims/job
#
# One Roadmap job and its slice tree, for the IDE Claims detail drawer. Read
# only: the job script owns the files and lock. The answer is the rendered
# partial plus the id, so the drawer can keep its selection across a poll.
sub action_92015 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $detail = eval { &subs::intelligence_claim_job($id) }
		|| { ok => 0, error => 'The job could not be read.' };
	my $html = '';
	if ($detail->{'ok'}) {
		$html = eval { $c->render_to_string(
			template => 'apps/intelligence/claim_job',
			job => $detail->{'job'},
			ancestors => ($detail->{'ancestors'} || []),
			depth => $detail->{'depth'},
		) } || '';
	}
	$c->render(json => {
		ok => ($detail->{'ok'} ? 1 : 0),
		id => ($detail->{'id'} // $id),
		html => $html,
		($detail->{'error'} ? (error => $detail->{'error'}) : ()),
	}, status => ($detail->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/decompose
#
# Ask the coding-assistant role for child slices of one Roadmap job and return a
# preview. Nothing is written until the person accepts the preview through
# /manager/intelligence/claims/decompose/accept.
sub action_92016 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $max = $c->param('max');
	my $ans = eval {
		&subs::intelligence_claim_job_decompose($id, (defined $max ? (max => $max) : ()))
	} || { ok => 0, error => 'The decomposition could not be read.' };
	if (!$ans->{'ok'}) {
		$c->render(json => {
			ok => 0,
			id => ($ans->{'id'} // $id),
			error => ($ans->{'error'} // 'The decomposition could not be read.'),
		}, status => 400);
		return;
	}
	my $html = eval {
		$c->render_to_string(
			template => 'apps/intelligence/claim_job_proposal',
			job_id => $ans->{'id'},
			slices => $ans->{'slices'},
		)
	} || '';
	$c->render(json => {
		ok => 1,
		id => $ans->{'id'},
		slices => $ans->{'slices'},
		html => $html,
	});
}

# POST /manager/intelligence/claims/decompose/accept
#
# Post the slices the person ticked in the preview as children of the job. The
# domain re-validates and posts through agent_jobs.pl; existing children are
# skipped, so a double click cannot duplicate the tree.
sub action_92017 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $raw = $c->param('slices') // '';
	my $slices = eval { decode_json($raw) };
	unless (ref $slices eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'slices must be a JSON list' }, status => 400);
		return;
	}
	my $res = eval { &subs::intelligence_claim_slices_post($id, $slices, agent => 'model-decompose') }
		|| { ok => 0, error => 'The slices could not be added.' };
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($res->{'ok'} ? 1 : 0),
		id => ($res->{'id'} // $id),
		posted => ($res->{'posted'} || []),
		skipped => ($res->{'skipped'} || []),
		failed => ($res->{'failed'} || []),
		($res->{'error'} ? (error => $res->{'error'}) : ()),
	}, status => ($res->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/prompt
#
# Build the reviewable prompt for one Roadmap slice. Starts nothing and writes
# nothing; the person may edit the text before starting a coding thread.
sub action_92018 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $ans = eval { &subs::intelligence_claim_prompt($id) }
		|| { ok => 0, error => 'The prompt could not be built.' };
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		id => ($ans->{'id'} // $id),
		prompt => ($ans->{'prompt'} // ''),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/thread
#
# Start one coding thread for a slice through the existing heal path: the domain
# resolves the host, copies config from the source conversation, enqueues or
# forwards, links the job, stores the prompt and moves it to planning. An
# existing slice thread is returned without starting another run.
sub action_92019 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my %opts;
	my $prompt = $c->param('prompt');
	$opts{'prompt'} = $prompt if defined $prompt && length $prompt;
	my $source = $c->param('source') // '';
	$source =~ s/[^A-Za-z0-9_-]//g;
	$opts{'source'} = $source if length $source;
	my $host = $c->param('host') // '';
	$host =~ s/^\s+|\s+$//g;
	$opts{'host'} = $host if length $host;
	my $team = $c->param('team') // '';
	$team =~ s/[^A-Za-z0-9_-]//g;
	$opts{'team'} = $team if length $team;
	my $team_prompt = $c->param('team_prompt');
	$opts{'team_prompt'} = $team_prompt if defined $team_prompt && !ref $team_prompt && length $team_prompt;
	my %config;
	for my $key (qw(model thinking thinking_level folder access auto_approve)) {
		my $value = $c->param($key);
		$config{$key} = $value if defined $value;
	}
	$opts{'config'} = \%config if scalar keys %config;
	my $ans = eval { &subs::intelligence_claim_thread_start($id, %opts) }
		|| { ok => 0, error => 'The coding thread could not be started.' };
	if ($ans->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		id => ($ans->{'id'} // $id),
		conversation => ($ans->{'conversation'} // ''),
		host => ($ans->{'host'} // 'local'),
		run => ($ans->{'run'} // ''),
		queued => ($ans->{'queued'} ? 1 : 0),
		existing => ($ans->{'existing'} ? 1 : 0),
		($ans->{'team'} ? (team => $ans->{'team'}) : ()),
		($ans->{'warning'} ? (warning => $ans->{'warning'}) : ()),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/ready
#
# Return the direct child slices that may start now (dependencies done, no
# active path overlap), each with a reviewable prompt; blocked children carry
# their reasons. Starts nothing.
sub action_92020 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $ans = eval { &subs::intelligence_claim_ready_slices($id) }
		|| { ok => 0, error => 'The ready slices could not be read.' };
	if (!$ans->{'ok'}) {
		$c->render(json => {
			ok => 0, id => ($ans->{'id'} // $id),
			error => ($ans->{'error'} // 'The ready slices could not be read.'),
		}, status => 400);
		return;
	}
	my $html = eval {
		$c->render_to_string(
			template => 'apps/intelligence/claim_job_ready',
			job_id => $ans->{'id'},
			ready => $ans->{'ready'},
			blocked => $ans->{'blocked'},
		)
	} || '';
	$c->render(json => {
		ok => 1, id => $ans->{'id'},
		ready => ($ans->{'ready'} || []), blocked => ($ans->{'blocked'} || []),
		html => $html,
	});
}

# POST /manager/intelligence/claims/ready/start
#
# Start the selected ready slices with their reviewed prompts. The domain posts
# each through the thread path and re-checks the gate, so a dependency or path
# overlap created by an earlier slice in the same batch still blocks the later.
sub action_92021 {
	my $c = shift;
	my $id = $c->param('id') // '';
	my $raw = $c->param('slices') // '';
	my $slices = eval { decode_json($raw) };
	unless (ref $slices eq 'ARRAY') {
		$c->render(json => { ok => 0, error => 'slices must be a JSON list' }, status => 400);
		return;
	}
	my %opts;
	my $source = $c->param('source') // '';
	$source =~ s/[^A-Za-z0-9_-]//g;
	$opts{'source'} = $source if length $source;
	my $host = $c->param('host') // '';
	$host =~ s/^\s+|\s+$//g;
	$opts{'host'} = $host if length $host;
	my $team = $c->param('team') // '';
	$team =~ s/[^A-Za-z0-9_-]//g;
	$opts{'team'} = $team if length $team;
	my $team_prompt = $c->param('team_prompt');
	$opts{'team_prompt'} = $team_prompt if defined $team_prompt && !ref $team_prompt && length $team_prompt;
	my %config;
	for my $key (qw(model thinking thinking_level folder access auto_approve)) {
		my $value = $c->param($key);
		$config{$key} = $value if defined $value;
	}
	$opts{'config'} = \%config if scalar keys %config;
	my $ans = eval { &subs::intelligence_claim_ready_start($id, $slices, %opts) }
		|| { ok => 0, error => 'The ready slices could not be started.' };
	my $started = ref $ans->{'started'} eq 'ARRAY' ? $ans->{'started'} : [];
	if (@$started) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		id => ($ans->{'id'} // $id),
		started => $started,
		failed => ($ans->{'failed'} || []),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/feedback
#
# The owner's assessment from a charm/Oracle review dialog. It is delivered as
# an ordinary claim message to the owning agent, job task or team address; this
# route does not own the board or write a second feedback store.
sub action_92022 {
	my $c = shift;
	my %p = map { $_ => ($c->param($_) // '') }
		qw(to job claim route rule assessment reason artifact baseline_status baseline_reason baseline_expires baseline_count);
	my $res = eval { &subs::charm_feedback_deliver(%p) };
	$res = { ok => 0, errors => ['feedback could not be delivered'] }
		unless ref $res eq 'HASH';
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => { ok => 1, to => ($res->{'to'} // $p{'to'}) });
		return;
	}
	$c->render(json => {
		ok => 0,
		errors => ($res->{'errors'} || []),
		($res->{'error'} ? (error => $res->{'error'}) : ()),
	}, status => 400);
}

# POST /manager/intelligence/claims/charm/notify
#
# Raise a live charm/Oracle review notification. The websocket push opens the
# review dialog in open Manager tabs; feedback delivery stays on the feedback route.
sub action_92023 {
	my $c = shift;
	my %p = map { $_ => ($c->param($_) // '') }
		qw(title rule route detail count artifact job claim_id to task agent engine url report baseline_status baseline_reason baseline_expires);
	my $res = eval { &subs::charm_review_notify(\%p) };
	$res = { ok => 0, errors => ['charm notification could not be raised'] }
		unless ref $res eq 'HASH';
	if ($res->{'ok'}) {
		$c->render(json => { ok => 1 });
		return;
	}
	$c->render(json => {
		ok => 0,
		errors => ($res->{'errors'} || []),
	}, status => 400);
}

# POST /manager/intelligence/claims/link
#
# Link a Prompt-to-Agent conversation to its slice after the person pressed
# Enter. The coding chat already queued the run; this only records the thread
# and host, stores the prompt and moves the slice to planning, then nudges the
# board so View Agent replaces Send/Prompt.
sub action_92028 {
	my $c = shift;
	my $id = _claims_team_trim($c->param('id'));
	my $conversation = _claims_team_trim($c->param('conversation'));
	my $host = _claims_team_trim($c->param('host'));
	my $prompt = $c->param('prompt');
	my %opts = (conversation => $conversation);
	$opts{'host'} = $host if length $host;
	$opts{'prompt'} = $prompt if defined $prompt && length $prompt;
	my $ans = eval { &subs::intelligence_claim_thread_link($id, %opts) }
		|| { ok => 0, error => 'The slice thread could not be linked.' };
	if ($ans->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		id => ($ans->{'id'} // $id),
		conversation => ($ans->{'conversation'} // ''),
		host => ($ans->{'host'} // 'local'),
		linked => ($ans->{'linked'} ? 1 : 0),
		existing => ($ans->{'existing'} ? 1 : 0),
		($ans->{'warning'} ? (warning => $ans->{'warning'}) : ()),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# The shared claims board common dir for the Teams drag/drop routes, resolved
# the same way the claim board reads it.
sub _claims_team_common {
	my ($rc, $root) = &subs::land_queue_git('rev-parse', '--show-toplevel');
	$root =~ s/\s+$// if defined $root;
	return '' unless $rc == 0 && defined $root && length $root;
	my $common = &subs::claim_message_common_dir($root);
	return defined $common ? $common : '';
}

sub _claims_team_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

# A Teams-board action belongs on the machine that owns the claim board. A
# laptop whose checkout has no claim files draws the board relayed from its
# coding host, so a local write (Add team, Add worker, move, delete, Play,
# report) would create files the relayed board never shows. When this checkout
# does not own the board, forward the action with its form parameters to the
# host's signed /manager/agent/host/claims route, which runs the same controller
# action there with no_relay so it never bounces back. Returns 1 when the peer
# answered and its JSON has been rendered.
sub _claims_team_forward {
	my ($c, $op) = @_;
	return 0 if $c->param('no_relay');
	my $host = eval { &subs::intelligence_claim_remote_host() } || '';
	return 0 unless length $host;
	my %form;
	my @pairs = @{ $c->req->params->pairs || [] };
	for (my $i = 0; $i + 1 < @pairs; $i += 2) {
		my ($k, $v) = ($pairs[$i], $pairs[$i + 1]);
		next unless defined $k && length $k;
		next if $k eq 'op' || $k eq 'signatorial' || $k eq 'no_relay';
		$form{$k} = defined $v ? "$v" : '';
	}
	$form{'op'} = $op;
	$form{'no_relay'} = 1;
	# The board host answers claims ops under flock + a full messages-dir
	# scan; under house congestion that regularly exceeds the relay's 10s
	# default inactivity timeout, which rendered as a spurious 400
	# ("the claim board host did not answer") on peer machines (laptop,
	# 2026-12-31, job 00001000). Wait for the host instead.
	# connect_timeout too: Mojo::UserAgent's 10s connect default outlived the
	# inactivity/request raises and still 400ed at ~10s on a saturated board
	# host (QA box v0.1.8599, job 00001341).
	my $reply = eval { &subs::agent_host_forward($host, 'post', '/manager/agent/host/claims', \%form, { connect_timeout => 30, inactivity_timeout => 60, request_timeout => 120 }) };
	my $ans;
	if (ref $reply eq 'HASH' && exists $reply->{'ok'}) {
		$ans = $reply;
	}
	elsif (ref $reply eq 'HASH' && length($reply->{'error'} // '')) {
		$ans = { ok => 0, error => $reply->{'error'} };
		# The cause is a short class token from agent_host_forward (never raw
		# transport text); keep only word characters so the log cannot carry a
		# URL, host or ticket (review note).
		my $cause = $reply->{'cause'} // '';
		$cause =~ s/[^A-Za-z0-9_]//g;
		$cause = substr($cause, 0, 40) if length($cause) > 40;
		eval {
			$c->app->log->warn('claims relay ' . $op . ' to ' . $host . ' failed: ' . $reply->{'error'} . (length $cause ? ' [' . $cause . ']' : ''));
		};
	}
	else {
		$ans = { ok => 0, error => 'the claim board host did not answer' };
	}
	$c->render(json => $ans, status => ($ans->{'ok'} ? 200 : 400));
	return 1;
}

# POST /manager/intelligence/claims/team/assign
#
# Conscript a parked peasant into a team (peasantry -> team). The domain owns
# the pool/roster rules, the 30-minute lease and the join note; this route only
# forwards the drag/drop action and nudges open board pages to refresh.
sub action_92024 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_assign');
	my $agent = _claims_team_trim($c->param('agent'));
	my $team  = _claims_team_trim($c->param('team') // $c->param('id'));
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	unless (length $agent && length $team) {
		$c->render(json => { ok => 0, error => 'assign wants an agent and a team' }, status => 400);
		return;
	}
	my $from = _claims_team_trim($c->param('from') // $c->param('actor'));
	my $leader = _claims_team_trim($c->param('leader'));
	my $n = $c->param('notify');
	my $notify = (defined $n && "$n" =~ /^(?:0|false|no|off)$/i) ? 0 : 1;
	my ($res, $err) = eval {
		&subs::agent_peasant_take($common, $agent, $team,
			from => (length $from ? $from : 'board'),
			(length $leader ? (leader => $leader) : ()),
			notify => $notify)
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res) {
		$c->render(json => { ok => 0, error => ($err || 'could not conscript the worker') }, status => 400);
		return;
	}
	my $ok = !defined $err || !length $err;
	eval { &Websocket::send('server', { agent_claims => 'changed' }) } if $ok;
	$c->render(json => {
		ok => ($ok ? 1 : 0),
		agent => $agent, team => $team,
		peasant => $res->{'peasant'},
		roster => $res->{'team'},
		notified => $res->{'notified'},
		($res->{'notice'} ? (notice => $res->{'notice'}) : ()),
		($ok ? () : (error => $err)),
	}, status => ($ok ? 200 : 400));
}

# POST /manager/intelligence/claims/team/return
#
# Return a worker from its team to the peasantry pool (team -> peasantry).
sub action_92025 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_return');
	my $agent = _claims_team_trim($c->param('agent'));
	my $team  = _claims_team_trim($c->param('team') // $c->param('from_team'));
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	unless (length $agent) {
		$c->render(json => { ok => 0, error => 'return wants an agent' }, status => 400);
		return;
	}
	my ($res, $err) = eval {
		&subs::agent_peasant_return($common, $agent, (length $team ? (team => $team) : ()))
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res) {
		$c->render(json => { ok => 0, error => ($err || 'could not return the worker') }, status => 400);
		return;
	}
	my $ok = !defined $err || !length $err;
	eval { &Websocket::send('server', { agent_claims => 'changed' }) } if $ok;
	$c->render(json => {
		ok => ($ok ? 1 : 0),
		agent => $agent,
		peasant => $res->{'peasant'},
		($res->{'notice'} ? (notice => $res->{'notice'}) : ()),
		($ok ? () : (error => $err)),
	}, status => ($ok ? 200 : 400));
}

# POST /manager/intelligence/claims/team/move
#
# Drag a worker to another team or back to the peasantry in one step; the
# target may be a team id or the word peasantry/pool/idle. A refusal leaves the
# worker on its old team untouched.
sub action_92026 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_move');
	my $agent = _claims_team_trim($c->param('agent'));
	my $to    = _claims_team_trim($c->param('to') // $c->param('team') // $c->param('id'));
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	unless (length $agent && length $to) {
		$c->render(json => { ok => 0, error => 'move wants an agent and a target' }, status => 400);
		return;
	}
	my $from = _claims_team_trim($c->param('from') // $c->param('actor'));
	my $leader = _claims_team_trim($c->param('leader'));
	my $n = $c->param('notify');
	my $notify = (defined $n && "$n" =~ /^(?:0|false|no|off)$/i) ? 0 : 1;
	my ($res, $err) = eval {
		&subs::agent_peasant_move($common, $agent, $to,
			from => (length $from ? $from : 'board'),
			(length $leader ? (leader => $leader) : ()),
			notify => $notify)
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res) {
		$c->render(json => { ok => 0, error => ($err || 'could not move the worker') }, status => 400);
		return;
	}
	my $ok = !defined $err || !length $err;
	eval { &Websocket::send('server', { agent_claims => 'changed' }) } if $ok;
	$c->render(json => {
		ok => ($ok ? 1 : 0),
		agent => $agent, to => $to,
		peasant => $res->{'peasant'},
		roster => $res->{'team'},
		from_team => $res->{'from_team'},
		notified => $res->{'notified'},
		($res->{'notice'} ? (notice => $res->{'notice'}) : ()),
		($ok ? () : (error => $err)),
	}, status => ($ok ? 200 : 400));
}

# POST /manager/intelligence/claims/team/leader
#
# Designate a team member as leader from the board; the roster helper transfers
# the role from any previous leader.
sub action_92027 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_leader');
	my $team  = _claims_team_trim($c->param('team') // $c->param('id'));
	my $agent = _claims_team_trim($c->param('agent'));
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	unless (length $team && length $agent) {
		$c->render(json => { ok => 0, error => 'leader wants a team and a member' }, status => 400);
		return;
	}
	my ($roster, $err) = eval { &subs::agent_team_set_leader($common, $team, $agent) };
	$err ||= $@ unless defined $err && length $err;
	if (!$roster || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not set the leader') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => { ok => 1, team => $team, leader => $agent, roster => $roster });
}

# POST /manager/intelligence/claims/team/create
#
# Create an empty team from the Teams board so it becomes a drag target. The
# leader is optional: a team can start leaderless and an agent takes the lead
# later. The domain owns the id sequence and roster shape; this route only
# forwards the form and nudges open board pages.
sub action_92029 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_create');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $leader   = _claims_team_trim($c->param('leader') // $c->param('agent'));
	my $id       = _claims_team_trim($c->param('team') // $c->param('id'));
	my $root_job = _claims_team_trim($c->param('root_job') // $c->param('job'));
	my $task     = _claims_team_trim($c->param('task'));
	my $thread   = _claims_team_trim($c->param('thread'));
	my $host     = _claims_team_trim($c->param('host'));
	my %a;
	if (length $leader) {
		$a{'leader'} = $leader;
		$a{'agent'}  = $leader;
	}
	$a{'id'} = $id if length $id;
	$a{'root_job'} = $root_job if length $root_job;
	$a{'task'} = $task if length $task;
	$a{'thread'} = $thread if length $thread;
	$a{'host'} = $host if length $host;
	my ($roster, $err) = eval { &subs::agent_team_create($common, %a) };
	$err ||= $@ unless defined $err && length $err;
	if (!$roster || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not create the team') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => { ok => 1, team => $roster->{'id'}, roster => $roster });
}

# POST /manager/intelligence/claims/peasant/register
#
# Park a new peasant worker in the commons from the Teams board. The domain
# resolves the character's work profile and model binding; the board shows the
# returned record on its next refresh.
sub action_92030 {
	my $c = shift;
	return if _claims_team_forward($c, 'peasant_register');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $agent = _claims_team_trim($c->param('agent'));
	unless (length $agent) {
		$c->render(json => { ok => 0, error => 'add worker wants an agent' }, status => 400);
		return;
	}
	my %a = (agent => $agent);
	for my $k (qw(character model model_reason thread host capabilities note)) {
		my $v = _claims_team_trim($c->param($k));
		$a{$k} = $v if length $v;
	}
	my $ttl = _claims_team_trim($c->param('ttl'));
	$a{'ttl'} = int($ttl) if length $ttl && $ttl =~ /^\d+$/ && int($ttl) > 0;
	my ($rec, $err) = eval { &subs::agent_peasant_register($common, %a) };
	$err ||= $@ unless defined $err && length $err;
	if (!ref $rec || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not park the worker') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => {
		ok => 1, agent => $agent, peasant => $rec,
		model => $rec->{'model'}, model_reason => $rec->{'model_reason'},
		work_profile => $rec->{'work_profile'},
	});
}

# POST /manager/intelligence/claims/peasant/remove
#
# Remove an idle peasant from the commons (a busy or reserved worker is refused
# by the domain and stays where it is).
sub action_92033 {
	my $c = shift;
	return if _claims_team_forward($c, 'peasant_remove');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $agent = _claims_team_trim($c->param('agent'));
	unless (length $agent) {
		$c->render(json => { ok => 0, error => 'remove worker wants an agent' }, status => 400);
		return;
	}
	my ($rec, $err) = eval { &subs::agent_peasant_remove($common, $agent) };
	$err ||= $@ unless defined $err && length $err;
	if (!ref $rec || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not remove the worker') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => { ok => 1, agent => $agent, peasant => $rec });
}

# POST /manager/intelligence/claims/team/delete
#
# Delete an empty team from the Teams board; a team with members is refused so
# deleting a lane cannot drop working agents.
sub action_92032 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_delete');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'delete team wants a team id' }, status => 400);
		return;
	}
	my ($roster, $err) = eval { &subs::agent_team_delete($common, $team) };
	$err ||= $@ unless defined $err && length $err;
	if (!$roster || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not delete the team') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => { ok => 1, team => $team, roster => $roster });
}

# POST /manager/intelligence/claims_peer
#
# A machine with the claim checkout relays its current board to a machine whose
# Agents pill or IDE Claims pane is open. Authenticated by the signed peer rail;
# the payload is stored locally for this machine's claim route and every open
# page is nudged to refresh in place.
sub action_92013 {
	my $c = shift;
	my $peer_sig = $c->param('signatorial') || $c->param('source_signatorial') || '';
	my $peer_rm = $peer_sig ? &subs::db_select('remote_machines', undef, { signatorial => $peer_sig })->hash : undef;
	unless (($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm)) || &app_peer_ok($c)) {
		$c->render(json => { ok => 0, error => 'peer signature required' }, status => 403);
		return;
	}
	my $board = eval { decode_json($c->param('board') // '') };
	unless (ref $board eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no board' });
		return;
	}
	my $result = eval { &subs::intelligence_claim_board_accept($board, $peer_sig) }
		|| { ok => 0, error => 'could not store the claim board' };
	if ($result->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed', signature => ($board->{'signature'} // '') }) };
	}
	$c->render(json => {
		ok => ($result->{'ok'} ? 1 : 0),
		signature => ($result->{'signature'} // ($board->{'signature'} // '')),
		($result->{'error'} ? (error => $result->{'error'}) : ()),
	});
}

# GET /manager/intelligence/claims_source
#
# A gateway whose coding agent runs on this machine (the dev box) reads the live
# claim board here over the signed host rail. It is the read half the laptop's
# live board asks when its own checkout has no claims.
sub action_92014 {
	my $c = shift;
	my $peer_sig = $c->param('signatorial') || $c->param('source_signatorial') || '';
	my $peer_rm = $peer_sig ? &subs::db_select('remote_machines', undef, { signatorial => $peer_sig })->hash : undef;
	unless ($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm) && &subs::peer_allows($c, $peer_rm, 'trusted')) {
		$c->render(json => { ok => 0, error => 'trusted peer signature required' }, status => 403);
		return;
	}
	my $board = eval { &subs::intelligence_claim_board() }
		|| { ok => 0, error => 'The claim board could not be read.' };
	$c->render(json => {
		ok => ($board->{'ok'} ? 1 : 0),
		board => $board,
		source => $peer_sig,
	});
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
	my $data = _intelligence_section_data($section, $c);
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

# POST /manager/intelligence/subscription_credits
#
# The manual Credit balance for Alibaba's Token Plan. The API key cannot read
# the console's remaining Credits, so a person enters the figure the console
# shows; it is stamped with this instant and a fresh balance capture records it
# (with the estimated remaining Credits) so the Cost pill's chart starts there.
# A blank box clears the figure.
sub action_92008 {
	my $c = shift;
	my $raw = $c->param('credits');
	$raw = '' unless defined $raw && !ref $raw;
	$raw =~ s/^\s+|\s+$//g;
	$raw =~ s/,//g;
	my ($value, $at) = ('', '');
	if (length $raw) {
		unless ($raw =~ /^\d+(?:\.\d+)?$/) {
			$c->render(json => { ok => 0, error => &subs::ui('Enter a non-negative number of Credits.') });
			return;
		}
		$value = $raw;
		$at = '' . &subs::rightNow();
	}
	my $saved = eval {
		&subs::setting_setter({
			app => '__president', setting => 'alibaba_subscription_credits',
			device => 'all', value => $value,
		});
		&subs::setting_setter({
			app => '__president', setting => 'alibaba_subscription_credits_at',
			device => 'all', value => $at,
		});
		1;
	};
	unless ($saved) {
		$c->render(json => { ok => 0, error => &subs::ui('Could not save the Credits.') });
		return;
	}
	eval { &subs::ai_balance_capture() };
	my $balance = eval { &subs::ai_subscription_balance() } || {};
	$c->render(json => {
		ok               => 1,
		credits          => (length $value ? $value + 0 : undef),
		at               => (length $at ? $at + 0 : undef),
		remaining_credits => $balance->{'remaining_credits'},
	});
}

# GET /manager/intelligence/persona
# The Guide pill's read: the resolved persona, every stored version, the active
# uuid, the mood, the doing line and the Guide monitor. Read-only, and open like
# the rest of Intelligence: the persona is house configuration, not a private
# record. The write routes below still run the persona's own grant check.
sub action_92401 {
	my $c = shift;
	$c->render(json => {
		ok      => 1,
		state   => _health_persona_state(),
		monitor => _health_guide_monitor(),
	});
}

# POST /manager/intelligence/persona/save
sub action_92402 {
	my $c = shift;
	my $fields = _health_persona_fields($c);
	my $may = _health_persona_may($c, 'draft');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $result = eval { &subs::the_jawn_persona_save_draft($fields, $may->{'actor'}) };
	$result = { ok => 0, error => 'the draft could not be saved' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/intelligence/persona/preview
sub action_92403 {
	my $c = shift;
	my $may = _health_persona_may($c, 'draft');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $fields = _health_persona_fields($c);
	my $surfaces = eval { &subs::the_jawn_persona_preview($fields) };
	$surfaces = {} unless ref $surfaces eq 'HASH';
	$c->render(json => { ok => 1, surfaces => $surfaces });
}

# POST /manager/intelligence/persona/promote
sub action_92404 {
	my $c = shift;
	my $may = _health_persona_may($c, 'promote');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $uuid = $c->param('uuid') || '';
	my $result = eval { &subs::the_jawn_persona_promote($uuid, $may->{'actor'}) };
	$result = { ok => 0, error => 'the version could not be promoted' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/intelligence/persona/revert
sub action_92405 {
	my $c = shift;
	my $may = _health_persona_may($c, 'promote');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $uuid = $c->param('uuid') || '';
	my $result = eval { &subs::the_jawn_persona_revert($uuid, $may->{'actor'}) };
	$result = { ok => 0, error => 'no version could be reverted to' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/intelligence/voice
# The Guide pill's voice profile. The write keeps the health controller's
# recorder, but its boundary is the principal instead of the media padlock: a
# voice template is a personal measurement, so it may only be enrolled,
# forgotten or switched by the house's own "me" (a helper or another paired
# person may not change it).
sub action_92406 {
	my $c = shift;
	my $principal = _health_persona_principal();
	my $actor = _health_persona_who($c);
	unless (length $principal && $actor eq $principal) {
		$c->render(json => { ok => 0, error => &subs::ui('Only the owner may change a voice profile.') });
		return;
	}
	my $op = $c->param('op') || '';
	if ($op eq 'look') {
		my $value = ($c->param('value') || '') eq 'off' ? 'off' : 'on';
		&subs::setting_setter({ app => 'voice', setting => 'speaker_id', value => $value });
		$c->render(json => { ok => 1, value => $value, look => ($value eq 'on' ? 1 : 0) });
		return;
	}
	if ($op eq 'forget') {
		my $uuid = $c->param('uuid') || '';
		unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
			$c->render(json => { ok => 0, error => 'no such voice profile' });
			return;
		}
		my $gone = eval { &subs::voice_print_delete({ uuid => $uuid }) };
		$gone = { ok => 0, error => 'the profile could not be removed' } unless ref $gone eq 'HASH';
		$c->render(json => { %{$gone}, profiles => _health_voice_profiles() });
		return;
	}
	my $reinforce = ($op eq 'reinforce') ? 1 : 0;
	if ($op ne 'enroll' && !$reinforce) {
		$c->render(json => { ok => 0, error => 'bad op' });
		return;
	}
	my $person = _health_person_app($c->param('person') || '');
	my $person_row = length $person
		? eval { (&subs::db_select('people', undef, { app => $person, status => 'active' }))->hash }
		: undef;
	unless (ref $person_row eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no such person' });
		return;
	}
	$person_row = eval { &subs::self_person_for_session($person_row) }
		if ref $person_row eq 'HASH';
	my ($ready, $why) = _health_voice_ready();
	unless ($ready) {
		$c->render(json => { ok => 0, missing => 1, error => $why });
		return;
	}
	my $mic = _health_text($c->param('mic'), 40);
	my $raw = $c->req->body;
	$raw = $raw->slurp if ref $raw;
	unless (defined $raw && length $raw) {
		$c->render(json => { ok => 0, error => 'no-audio' });
		return;
	}
	my $bin = &subs::voice_speaker_bin();
	my $model = &subs::voice_speaker_model();
	&subs::render_in_subprocess($c, sub {
		my $wav = &subs::voice_clip_wav_file($raw);
		return $wav unless $wav->{'ok'};
		my $embedded = eval { &subs::voice_speaker_embed($wav->{'path'}, { bin => $bin, model => $model }) };
		unlink $wav->{'path'};
		return $embedded if ref $embedded eq 'HASH';
		return { ok => 0, error => 'the speaker embedder could not be run' };
	}, sub {
		my ($c, $r) = @_;
		$r = { ok => 0, error => 'the recording could not be measured' } unless ref $r eq 'HASH';
		unless ($r->{'ok'} && ref $r->{'embedding'} eq 'ARRAY') {
			$c->render(json => {
				ok => 0,
				missing => ($r->{'missing'} ? 1 : 0),
				error => $r->{'error'} || 'the recording could not be measured',
			});
			return;
		}
		my %save_args = (
			embedding   => $r->{'embedding'},
			person_uuid => $person_row->{'uuid'},
			model       => $model,
			mic         => $mic,
			source      => 'intelligence',
		);
		my $saved = eval {
			$reinforce
				? &subs::voice_print_reinforce(\%save_args)
				: &subs::voice_print_enroll(\%save_args);
		};
		$saved = { ok => 0, error => 'the profile could not be saved' } unless ref $saved eq 'HASH';
		$c->render(json => {
			%{$saved},
			profiles => _health_voice_profiles(),
		});
	});
}

# POST /manager/intelligence/guide
# The Guide pill's own switches, character, style, shuffle cadence and desktop
# companion. House configuration, so no media gate; the grant writes still run
# the persona's own check. Every branch answers with the same shape the Health
# panel used, so the moving script reads one reply format.
sub action_92407 {
	my $c = shift;
	my $op = $c->param('op') || '';
	if ($op eq 'app_host') {
		my $app = $c->param('app') // '';
		my $value = $c->param('value') // '';
		$value = '' unless defined $value && !ref $value;
		$value = &subs::guide_active_character({ app => $app }) unless length $value;
		my $saved = &subs::guide_app_host_assign({
			app => $app, character => $value, by => 'manager',
		});
		$saved = {} unless ref $saved eq 'HASH';
		unless ($saved->{'ok'}) {
			$c->render(json => {
				ok => 0,
				error => $saved->{'error'} || 'the app host could not be saved',
			});
			return;
		}
		my $reply = _health_guide_app_host_reply($c, $saved->{'app'});
		$reply->{'assigned'} = 1;
		$c->render(json => $reply);
		return;
	}
	if ($op eq 'app_hosts') {
		my $enabled = &subs::guide_app_host_set_enabled($c->param('value'));
		$c->render(json => {
			ok => 1, enabled => $enabled,
			value => $enabled ? 'on' : 'off',
		});
		return;
	}
	if ($op eq 'persona_grant_add' || $op eq 'persona_grant_revoke') {
		my $may = _health_persona_may($c, 'grant');
		unless ($may->{'ok'}) {
			$c->render(json => { ok => 0, error => $may->{'error'} });
			return;
		}
		my $res;
		if ($op eq 'persona_grant_add') {
			my $grantee = _health_person_app(&subs::unformat_name($c->param('grantee') || ''));
			$res = length $grantee
				? &subs::the_jawn_grant_add({ principal => $may->{'principal'}, grantee => $grantee, role => $c->param('role'), by => $may->{'actor'} })
				: { ok => 0, error => 'no such person' };
		} else {
			$res = &subs::the_jawn_grant_revoke($c->param('uuid') || '', $may->{'actor'});
		}
		$res = { ok => 0, error => 'the grant could not be saved' } unless ref $res eq 'HASH';
		$c->render(json => { %{$res}, grants => _health_persona_grants_view($may->{'principal'}) });
		return;
	}
	if ($op eq 'thejawn_companion') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'thejawn_companion', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'thejawn_companion_size') {
		my $value = $c->param('value') || 'medium';
		$value = 'medium' unless $value eq 'small' || $value eq 'medium' || $value eq 'large' || $value eq 'xl'
			|| $value eq 'gigantic' || $value eq 'humungous';
		&subs::setting_setter({ app => 'health', setting => 'thejawn_companion_size', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'guide_weather_clothes') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_weather_clothes', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'guide_env_pad') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_env_pad', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'guide_camera_feedback') {
		# Rate a Guide answer by showing the camera a thumb: this machine's
		# own switch (a machine setting keyed by signatorial), not house-wide
		# — the bindings are shared, whether this screen watches is not.
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_camera_feedback', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'guide_gestures_watch') {
		# Watch for the camera gestures bound in the Guide panel: this
		# machine's own switch (signatorial-keyed machine setting), so a
		# phone does not wake its camera because the laptop watches.
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_gestures_watch', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'mirror_strength') {
		# How strongly the Guide mirrors the principal's recent mood and voice
		# energy in its delivery: a house-wide slider, 0 (off) to 100.
		my $value = $c->param('value');
		$value = 50 unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
		my $n = int($value);
		$n = 0 if $n < 0;
		$n = 100 if $n > 100;
		&subs::setting_setter({ app => 'health', setting => 'mirror_strength', value => $n, device => 'all' });
		$c->render(json => { ok => 1, value => $n });
		return;
	}
	if ($op eq 'guide_character') {
		my $value = &subs::guide_character_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character', value => $value, device => 'all' });
		$c->render(json => _health_guide_character_reply($c, $value));
		return;
	}
	if ($op eq 'guide_character_style') {
		my $style = &subs::guide_character_style_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_style', value => $style, device => 'all' });
		my $value = _health_guide_character();
		$c->render(json => _health_guide_character_reply($c, $value));
		return;
	}
	if ($op eq 'guide_character_shuffle_minutes') {
		my $minutes = &subs::guide_character_shuffle_minutes_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_shuffle_minutes', value => $minutes, device => 'all' });
		my $value = _health_guide_character();
		$c->render(json => _health_guide_character_reply($c, $value, $minutes));
		return;
	}
	if ($op eq 'guide_character_transition') {
		my $transition = &subs::guide_character_transition_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_transition', value => $transition, device => 'all' });
		$c->render(json => { ok => 1, value => $transition });
		return;
	}
	if ($op eq 'guide_character_relocate_transition') {
		my $on = &subs::guide_character_relocate_transition_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_relocate_transition', value => ($on ? 'on' : 'off'), device => 'all' });
		$c->render(json => { ok => 1, value => ($on ? 1 : 0) });
		return;
	}
	if ($op eq 'camera_shutter') {
		# Software privacy shutter: this machine's own switch. Closing it
		# releases the camera and pauses eye tracking and camera gestures;
		# opening it lets the page resume whichever features are on.
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'camera_shutter', value => $value });
		eval { &Websocket::send('tab', { console => &Websocket::console_command('cameraShutter', $value) }); };
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	if ($op eq 'eye_tracking' || $op eq 'face_tracking' || $op eq 'eye_click' || $op eq 'eye_pointer' || $op eq 'eye_edge' || $op eq 'eye_drag' || $op eq 'eye_right_click') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => $op, value => $value });
		$c->render(json => { ok => 1, setting => $op, value => $value });
		return;
	}
	$c->render(json => { ok => 0, error => 'bad op' });
}

# The camera-gesture rating switch is this machine's own (machine setting,
# keyed by signatorial): off until a person ticks it in the Guide panel on
# this device. guide_feedback.js reads the layout global and asks
# /manager/intelligence/guide (op=guide_camera_feedback) on a change.
sub _health_guide_camera_feedback_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_camera_feedback' }) };
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# The camera-gesture watch switch is this machine's own (machine setting,
# keyed by signatorial): off until a person ticks it on this device. The
# layout carries the global and the page posts op=guide_gestures_watch to
# this controller's guide route. The bindings themselves stay house-wide.
sub _health_guide_gestures_watch_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_gestures_watch' }) };
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# The mirror's strength slider on the Guide panel (0-100, house-wide). The
# domain reader owns the default and the clamping; this only exposes it to the
# page.
sub _health_guide_mirror_strength {
	my $v = eval { &subs::_the_jawn_mirror_strength() };
	return (defined $v) ? $v : 50;
}

# The house's owner person row for a face profile: the principal resolved to
# its people row and canonicalised through self_person_for_session (the same
# identity the voice profile enrols against).
sub _health_face_owner_row {
	my $principal = _health_persona_principal();
	my $app = length $principal ? _health_person_app($principal) : '';
	my $row = length $app
		? eval { (&subs::db_select('people', undef, { app => $app, status => 'active' }))->hash }
		: undef;
	$row = eval { &subs::self_person_for_session($row) } if ref $row eq 'HASH';
	return ref $row eq 'HASH' ? $row : undef;
}

# POST /manager/intelligence/face
# The Guide pill's face profile and the eye-tracking gate's check. A profile is
# the owner's own measurement: only the owner may enrol or forget one. Verify
# takes a browser descriptor and answers whether it matches the owner's profile
# closely enough to unlock the tracked pointer (a distance, never a picture).
sub action_92408 {
	my $c = shift;
	my $principal = _health_persona_principal();
	my $actor = _health_persona_who($c);
	my $op = $c->param('op') || '';
	my $raw = $c->param('embedding') // '';
	$raw = '' if ref $raw;

	if ($op eq 'enroll' || $op eq 'forget' || $op eq 'verify') {
		unless (length $principal && $actor eq $principal) {
			my $deny = ($op eq 'verify')
				? &subs::ui('Only the owner may use the face gate.')
				: &subs::ui('Only the owner may change a face profile.');
			$c->render(json => { ok => 0, error => $deny });
			return;
		}
	}

	if ($op eq 'forget') {
		my $uuid = $c->param('uuid') || '';
		unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
			$c->render(json => { ok => 0, error => 'no such face profile' });
			return;
		}
		my $gone = eval { &subs::face_print_delete({ uuid => $uuid }) };
		$gone = { ok => 0, error => 'the profile could not be removed' } unless ref $gone eq 'HASH';
		eval { &subs::face_print_unlock_clear({}) } if $gone->{'ok'};
		$c->render(json => { %{$gone}, profiles => _health_face_profiles() });
		return;
	}

	if ($op ne 'enroll' && $op ne 'verify') {
		$c->render(json => { ok => 0, error => 'bad op' });
		return;
	}

	unless (length $raw && length $raw <= 20000) {
		$c->render(json => { ok => 0, error => 'no face measurement' });
		return;
	}
	my $embedding = eval { decode_json($raw) };
	unless (ref $embedding eq 'ARRAY' && scalar @{$embedding} >= 16 && scalar @{$embedding} <= 1024) {
		$c->render(json => { ok => 0, error => 'no face measurement' });
		return;
	}

	my $owner = _health_face_owner_row();
	unless (ref $owner eq 'HASH' && length($owner->{'uuid'} // '')) {
		$c->render(json => { ok => 0, error => 'the house has no owner person to match' });
		return;
	}

	if ($op eq 'enroll') {
		my $saved = eval {
			&subs::face_print_enroll({
				embedding   => $embedding,
				person_uuid => $owner->{'uuid'},
				model       => 'face-api-128',
				source      => 'intelligence',
			});
		};
		$saved = { ok => 0, error => 'the face profile could not be saved' } unless ref $saved eq 'HASH';
		eval { &subs::face_print_unlock_clear({ person_uuid => $owner->{'uuid'} }) } if $saved->{'ok'};
		$c->render(json => { %{$saved}, profiles => _health_face_profiles() });
		return;
	}

	my $match = eval { &subs::face_print_match($embedding, { only_person_uuid => $owner->{'uuid'} }) };
	$match = { ok => 0, error => 'the face could not be compared' } unless ref $match eq 'HASH';
	my $device = $c->param('device_uuid') || '';
	$device = '' if ref $device;
	my $unlock = 0;
	if ($match->{'ok'} && $match->{'verified'}) {
		my $grant = eval { &subs::face_print_unlock_grant({ device => $device, person_uuid => $owner->{'uuid'} }) };
		$unlock = (ref $grant eq 'HASH' && $grant->{'ok'}) ? 1 : 0;
	}
	else {
		eval { &subs::face_print_unlock_clear({ device => $device }) };
	}
	$c->render(json => {
		%{$match},
		owner => ($owner->{'name'} // ''),
		profiles => scalar @{ _health_face_profiles() },
		unlock => $unlock,
	});
}

# POST /manager/intelligence/gaze
# One gaze sample from the page: move the OS pointer to the screen fraction
# (nx, ny). Only the owner's unlocked face may drive it. The Manager is
# preforked, so the face match is the short-lived lease FacePrint keeps on disk,
# not a flag in one worker's memory.
sub action_92409 {
	my $c = shift;
	my $principal = _health_persona_principal();
	my $actor = _health_persona_who($c);
	unless (length $principal && $actor eq $principal) {
		$c->render(json => { ok => 0, error => &subs::ui('Only the owner may move the pointer with their eyes.') });
		return;
	}
	my $drag = lc($c->param('drag') // '');
	$drag = '' unless $drag =~ /^(?:start|end)$/;
	my $here = eval { &subs::device_setter() } || '';
	# Finishing a desktop drag always lets the button go, even if the switches,
	# the gaze pointer or the face unlock changed mid-drag, so it cannot stick.
	if ($drag eq 'end' && $here ne 'mobile') {
		eval { &remote_input_apply([ { t => 'button', b => 'left', d => 0 } ]) };
		$c->render(json => { ok => 1, released => 1, drag => 'end' });
		return;
	}
	unless (_health_eye_tracking_on()) {
		$c->render(json => { ok => 0, error => &subs::ui('Eye tracking is off.') });
		return;
	}
	unless (_health_face_tracking_on()) {
		$c->render(json => { ok => 0, error => &subs::ui('Facial recognition is off; the pointer stays locked.') });
		return;
	}
	my $owner = _health_face_owner_row();
	unless (ref $owner eq 'HASH' && length($owner->{'uuid'} // '')) {
		$c->render(json => { ok => 0, error => &subs::ui('The house has no owner face to match.') });
		return;
	}
	my $device = $c->param('device_uuid') || '';
	$device = '' if ref $device;
	my $unlocked = eval { &subs::face_print_unlock_check({ device => $device, person_uuid => $owner->{'uuid'} }) };
	unless ($unlocked) {
		$c->render(json => { ok => 0, locked => 1, error => &subs::ui('The face check has not unlocked the pointer.') });
		return;
	}
	my ($nx, $ny) = ($c->param('nx'), $c->param('ny'));
	unless (defined $nx && !ref $nx && defined $ny && !ref $ny
		&& "$nx" =~ /^-?(?:\d+(?:\.\d+)?|\.\d+)$/ && "$ny" =~ /^-?(?:\d+(?:\.\d+)?|\.\d+)$/) {
		$c->render(json => { ok => 0, error => 'no gaze point' });
		return;
	}
	$nx = 0 + $nx;
	$ny = 0 + $ny;
	$nx = 0 if $nx < 0;
	$nx = 1 if $nx > 1;
	$ny = 0 if $ny < 0;
	$ny = 1 if $ny > 1;
	# A click rides the same point: the page marks it when a held gaze fires.
	# It is off unless the machine's dwell-click switch is on, and only the
	# same face unlock above may send it (never a bare move).
	my $click = 0;
	{
		my $raw_click = $c->param('click');
		$click = 1 if defined $raw_click && !ref $raw_click && $raw_click =~ /^(?:1|on|yes|true)$/i;
	}
	if ($drag) { $click = 0; }
	if (($click || $drag eq 'start') && !_health_eye_click_on()) {
		$c->render(json => { ok => 0, error => &subs::ui('Dwell click is off; the pointer only moves.') });
		return;
	}
	# Right-click is an option on the dwell click, never a free choice.
	my $button = (lc($c->param('button') // '') eq 'right' && _health_eye_right_click_on()) ? 'right' : 'left';
	# Drag by dwelling: start holds the button down and end lifts it.
	if ($drag eq 'start' && !_health_eye_drag_on()) {
		$c->render(json => { ok => 0, error => &subs::ui('Drag by dwelling is off.') });
		return;
	}
	# Edge push: the page marks which screen edge the gaze is resting on; the
	# wheel event follows the move so scrolling lands where the eyes are. It
	# needs its own switch and the pointer attached, and a drag suppresses it.
	my $wheel = lc($c->param('wheel') // '');
	$wheel = '' unless $wheel =~ /^(?:up|down|left|right)$/;
	if ($click || $drag) { $wheel = ''; }
	if (!$click && $drag ne 'end' && !_health_eye_pointer_on()) {
		$c->render(json => { ok => 0, error => &subs::ui('Gaze pointer is off; the eyes do not move the mouse.') });
		return;
	}
	$wheel = '' if $wheel && (!_health_eye_pointer_on() || !_health_eye_edge_on());
	if ($here eq 'mobile') {
		if ($click) {
			my $tapped = eval { &subs::device_call('pointer.click', { x => $nx, y => $ny, button => $button }, 3) };
			if (ref $tapped eq 'HASH' && $tapped->{'ok'}) {
				$c->render(json => {
					ok => 1, applied => 1, target => 'phone', x => $nx, y => $ny, clicked => 1,
					($button eq 'right' ? (button => 'right') : ()),
					(defined $tapped->{'width'} ? (screen => [ $tapped->{'width'}, $tapped->{'height'} ]) : ()),
				});
				return;
			}
			my $why = (ref $tapped eq 'HASH' && defined $tapped->{'error'}) ? "$tapped->{'error'}" : '';
			my $msg = $why eq 'service_not_enabled'
				? &subs::ui('Turn on the JawnOS accessibility service to click at the gaze point.')
				: &subs::ui('The phone could not click at the gaze point.');
			$c->render(json => { ok => 0, error => $msg, why => $why });
			return;
		}
		if ($drag eq 'end') {
			if (!_health_eye_drag_on()) {
				$c->render(json => { ok => 1, cancelled => 1, drag => 'end' });
				return;
			}
			my $num = sub { defined $_[0] && !ref $_[0] && "$_[0]" =~ /^-?(?:\d+(?:\.\d+)?|\.\d+)$/ ? 0 + $_[0] : undef };
			my $fx = $num->($c->param('from_x'));
			my $fy = $num->($c->param('from_y'));
			$fx = $nx unless defined $fx;
			$fy = $ny unless defined $fy;
			$fx = 0 if $fx < 0; $fx = 1 if $fx > 1;
			$fy = 0 if $fy < 0; $fy = 1 if $fy > 1;
			my $dragged = eval { &subs::device_call('pointer.drag', { x => $fx, y => $fy, to_x => $nx, to_y => $ny }, 4) };
			if (ref $dragged eq 'HASH' && $dragged->{'ok'}) {
				$c->render(json => {
					ok => 1, applied => 1, target => 'phone', dragged => 1, drag => 'end',
					x => $nx, y => $ny,
					(defined $dragged->{'width'} ? (screen => [ $dragged->{'width'}, $dragged->{'height'} ]) : ()),
				});
				return;
			}
			my $why = (ref $dragged eq 'HASH' && defined $dragged->{'error'}) ? "$dragged->{'error'}" : '';
			my $msg = $why eq 'service_not_enabled'
				? &subs::ui('Turn on the JawnOS accessibility service to drag with the eyes.')
				: &subs::ui('The phone could not drag at the gaze point.');
			$c->render(json => { ok => 0, error => $msg, why => $why });
			return;
		}
		my $moved = eval { &subs::device_call('pointer.move', { x => $nx, y => $ny }, 3) };
		if (ref $moved eq 'HASH' && $moved->{'ok'}) {
			$c->render(json => {
				ok => 1, applied => 1, target => 'phone', x => $nx, y => $ny,
				($drag eq 'start' ? (dragging => 1) : ()),
				(defined $moved->{'width'} ? (screen => [ $moved->{'width'}, $moved->{'height'} ]) : ()),
			});
			return;
		}
		my $why = (ref $moved eq 'HASH' && defined $moved->{'error'}) ? "$moved->{'error'}" : '';
		my $msg = $why eq 'service_not_enabled'
			? &subs::ui('Turn on the JawnOS accessibility service to move the phone pointer.')
			: &subs::ui('The phone could not move the pointer.');
		$c->render(json => { ok => 0, error => $msg, why => $why });
		return;
	}
	my @events = ( { t => 'move', x => $nx, y => $ny } );
	if ($click) {
		push @events, { t => 'button', b => $button, d => 1 }, { t => 'button', b => $button, d => 0 };
	}
	elsif ($drag eq 'start') {
		push @events, { t => 'button', b => 'left', d => 1 };
	}
	elsif ($drag eq 'end') {
		push @events, { t => 'button', b => 'left', d => 0 };
	}
	elsif ($wheel eq 'down') { push @events, { t => 'wheel', dy => 1, dx => 0 }; }
	elsif ($wheel eq 'up') { push @events, { t => 'wheel', dy => -1, dx => 0 }; }
	elsif ($wheel eq 'right') { push @events, { t => 'wheel', dy => 0, dx => 1 }; }
	elsif ($wheel eq 'left') { push @events, { t => 'wheel', dy => 0, dx => -1 }; }
	my $applied = eval { &remote_input_apply(\@events) };
	$applied = 0 unless defined $applied && $applied > 0;
	unless ($applied) {
		$c->render(json => { ok => 0, error => &subs::ui('This machine cannot move the pointer.') });
		return;
	}
	$c->render(json => {
		ok => 1, applied => $applied, x => $nx, y => $ny,
		($click ? (clicked => 1) : ()),
		($click && $button eq 'right' ? (button => 'right') : ()),
		($drag ? (drag => $drag, dragging => ($drag eq 'start' ? 1 : 0)) : ()),
		($wheel ? (pushed => $wheel) : ()),
	});
}

# POST /manager/intelligence/eye_tracking
# The Guide's own start/stop switch: one value turns Eye tracking and its
# mandatory Facial recognition gate on or off, then tells every live page so
# the camera and gaze loop start/stop without a reload. The face gate still
# decides whose eyes may move the pointer.
sub action_92410 {
	my $c = shift;
	my $raw = $c->param('value');
	$raw = '' if !defined $raw || ref $raw;
	my $value;
	if ($raw =~ /^(?:on|1|yes|true|start|enable)$/i) { $value = 'on'; }
	elsif ($raw =~ /^(?:off|0|no|false|stop|disable)$/i) { $value = 'off'; }
	unless (defined $value) {
		$c->render(json => { ok => 0, error => 'value must be on or off' });
		return;
	}
	my $saved_eye = eval { &subs::setting_setter({ app => 'health', setting => 'eye_tracking', value => $value }) };
	my $saved_face = eval { &subs::setting_setter({ app => 'health', setting => 'face_tracking', value => $value }) };
	unless ($saved_eye && $saved_face) {
		$c->render(json => { ok => 0, error => 'the eye tracking switch could not be saved' });
		return;
	}
	if ($value eq 'off') {
		eval {
			my $here = &subs::device_setter() || '';
			&subs::device_call('pointer.hide', {}, 2) if $here eq 'mobile';
		};
	}
	eval { &Websocket::send('tab', { console => &Websocket::console_command('eyeTracking', $value, $value) }); };
	$c->render(json => { ok => 1, value => $value, eye_tracking => $value, face_tracking => $value });
}

# One Guide switch route: save a machine health setting and tell live pages
# through the matching console command (the gaze pointer, edge, drag and
# right-click switches share this shape).
sub _health_eye_toggle_route {
	my ($c, $setting, $command, $save_error) = @_;
	my $raw = $c->param('value');
	$raw = '' if !defined $raw || ref $raw;
	my $value;
	if ($raw =~ /^(?:on|1|yes|true|start|enable|attach)$/i) { $value = 'on'; }
	elsif ($raw =~ /^(?:off|0|no|false|stop|disable|detach)$/i) { $value = 'off'; }
	unless (defined $value) {
		$c->render(json => { ok => 0, error => 'value must be on or off' });
		return;
	}
	my $saved = eval { &subs::setting_setter({ app => 'health', setting => $setting, value => $value }) };
	unless ($saved) {
		$c->render(json => { ok => 0, error => $save_error });
		return;
	}
	eval { &Websocket::send('tab', { console => &Websocket::console_command($command, $value) }); };
	$c->render(json => { ok => 1, value => $value });
}

# POST /manager/intelligence/eye_pointer
sub action_92412 {
	return _health_eye_toggle_route($_[0], 'eye_pointer', 'eyePointer', 'the gaze pointer switch could not be saved');
}

# POST /manager/intelligence/eye_edge
sub action_92413 {
	return _health_eye_toggle_route($_[0], 'eye_edge', 'eyeEdge', 'the edge push switch could not be saved');
}

# POST /manager/intelligence/eye_drag
sub action_92414 {
	return _health_eye_toggle_route($_[0], 'eye_drag', 'eyeDrag', 'the drag switch could not be saved');
}

# POST /manager/intelligence/eye_right_click
sub action_92415 {
	return _health_eye_toggle_route($_[0], 'eye_right_click', 'eyeRightClick', 'the right-click switch could not be saved');
}

# POST /manager/intelligence/gesture
# Save one camera-gesture binding: a built-in action, or a typed instruction the
# domain compiles through the Guide's model for the `guide` action. The client
# never sends `compiled`; the domain derives it from the instruction.
sub action_92411 {
	my $c = shift;
	my $gesture = $c->param('gesture');
	my $action = $c->param('action');
	my $text = $c->param('text');
	# Training save: learn this person's confirm floor for the gesture from
	# held samples the browser measured; action/text/compiled stand.
	if (defined $c->param('train') && length $c->param('train')) {
		my %calib;
		$calib{$_} = $c->param($_) for grep { defined $c->param($_) } qw(ext raise open radius);
		my $trained = (%calib && !defined $c->param('floor'))
			? eval { &subs::guide_gesture_train_calib($gesture, \%calib) }
			: eval { &subs::guide_gesture_train_floor($gesture, $c->param('floor')) };
		$trained = { ok => 0, error => 'the trained floor could not be saved' }
			unless ref $trained eq 'HASH';
		if ($trained->{'ok'}) {
			$c->render(json => { ok => 1, gesture => $trained->{'gesture'}, floor => $trained->{'floor'}, calib => $trained->{'calib'}, rows => $trained->{'rows'} });
			return;
		}
		$c->render(json => { ok => 0, error => $trained->{'error'} || 'the trained floor could not be saved' });
		return;
	}
	unless (defined $gesture && !ref $gesture && defined $action && !ref $action
		&& (!defined $text || !ref $text)) {
		$c->render(json => { ok => 0, error => 'bad gesture request' });
		return;
	}
	my $saved = eval { &subs::guide_gesture_bind($gesture, $action, $text) };
	$saved = { ok => 0, error => 'the gesture binding could not be saved' }
		unless ref $saved eq 'HASH';
	if ($saved->{'ok'}) {
		$c->render(json => {
			ok       => 1,
			gesture  => $saved->{'gesture'},
			action   => $saved->{'action'},
			text     => $saved->{'text'},
			compiled => $saved->{'compiled'},
			rows     => $saved->{'rows'},
		});
		return;
	}
	$c->render(json => { ok => 0, error => $saved->{'error'} || 'the gesture binding could not be saved' });
}

# POST /manager/intelligence/claims/team/close
#
# Close a team from the Teams board: send the advisory shutdown note, retire and
# remove every member, terminate open assignments, release the members' claims
# and remove the team roster. stop_threads=1 also stops every live coding thread
# on the team and returns all member claims.
sub action_92034 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_close');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'close team wants a team id' }, status => 400);
		return;
	}
	my $from = _claims_team_trim($c->param('from') // $c->param('agent') // 'board');
	my $text = _claims_team_trim($c->param('text'));
	my $stop_raw = $c->param('stop_threads');
	my $stop = (defined $stop_raw && "$stop_raw" =~ /^(?:1|true|on|yes)$/i) ? 1 : 0;
	my ($res, $err) = eval {
		&subs::agent_team_close($common, $team,
			from => $from, stop_threads => $stop,
			(length($text) ? (text => $text) : ()))
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not close the team') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => {
		ok => 1, team => $team,
		closed_by => $res->{'closed_by'},
		team_removed => $res->{'team_removed'},
		members_done => $res->{'members_done'},
		members_retired => $res->{'members_retired'},
		retired => $res->{'retired'},
		assignments_closed => $res->{'assignments_closed'},
		claims_released => $res->{'claims_released'},
		claims_kept => $res->{'claims_kept'},
		peasants_released => $res->{'peasants_released'},
		threads_stopped => $res->{'threads_stopped'},
		stop_threads => $res->{'stop_threads'},
		roster => $res,
	});
}

# POST /manager/intelligence/claims/team/close_check
#
# What closing a team would stop or return: live house coding threads, worktrees
# with uncommitted work and the member claims on the shared board. The Teams
# board asks this before showing its confirm dialog and its stop-all checkbox.
sub action_92045 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_close_check');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'close check wants a team id' }, status => 400);
		return;
	}
	my ($res, $err) = eval { &subs::agent_team_close($common, $team, preflight => 1) };
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not inspect the team') }, status => 400);
		return;
	}
	my %out = %$res;
	delete $out{'ok'};
	$c->render(json => { ok => 1, %out });
}

# POST /manager/intelligence/claims/team/assign_job
#
# Assign an existing open job to a team member from the Teams board; the reply
# carries the correlation id and state the member's Ack/Result will use.
sub action_92035 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_assign_job');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	my $worker = _claims_team_trim($c->param('worker') // $c->param('agent'));
	my $job = _claims_team_trim($c->param('job'));
	my $from = _claims_team_trim($c->param('from'));
	my $text = _claims_team_trim($c->param('text'));
	unless (length $team && length $worker && length $job) {
		$c->render(json => { ok => 0, error => 'assign job wants a team, a member and a job id' }, status => 400);
		return;
	}
	my ($res, $err) = eval {
		&subs::agent_team_assign_job($common, $team,
			worker => $worker, job => $job,
			(length($from) ? (from => $from) : ()),
			(length($text) ? (text => $text) : ()))
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not assign the job') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => {
		ok => 1, team => $team, worker => $worker, job => ($res->{'job'} // $job),
		corr => $res->{'corr'}, correlation_id => $res->{'correlation_id'},
		message => $res->{'message'},
	});
}

# POST /manager/intelligence/claims/team/assignment
#
# Ack or Result an assignment from the Teams board for its correlation id.
sub action_92036 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_assignment');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	my $agent = _claims_team_trim($c->param('agent') // $c->param('worker'));
	my $corr = _claims_team_trim($c->param('corr') // $c->param('correlation_id'));
	my $action = lc _claims_team_trim($c->param('action'));
	my $text = _claims_team_trim($c->param('text'));
	unless (length $team && length $agent && length $corr && ($action eq 'ack' || $action eq 'result')) {
		$c->render(json => { ok => 0, error => 'assignment update wants a team, member, correlation and ack or result' }, status => 400);
		return;
	}
	my ($res, $err) = eval {
		&subs::agent_team_assignment_update($common, $team,
			from => $agent, corr => $corr, action => $action,
			(length($text) ? (text => $text) : ()))
	};
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not update the assignment') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => {
		ok => 1, team => $team, corr => $corr, worker => $agent,
		action => $action, state => $res->{'state'}, message => $res->{'message'},
	});
}

# GET /manager/intelligence/claims/teams
#
# The team ids for the Claims context menu's Assign to team submenu. Read only:
# it loads the same roster list the Teams pill draws.
sub action_92037 {
	my $c = shift;
	return if _claims_team_forward($c, 'teams_list');
	my $ans = eval { &subs::intelligence_claim_team_list() }
		|| { ok => 0, teams => [], error => 'the teams could not be read' };
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		teams => ($ans->{'teams'} || []),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/team/queue
#
# Assign a job to a team's job list (the context menu's Assign to team).
# Adds the job to the roster's ordered queue so the Teams board Play button
# can run through the list and start a coding thread for each pending job.
sub action_92038 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_queue');
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	my $job  = _claims_team_trim($c->param('job') // $c->param('job_id'));
	unless (length $team && length $job) {
		$c->render(json => { ok => 0, error => 'assign wants a team and a job id' }, status => 400);
		return;
	}
	my $from = _claims_team_trim($c->param('from'));
	my $ans = eval {
		&subs::intelligence_claim_team_queue($team, $job, (length $from ? (from => $from) : ()))
	} || { ok => 0, error => 'could not assign the job to the team' };
	if ($ans->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => { ok => 1, team => $team, job => ($ans->{'job'} // $job), queue => ($ans->{'queue'} || []) });
		return;
	}
	$c->render(json => { ok => 0, error => ($ans->{'error'} || 'could not assign the job to the team') }, status => 400);
}

# POST /manager/intelligence/claims/team/play
#
# Play the team's assigned jobs: run through the queue (and open worker
# assignments) and start a coding slice thread for each pending job, with the
# coding worker joining the team roster. concurrency (default 1) caps how many
# jobs this press starts at once. Reports started, skipped and failed.
sub action_92039 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_play');
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'play wants a team id', started => [], skipped => [], failed => [] }, status => 400);
		return;
	}
	my %opts;
	my $source = $c->param('source') // '';
	$source =~ s/[^A-Za-z0-9_-]//g;
	$opts{'source'} = $source if length $source;
	my $host = $c->param('host') // '';
	$host =~ s/^\s+|\s+$//g;
	$opts{'host'} = $host if length $host;
	my $conc = $c->param('concurrency');
	$conc =~ s/^\s+|\s+$//g if defined $conc && !ref $conc;
	$opts{'concurrency'} = $conc if defined $conc && $conc =~ /^\d+$/ && $conc > 0;
	my $minutes = $c->param('minutes');
	$minutes =~ s/^\s+|\s+$//g if defined $minutes && !ref $minutes;
	$opts{'minutes'} = $minutes if defined $minutes && $minutes =~ /^\d+$/ && $minutes > 0;
	my $ans = eval { &subs::intelligence_claim_team_play($team, %opts) }
		|| { ok => 0, error => 'the team could not play', started => [], skipped => [], failed => [] };
	if (@{ $ans->{'started'} || [] }) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		team => $team,
		started => ($ans->{'started'} || []),
		skipped => ($ans->{'skipped'} || []),
		failed => ($ans->{'failed'} || []),
		count => ($ans->{'count'} // 0),
		concurrency => ($ans->{'concurrency'} // 1),
		($ans->{'minutes'} ? (minutes => $ans->{'minutes'}, until => $ans->{'until'}) : ()),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/team/stop
#
# Stop a team's continuous Play window (the deadline ends at once; jobs already
# started are not cancelled).
sub action_92040 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_stop');
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'stop wants a team id' }, status => 400);
		return;
	}
	my $ans = eval { &subs::intelligence_claim_team_stop($team) }
		|| { ok => 0, error => 'the team could not be stopped' };
	if ($ans->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0), team => $team,
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/team/prompt
#
# Save (or clear when prompt is empty) a team's system prompt: the mission
# context prepended to every job Play starts and to manual assignments, so each
# agent on the team is told what the team is doing. Nudges open board pages.
sub action_92044 {
	my $c = shift;
	return if _claims_team_forward($c, 'team_prompt');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.' }, status => 400);
		return;
	}
	my $team = _claims_team_trim($c->param('team') // $c->param('id'));
	unless (length $team) {
		$c->render(json => { ok => 0, error => 'prompt wants a team id' }, status => 400);
		return;
	}
	my $prompt = $c->param('prompt');
	$prompt = '' unless defined $prompt && !ref $prompt;
	my ($res, $err) = eval { &subs::agent_team_prompt_set($common, $team, $prompt) };
	$err ||= $@ unless defined $err && length $err;
	if (!ref $res || (defined $err && length $err)) {
		$c->render(json => { ok => 0, error => ($err || 'could not save the team prompt') }, status => 400);
		return;
	}
	eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	$c->render(json => {
		ok => 1, team => $team,
		system_prompt => ($res->{'system_prompt'} // ''),
	});
}

# POST /manager/intelligence/claims/report
#
# Report a bug or request a feature from the IDE Claims pane. The domain posts
# it as an ordinary job on the shared board (type and priority labels) and,
# when a team is chosen, adds it to that team's job queue. The reply carries
# the new job id so the pane can refresh and open it.
sub action_92041 {
	my $c = shift;
	return if _claims_team_forward($c, 'claim_report');
	my %p = map { $_ => ($c->param($_) // '') } qw(type title body priority team);
	$p{'agent'} = _claims_team_trim($c->param('agent')) if defined $c->param('agent');
	my $res = eval { &subs::intelligence_claim_job_report(%p) }
		|| { ok => 0, error => 'the report could not be posted' };
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => {
			ok => 1,
			id => $res->{'id'},
			title => $res->{'title'},
			type => $res->{'type'},
			priority => $res->{'priority'},
			labels => $res->{'labels'},
			similar => $res->{'similar'},
			($res->{'team'} ? (team => $res->{'team'}) : ()),
			($res->{'queued'} ? (queued => 1) : ()),
			($res->{'team_error'} ? (team_error => $res->{'team_error'}) : ()),
		});
		return;
	}
	$c->render(json => { ok => 0, error => ($res->{'error'} // 'the report could not be posted') }, status => 400);
}

# POST /manager/intelligence/claims/feedback/job
#
# Turn one team feedback recommendation into an ordinary board job and mark
# the recommendation addressed with the job id linked; the job board script
# remains the only job writer. The reply carries the job id so the pane can
# open it.
sub action_92042 {
	my $c = shift;
	return if _claims_team_forward($c, 'feedback_job');
	my $fid = _claims_team_trim($c->param('feedback') // $c->param('id'));
	unless (length $fid) {
		$c->render(json => { ok => 0, error => 'make job wants a feedback id' }, status => 400);
		return;
	}
	my $queue_raw = $c->param('queue');
	my $queue = (defined $queue_raw && "$queue_raw" =~ /^(?:1|true|on|yes)$/i) ? 1 : 0;
	my $res = eval { &subs::intelligence_claim_feedback_promote($fid, queue => $queue) }
		|| { ok => 0, error => 'the feedback job could not be posted' };
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => {
			ok => 1,
			id => ($res->{'id'} // ''),
			job => ($res->{'job'} // ''),
			created => ($res->{'created'} || 0),
			existing => ($res->{'existing'} ? 1 : 0),
			queued => ($res->{'queued'} ? 1 : 0),
			queue_team => ($res->{'queue_team'} // ''),
			queue_error => ($res->{'queue_error'} // ''),
		});
		return;
	}
	$c->render(json => { ok => 0, error => ($res->{'error'} // 'the feedback job could not be posted') }, status => 400);
}

# POST /manager/intelligence/claims/feedback/status
#
# Triage one team feedback record: open, addressed or dismissed, with an
# optional linked job id. The feedback store owns the file.
sub action_92043 {
	my $c = shift;
	return if _claims_team_forward($c, 'feedback_status');
	my $fid = _claims_team_trim($c->param('feedback') // $c->param('id'));
	unless (length $fid) {
		$c->render(json => { ok => 0, error => 'feedback status wants a feedback id' }, status => 400);
		return;
	}
	my $status = _claims_team_trim($c->param('status'));
	unless (length $status) {
		$c->render(json => { ok => 0, error => 'feedback status wants a status' }, status => 400);
		return;
	}
	my $job = _claims_team_trim($c->param('job'));
	my $from = _claims_team_trim($c->param('from') // $c->param('agent') // 'owner');
	my $res = eval {
		&subs::intelligence_claim_feedback_status($fid,
			status => $status, from => $from, (length $job ? (job => $job) : ()))
	} || { ok => 0, error => 'the feedback status could not be saved' };
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => {
			ok => 1,
			id => ($res->{'id'} // $fid),
			status => ($res->{'status'} // $status),
			job => ($res->{'job'} // ''),
		});
		return;
	}
	$c->render(json => { ok => 0, error => ($res->{'error'} // 'the feedback status could not be saved') }, status => 400);
}

# POST /manager/intelligence/claims/message
#
# Message running agents from the Teams board Message overlay: target all, one
# agent, one team or a team's leader, with priority normal, high or emergency.
# The domain sends through the team mailbox (or a direct claim note for an
# agent with no team); high and emergency notes piggyback on the recipient's
# next tool result.
sub action_92046 {
	my $c = shift;
	return if _claims_team_forward($c, 'claim_message');
	my %p = map { $_ => ($c->param($_) // '') } qw(target agent team text priority from reply_to);
	my $res = eval { &subs::intelligence_claim_message_send(%p) }
		|| { ok => 0, error => 'the message could not be sent' };
	if ($res->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
		$c->render(json => {
			ok => 1,
			target => $res->{'target'},
			priority => $res->{'priority'},
			count => $res->{'count'},
			sent => $res->{'sent'},
			message => $res->{'message'},
		});
		return;
	}
	$c->render(json => { ok => 0, error => ($res->{'error'} // 'the message could not be sent') }, status => 400);
}

# GET /manager/intelligence/claims/person/messages
#
# The person's personal messages from agents (incoming) and the outgoing notes
# the Message modal sent from their name, plus the unread count the Message
# button badge shows and the Me → My name spelling the chat log labels them
# with.
sub action_92047 {
	my $c = shift;
	return if _claims_team_forward($c, 'claim_person_messages');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.', messages => [], unread => 0 }, status => 400);
		return;
	}
	my $ans = eval { &subs::intelligence_person_messages("$common/agent-claims") }
		|| { ok => 0, error => 'the messages could not be read', messages => [], unread => 0 };
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		name => ($ans->{'name'} // ''),
		unread => ($ans->{'unread'} // 0),
		messages => ($ans->{'messages'} || []),
		last_id => ($ans->{'last_id'} // ''),
		last_incoming_id => ($ans->{'last_incoming_id'} // ''),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

# POST /manager/intelligence/claims/person/messages/seen
#
# Clear the Message button's unread badge: mark the person's messages seen up
# to the given id (or the newest incoming message when id is empty or `all`).
sub action_92048 {
	my $c = shift;
	return if _claims_team_forward($c, 'claim_person_seen');
	my $common = _claims_team_common();
	unless (length $common) {
		$c->render(json => { ok => 0, error => 'The claims board is not in a git checkout.', unread => 0 }, status => 400);
		return;
	}
	my $id = _claims_team_trim($c->param('id'));
	my $ans = eval { &subs::intelligence_person_message_seen("$common/agent-claims", $id) }
		|| { ok => 0, error => 'the messages could not be marked seen', unread => 0 };
	if ($ans->{'ok'}) {
		eval { &Websocket::send('server', { agent_claims => 'changed' }) };
	}
	$c->render(json => {
		ok => ($ans->{'ok'} ? 1 : 0),
		seen => ($ans->{'seen'} // ''),
		unread => ($ans->{'unread'} // 0),
		($ans->{'error'} ? (error => $ans->{'error'}) : ()),
	}, status => ($ans->{'ok'} ? 200 : 400));
}

1;
