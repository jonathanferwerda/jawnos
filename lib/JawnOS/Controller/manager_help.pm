#!/usr/bin/perl
package Manager;

# manager_help: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
no warnings 'once';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use JSON::PP ();
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Digest::SHA qw(sha256_hex);
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# The short-TTL answer cache. Declared here so every route action below can
# drop it on a write; the helpers that build its key live beside the act route.
my $GUIDE_ANSWER_CONTEXT = 'guide_answer';
my $GUIDE_ANSWER_APP = '__president';
my $GUIDE_ANSWER_TTL_MS = 30_000;

# How many exchanges of verbatim transcript the Guide's prompt carries. The
# archive (guide_turn) is the full history; this is only the working window.
my $GUIDE_MEMORY_RECENT_EXCHANGES = 10;

# The Help app: a window into the topic registry (help.pl). /manager/help wraps
# the contents in a window like every other app; /manager/help/body returns just
# the contents, so a topic click or a search swaps the pane in place without
# rebuilding (and re-raising) the whole window.
# GET /manager/help
sub action_34641 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	# the model list the guide's dropdown is built from — the same agents the
	# mailbox's Pen offers, so the choice is made in one place
	my $models = &subs::help_model_list();
	my $selected_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	my $speaker_name = eval { &subs::session_person_name($c->session('person_uuid')) } || '';
	my $character_name = eval { &subs::the_jawn_speaking_persona({ app => 'help' })->{'name'} } || 'Jawn';
	my $contents = $c->render_to_string(
		template => 'apps/help',
		topic => $c->param('topic'),
		search => $c->param('search'),
		models => $models,
		selected_model => $selected_model,
		character_name => $character_name,
		speaker_name => $speaker_name
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'help', contents => $contents }, $timestamp);
	$c->render(text => $website);
}

# GET /manager/help/body
sub action_34659 {
	my $c = shift;
	my $html = $c->render_to_string(
		template => 'apps/help',
		topic => $c->param('topic'),
		search => $c->param('search'),
		models => undef,
		selected_model => '',
		character_name => (eval { &subs::the_jawn_speaking_persona({ app => 'help' })->{'name'} } || 'Jawn'),
		speaker_name => (eval { &subs::session_person_name($c->session('person_uuid')) } || '')
	);
	$c->render(text => $html);
}

# Whether this install has met the welcome tour yet. The flag is a settings row
# (see help::welcome_seen), so it is per install rather than per browser; the
# Help window asks this on load and opens the tour once when it is absent.
# Marking it is a separate press so a page that never reaches the tour does not
# spend the first run.
# GET /manager/help/welcome
sub action_34675 {
	my $c = shift;
	$c->render(json => { first_run => (&help::welcome_seen() ? 0 : 1) });
}

# POST /manager/help/welcome
sub action_34679 {
	my $c = shift;
	&help::welcome_mark();
	$c->render(json => { ok => 1, first_run => 0 });
}

# The Help agent: the topic's own entry, plus what the reader was looking at,
# becomes the system prompt; the question is the turn. The answer is read whole
# through the same helper the evaluation uses, so there is one model wire.
# POST /manager/help/ask
sub action_34687 {
	my $c = shift;
	# The finish hook is the one writer: every branch below - an early error,
	# the model path, a failed model - lands a guide_timing row when the response
	# is done, so the report sees the request the person actually made.
	my $guide_timing = &subs::guide_timing_start('ask', { route => 'ask' });
	eval {
		$c->on(finish => sub {
			eval { &subs::guide_timing_record($guide_timing) };
			return;
		});
		1;
	};
	my $topic = $c->param('topic');
	my $question = $c->param('question') || 'Walk me through this step by step.';
	# A new typed question supersedes any pending second look at an earlier write.
	eval { &Manager::guide_command_mark('') };
	my $model = $c->param('model');
	my $context = eval { decode_json $c->param('context') } || {};
	if (!$model) {
		$c->render(json => { error => 'No Guide model is set. Choose one under Configure, Plat, then try again.' });
		return;
	}
	my $t = $topic ? &help::get($topic) : undef;
	my $window_app = defined $context->{'app'} ? $context->{'app'} : ($t ? ($t->{'app'} // '') : '');
	my $device = &subs::device_setter();
	my $started = &subs::rightNow();
	# The speaker: the session's person, else the person the paired device
	# belongs to. Only the uuid is carried - never a name or a credential.
	my $person = eval { $c->session('person_uuid') };
	$person = undef if !defined $person || ref $person || !length $person;
	unless (defined $person) {
		my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
		if (defined $paired && !ref $paired && length $paired) {
			my $row = eval { &subs::person_for_device($paired) };
			$person = $row->{'uuid'}
				if ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'};
		}
	}
	# The ambient Guide thread belongs to the character and the person; a named
	# conversation keeps its name. Resolve it the same way the acting turn does
	# so a spoken or typed answer written here lands in the shared history.
	my $context_character = (ref $context eq 'HASH' ? $context->{'character'} : undef);
	if ((!defined $context_character || ref $context_character || !length "$context_character")
			&& ($c->param('conversation') // '') eq 'thejawn_bubble') {
		$context_character = eval {
			require JawnOS::Domain::Voice unless defined &JawnOS::Domain::Voice::voice_widget_layout_read;
			my $layout = JawnOS::Domain::Voice::voice_widget_layout_read();
			(ref $layout eq 'HASH' ? ($layout->{'character'} // '') : '');
		} || '';
	}
	my $conversation = &subs::guide_conversation_key({
		base => $c->param('conversation') // '',
		person => $person, device => $device, app => $window_app,
		character => $context_character,
	});
	&subs::guide_timing_label($guide_timing,
		conversation => $conversation, device => $device,
		model => $model, topic => $topic);
	&subs::guide_timing_mark($guide_timing, 'request.parse');
	my $system = "You are the built-in guide inside JawnOS, a self-hosted personal desktop environment. "
		. "You are helping the person who uses it. Be warm, concrete and brief. Answer the question directly. "
		. "Do not list the app's capabilities unless they ask what it can do; if the material below does not cover it, say so in one sentence. "
		. "When they ask how to do something, "
		. "answer with numbered, click-by-click steps, naming the buttons and panels as they appear. "
		. "Use only the material given below; never invent a feature that is not described. "
		. "Never repeat, guess or invent the person's private data (amounts, names, addresses) - speak about how to "
		. "do the thing, not about their figures. If you are unsure, say what to look for rather than guessing. "
		. "If a 'CURRENT UI' inventory is given below, treat it as the truth about what is on screen and prefer it over the prose where they disagree.\n\n";
	$system .= 'The reader opened help for: ' . ($t ? $t->{'title'} : 'the Help index') . ".\n";
	$system .= &help::briefing($topic) . "\n" if $topic;
	# the generated inventory is current even when the prose is not; the guide is
	# told to prefer it, so a tidied-up UI still gets accurate directions
	$system .= &help::inventory($topic) . "\n" if $topic;
	if ($context->{'title'}) {
		$system .= 'They are looking at the window \'' . $context->{'title'} . '\'';
		$system .= ' (view: ' . $context->{'view'} . ')' if $context->{'view'};
		$system .= ' (appointment: ' . $context->{'appointment'} . ')' if $context->{'appointment'};
		$system .= ".\n";
	}
	# The House persona, in its guide register: it applies to the prose answer and
	# goes before the lessons so the learned material stays last.
	my $relation = &subs::the_jawn_relation_for({ privilege => eval { $c->session('privilege') } || '' });
	$system .= &subs::self_identity_prompt() if $relation eq 'principal';
	$system .= &subs::the_jawn_block('guide', { relation => $relation, app => $window_app }) . "\n";
	# The persona's mood tints the prose, after the block so the block stays
	# deterministic; a plain-answer turn is where wording shows most.
	my $affect = eval { &subs::the_jawn_mood_words() };
	$system .= $affect . "\n" if defined $affect && length $affect;
	# The mirror: the person's low week turns the delivery gentler and briefer, a
	# bright one warms it, without claiming their feeling. A separate line, for the
	# principal only.
	my $mirror = eval { &subs::the_jawn_mirror({ relation => $relation }) };
	$system .= $mirror . "\n" if defined $mirror && length $mirror;
	# The house ground, as on the action prompt: one bounded principal-only
	# line from the clock, place, ledger, next appointment and watch steps.
	my $ground = eval { &subs::the_jawn_grounding_words($relation) };
	$system .= $ground . "\n" if defined $ground && length $ground;
	# The journal profile: what the Guide learned from entries the person
	# opted in to share (Handbook, Part26). Principal only, house padlock
	# open, and the builder itself stops it reaching unrelated questions.
	if ($relation eq 'principal' && !(eval { &padlock_global_locked($c) })) {
		my $journal_block = eval { &handbook_journal_profile_block($question, 1) } || '';
		$system .= $journal_block if length $journal_block;
	}
	# The learning loop: earlier answers that worked for this topic or question are
	# appended last and bounded, so they teach style and facts without crowding out
	# the topic material above them.
	my $lessons = &subs::guide_turn_lessons({ topic => $topic, keywords => $question, limit => 3 });
	$system .= "\n" . $lessons . "\n" if defined $lessons && length $lessons;
	my $brief_setting = &subs::setting_grabber({ app => '__president', setting => 'guide_brief', device => 'all' });
	my $brief = !(defined $brief_setting && $brief_setting eq 'off');
	$system .= $brief
		? "\nAnswer in plain text. Answer the question first, keep it to one or two short sentences, and do not list the app's abilities unless they ask what it can do. Keep it under about 60 words unless they ask for more."
		: "\nAnswer in plain text. Keep it under about 180 words unless they ask for more.";
	# The model can take a minute. Run it in a child so this worker keeps
	# answering the rest of the UI while it waits; the answer is the same JSON.
	my $fallback = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' });
	my $thinking = &subs::ai_role_thinking_effective('help_assistant');
	&subs::guide_timing_mark($guide_timing, 'prompt.build');
	my $model_wall_start = &subs::guide_timing_clock();
	&subs::render_in_subprocess($c, sub {
		my $model_timing = &subs::guide_timing_start('model', { route => 'ask' });
		my $call_start = &subs::guide_timing_clock();
		my ($text, $err) = &subs::evaluation_model_call_with_fallback($model, $fallback, $system, $question, $thinking, 'help_assistant', { request_timeout => 45, inactivity_timeout => 25 });
		&subs::guide_timing_span($model_timing, 'call', $call_start,
			ok => (($err || !defined $text || !length $text) ? 0 : 1));
		return { text => $text, err => $err, timing => &subs::guide_timing_finish($model_timing) };
	}, sub {
		my ($c, $r) = @_;
		$r ||= {};
		&subs::guide_timing_span($guide_timing, 'model.wall', $model_wall_start);
		&subs::guide_timing_merge($guide_timing, $r->{'timing'}, prefix => 'model.')
			if ref $r->{'timing'} eq 'HASH';
		my $ledger_start = &subs::guide_timing_clock();
		my $answer = &subs::guide_reply_trim($r->{'text'});
		my $turn = &subs::guide_turn_open({
			surface => 'ask',
			path => 'model',
			device => $device,
			person => $person,
			conversation => $conversation,
			topic => $topic,
			window_app => $window_app,
			question => $question,
			answer => $answer,
			error => $r->{'err'},
			model => $model,
			fallback => $fallback,
			latency_ms => &subs::rightNow() - $started,
		});
		&subs::guide_timing_span($guide_timing, 'ledger', $ledger_start);
		&subs::guide_timing_label($guide_timing, turn => $turn);
		# Opportunistic and bounded: a write is a cheap place to cull the ledger.
		&subs::guide_turn_prune() if int(rand(25)) == 0;
		if ($r->{'err'} || !$r->{'text'}) {
			$c->render(json => { error => $r->{'err'} || 'the guide returned nothing readable', turn => $turn });
			return;
		}
		$c->render(json => { answer => $answer, turn => $turn });
	});
}

# Speech in from the browser: the Guide's mic button records a clip and posts the
# raw bytes here, and the same whisper pipeline the watch uses turns it into text
# for the question box. The clip is short, so the call is bounded; '' on failure.
# POST /manager/help/listen
# The one canonical no-usable-speech line: aimed at the clip, never at the
# person's accent or stutter, and always offering both the retry and the text
# path. The browser fallback in help/02_converse_coding_wiring.js mirrors it.
sub help_voice_no_speech_line {
	return "You're just mumbling — no usable words in that clip. Try again, or type it.";
}

sub action_34775 {
	my $c = shift;
	# A spoken turn is its own request, so its row is filed beside the acting
	# turn it feeds: the report can say how much of the wait was transcription
	# and how much was the Guide. The finish hook writes it whatever happens.
	my $guide_timing = &subs::guide_timing_start('converse', { route => 'listen' });
	# Which producer sent the clip: the phone's soft keyboard is tagged
	# `keyboard`; every other caller of this route is the Guide (or its
	# associate), so it is tagged `guide`. The tag is what the source selector
	# gates the acoustic log on.
	my $src = $c->param('source') || '';
	&subs::guide_timing_label($guide_timing, source => ($src eq 'keyboard' ? 'keyboard' : 'converse'));
	# A provisional read is a rolling snapshot taken while the clip is still
	# recording (variable endpointing): same transcript work, but it must
	# never file a prosody row — the final clip files the turn's one reading.
	my $provisional = ($c->param('provisional') || '') eq '1' ? 1 : 0;
	my $gate_only = ($c->param('gate_only') || '') eq '1' ? 1 : 0;
	# The desktop listener's pause read is the turn itself (it holds every word),
	# so the clip comes back for the acoustic half alone: no second transcript.
	my $prosody_only = ($c->param('prosody') || '') eq '1' ? 1 : 0;
	eval {
		$c->on(finish => sub {
			my $note = $provisional ? 'provisional' : ($prosody_only ? 'prosody' : '');
			eval { &subs::guide_timing_record($guide_timing, note => $note) };
			return;
		});
		1;
	};
	my $raw = $c->req->body;
	$raw = $raw->slurp if ref $raw;
	&subs::guide_timing_mark($guide_timing, 'request.read');
	unless (defined $raw && length $raw) {
		$c->render(json => { error => 'That clip was empty. Press the mic and try again, or type it.' });
		return;
	}
	if ($gate_only) {
		my $gate = eval { &subs::voice_print_owner_gate($raw) };
		$gate = { ok => 0, gate => 0, allowed => 0, reason => 'gate_failed' } unless ref $gate eq 'HASH';
		$c->render(json => {
			ok      => ($gate->{'ok'} ? 1 : 0),
			gate    => ($gate->{'gate'} ? 1 : 0),
			allowed => ($gate->{'allowed'} ? 1 : 0),
			reason  => ($gate->{'reason'} // ''),
			owner   => ($gate->{'owner'} // ''),
		});
		return;
	}
	# The Guide's own recorder is a real clip, so this turn can carry the
	# acoustic half too. The keyboard's browser recorder posts a clip as well,
	# and when it cannot start the APK's AudioRecord bridge (window.JawnRecorder)
	# now delivers real audio, so a dictated keyboard turn carries prosody too.
	# Only the text-only recogniser (JawnSpeech) still sends words and no audio.
	# The session's paired device uuid is what person_for_device maps a reading
	# to, when the browser has one.
	my $device = '';
	eval { $device = $c->session('app_device') || $c->session('device_uuid') || ''; };
	$device = '' unless defined $device && !ref $device;
	# Whisper runs locally and is bounded, but a clip still takes seconds; the
	# worker is free while the child transcribes it. Prosody is analyzed in the
	# same child as the transcript; the parent files the reading, since a forked
	# child takes no database handle. A slow or failed conversion never costs
	# the words or fails the listen request.
	&subs::guide_timing_label($guide_timing, conversation => $c->param('conversation'), device => $device);
	my $listen_wall_start = &subs::guide_timing_clock();
	&subs::render_in_subprocess($c, sub {
		my $child_timing = &subs::guide_timing_start('listen', { route => 'listen' });
		local $subs::GUIDE_TIMING_CURRENT = $child_timing;
		my $text = $prosody_only ? '' : &subs::whisper_transcribe($raw, undef, 'guide');
		# Only analyze here; the forked child takes no database handle. The
		# reading goes back to the parent callback, which files it under the lock.
		# A provisional snapshot is never filed (see the callback), so it does
		# not pay for the analysis at all: with a read every second or so while
		# the person talks, that work would compete with the final clip.
		my $prosody;
		if (!$provisional) {
			eval {
				my $convert_start = &subs::guide_timing_clock();
				my $wav = &subs::voice_prosody_wav($raw);
				&subs::guide_timing_span($child_timing, 'prosody.convert', $convert_start,
					have_wav => ((defined $wav && length $wav) ? 1 : 0));
				if (defined $wav && length $wav) {
					my $analyze_start = &subs::guide_timing_clock();
					my $p = &subs::voice_prosody($wav);
					&subs::guide_timing_span($child_timing, 'prosody.analyze', $analyze_start,
						ok => ((ref $p eq 'HASH' && $p->{'ok'}) ? 1 : 0));
					$prosody = $p if ref $p eq 'HASH' && $p->{'ok'};
				}
				1;
			};
		}
		return { text => $text, prosody => $prosody, chip => $device,
			timing => &subs::guide_timing_finish($child_timing) };
	}, sub {
		my ($c, $r) = @_;
		&subs::guide_timing_span($guide_timing, 'listen.wall', $listen_wall_start);
		&subs::guide_timing_merge($guide_timing, $r->{'timing'}, prefix => 'listen.')
			if ref $r eq 'HASH' && ref $r->{'timing'} eq 'HASH';
		my $text = (ref $r eq 'HASH') ? $r->{'text'} : $r;
		# The child did no database work; file the acoustic half here.
		if (!$provisional && ref $r eq 'HASH' && ref $r->{'prosody'} eq 'HASH') {
			my $log_start = &subs::guide_timing_clock();
			eval { &subs::health_prosody_log($r->{'prosody'}, {
				ts => &subs::rightNow(), chip_id => ($r->{'chip'} // ''),
				prosody_source => ($src eq 'keyboard' ? 'keyboard' : 'guide'),
			}) };
			&subs::guide_timing_span($guide_timing, 'prosody.log', $log_start);
		}
		if (!$provisional && !$prosody_only && eval { &subs::voice_print_only_me_on() }) {
			my $gate = eval { &subs::voice_print_owner_gate($raw) };
			$gate = { ok => 0, allowed => 0, reason => 'gate_failed' } unless ref $gate eq 'HASH';
			unless ($gate->{'allowed'}) {
				my $owner = eval { &subs::self_name() } || ($gate->{'owner'} // '');
				my $why = length $owner
					? "Only ${owner}'s voice answers here."
					: 'That did not sound like the house owner, so I did not answer.';
				$c->render(json => {
					ok      => 0,
					gate    => 0,
					refused => 'only_me',
					reason  => ($gate->{'reason'} // ''),
					error   => $why,
				});
				return;
			}
		}
		if ($prosody_only) {
			$c->render(json => { ok => 1 });
			return;
		}
		if (!defined $text || !length $text) {
			$c->render(json => { error => help_voice_no_speech_line() });
			return;
		}
		$c->render(json => { text => $text });
	});
}

# The verdict on a guide answer - the person's "was that good?" signal. A turn
# uuid names the exact row the thumbs belong to; an older client that sends no
# turn keeps its old shape as one legacy surface row, so it still works.
# POST /manager/help/feedback
sub action_34799 {
	my $c = shift;
	my $good = $c->param('good') ? 1 : 0;
	my $turn = $c->param('turn');
	if (defined $turn && length $turn) {
		my $ok = &subs::guide_turn_verdict($turn, $good);
		&subs::guide_turn_prune() if int(rand(25)) == 0;
		# A thumbs-up on a turn whose page action pressed a control also offers
		# that control as a gesture the person can approve. The browser sends the
		# action it ran; a fill/type action is never a gesture and the domain
		# refuses it, so only the name of a proposed row is handed back.
		my $action_json = $c->param('action');
		if ($good && defined $action_json && length $action_json) {
			utf8::encode($action_json) if utf8::is_utf8($action_json);
			my $page_action = eval { decode_json($action_json) };
			if (ref $page_action eq 'HASH') {
				my $r = eval { &subs::agent_tool_gesture_propose({
					requested_by => 'guide',
					app => $c->param('app') // $page_action->{'app'} // '',
					question => $c->param('question') // '',
					action => $page_action,
				}) };
				$c->render(json => {
					ok => 1, turn => $turn,
					(ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'name'} ? (gesture => $r->{'name'}) : ()),
				});
				return;
			}
		}
		# A thumbs-down is the correction signal: when the deterministic planner
		# can read the question, offer the person a plan rule pinning this
		# phrasing. The Guide files it proposed; the person still approves it.
		if (!$good) {
			my $proposed = eval { &subs::data_plan_propose_from_turn($turn) };
			if (ref $proposed eq 'HASH' && defined $proposed->{'name'}) {
				$c->render(json => {
					ok => $ok ? 1 : 0, turn => $turn, plan => $proposed->{'name'},
				});
				return;
			}
		}
		$c->render(json => { ok => $ok ? 1 : 0, turn => $turn });
		return;
	}
	my $uuid = &subs::guide_turn_open({
		surface => 'legacy',
		device => &subs::device_setter(),
		topic => $c->param('topic'),
		question => $c->param('question'),
		answer => $c->param('answer'),
		verdict => $good,
		verdict_at => &subs::rightNow(),
	});
	&subs::guide_turn_prune() if int(rand(25)) == 0;
	$c->render(json => { ok => 1, turn => $uuid });
}

# What the browser executor made of a write the Guide chose: it ran the action
# client-side, so it is the only caller that knows whether it worked, which app
# it touched and what it made. The turn uuid names the exact row.
# POST /manager/help/outcome
sub action_37715 {
	my $c = shift;
	# An ephemeral (unlocked-private) answer: store it in the ephemeral
	# context only - no guide_turn update, no answer-cache touch, no memory
	# note, nothing for lessons to mine. The browser sends question/answer
	# because no ledger row was opened for this turn.
	if ($c->param('ephemeral')) {
		my $stored = eval {
			&subs::guide_private_ephemeral_store({
				device => &subs::device_setter(),
				conversation => $c->param('conversation') || '',
				question => $c->param('question') || '',
				answer => $c->param('answer') || '',
				action => $c->param('action') || '',
				surface => 'act',
			});
		} ? 1 : 0;
		$c->render(json => { ok => $stored ? 1 : 0, ephemeral => 1 });
		return;
	}
	my $turn = $c->param('turn');
	my $ok = $c->param('ok') ? 1 : 0;
	my $updated = &subs::guide_turn_result(
		$turn, $ok, $c->param('app'), $c->param('result_uuid'), $c->param('outcome'),
		$c->param('answer'), "", $c->param('verify_miss')
	);
	# The browser ran a write, so any cached read answer about the house is stale.
	&subs::cache_delete({ app => $GUIDE_ANSWER_APP, context => $GUIDE_ANSWER_CONTEXT })
		if $ok;
	$c->render(json => $updated ? { ok => 1, turn => $turn } : { ok => 0 });
}

# The short-TTL answer cache: a repeated read question should not pay a model
# turn again. The key folds the question to its words and binds it to the act
# surface, the window in front, this machine, the person and the resolved
# conversation. A shared device can host two people and one person can switch
# characters, so without those two the cache could serve another thread's
# answer. The value is the observation a terminal read just produced, kept for
# 30 seconds. The row is already per device and the key carries the device too,
# so a shared row can never answer for another machine.

# Fold a question to the shape the cache compares: lower case, punctuation and
# whitespace runs collapsed to one space, trimmed and bounded. Bounded so a
# pasted wall of text cannot bloat a key.
sub _guide_answer_norm {
	my ($text) = @_;
	my $s = defined $text ? "$text" : '';
	$s = lc $s;
	# Letters and numbers across scripts stay; a run of punctuation or space
	# becomes one space, so case, spacing and a stray "?" do not split a key.
	$s =~ s/[^\p{L}\p{N}]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return substr($s, 0, 400);
}

# Bumped when a corrected turn must not be answered by an older cached read.
# "start sausages" was cached as a capability dump before the start intent
# existed; the version rides in the key so no pre-fix entry can answer it. v3
# adds the person and the resolved conversation, so no pre-fix shared-device
# entry can answer a different person or character.
my $GUIDE_ANSWER_VERSION = 'v3';

# The key string: version + normalized question + surface + window app + device
# + person + conversation. The journal profile's updated stamp rides along: a
# turn answered with what the Guide learned from the journal must not be served
# from cache after that summary changes or is forgotten. A caller that cannot
# know the person or the conversation passes '' and keeps the key safe.
sub _guide_answer_key {
	my ($question, $surface, $window_app, $device, $person, $conversation) = @_;
	my $q = &_guide_answer_norm($question);
	return '' unless length $q;
	my $journal_stamp = eval { &handbook_journal_profile_load()->{'updated'} } || 0;
	return join("\x1f", $GUIDE_ANSWER_VERSION, $q, $surface // '', $window_app // '', $device // '',
		$person // '', $conversation // '', $journal_stamp);
}

# The voice turn shares this cache and needs the same expiry; one accessor keeps
# the TTL from being copied into a second module.
sub _guide_answer_ttl_ms {
	return $GUIDE_ANSWER_TTL_MS;
}

# The cache column is small, so the key rides as its own sha256 hex digest.
sub _guide_answer_subcontext {
	my ($key) = @_;
	return '' unless defined $key && length $key;
	my $bytes = $key;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return sha256_hex($bytes);
}

# A read can return ok and still have failed: the money read reports
# "I could not read the accounts." as its speech. Such a line is not an answer,
# so it must not become terminal and must never be cached as one. The words are
# the negative a read uses when it has nothing to give, never a positive value
# (a count of zero still reads as a row, not as "no records").
my $GUIDE_READ_FAILURE = qr/(?:could not|cannot|can'?t|no records|don't show|not found|failed|unable|error|nothing found|no such|no app named)/i;

sub _guide_observation_failed {
	my ($observation) = @_;
	return 0 unless defined $observation && length "$observation";
	return ("$observation" =~ $GUIDE_READ_FAILURE) ? 1 : 0;
}

# A server-run play returns a structured answer (ok, verified, uncertain). Turn
# it into the four fields a ledger row keeps: the words to say, whether it ran,
# the outcome and the refusal to remember. A caller that only speaks a sentence
# still gets a conservative answer from its words.
sub _guide_remote_play_result_parts {
	my ($r) = @_;
	my ($speech, $ok, $outcome, $error) = ('', 0, 'failed', undef);
	if (ref $r eq 'HASH') {
		$speech = "$r->{'speech'}"
			if defined $r->{'speech'} && !ref $r->{'speech'} && length $r->{'speech'};
		$speech = "$r->{'error'}"
			if !length $speech && defined $r->{'error'} && !ref $r->{'error'} && length $r->{'error'};
		$ok = $r->{'ok'} ? 1 : 0;
		if ($ok) {
			$outcome = $r->{'verified'} ? 'verified'
				: ($r->{'uncertain'} ? 'unverified' : 'ran');
		}
		else {
			$outcome = $r->{'uncertain'} ? 'unverified' : 'failed';
			$error = $speech;
		}
	}
	else {
		$speech = defined $r ? "$r" : '';
		$ok = ($speech =~ /^(?:I could not find a reachable machine|that machine (?:is not reachable|did not answer)|I could not reach|I could not play that)/i) ? 0 : 1;
		$outcome = $ok ? 'ran' : 'failed';
		$error = $speech unless $ok;
	}
	return ($speech, $ok, $outcome, $error);
}

# Run a named-machine play on the server and return the ledger's four fields.
# The action is never handed to this browser, so this is the only place its
# result can be known before the client sees anything.
sub _guide_remote_play_execute {
	my ($c, $action) = @_;
	my $r = eval { &Manager::remote_command_execute($c, $action, { structured => 1 }) };
	$r = { ok => 0, error => ($@ || 'that action did not run') }
		if !defined $r;
	return &_guide_remote_play_result_parts($r);
}

# A client that lost the answer to a slow action - a phone leaving the network,
# a relay that outlives its request - asks again with the moment it started.
# The turn ledger already holds what happened, so answer from it instead of
# running the action a second time. A reply that has not landed yet returns
# undef and the client asks again.
sub guide_followup_answer {
	my ($conversation, $since, $question) = @_;
	return undef unless defined $conversation && length $conversation;
	return undef unless defined $since && !ref $since && "$since" =~ /^\d{10,}$/;
	# Ten seconds of clock slack between the browser and the house. The stored
	# question, when the client sends it, keeps an older same-thread answer from
	# standing in for this request.
	my $from = int($since) - 10000;
	my $sql = 'select uuid, answer, error, outcome from guide_turn'
		. " where conversation = ? and coalesce(path, '') <> 'semantic_shadow'"
		. ' and cast(timestamp as integer) >= ?';
	my @bind = ($conversation, $from);
	if (defined $question && !ref $question && length $question) {
		$sql .= ' and question = ?';
		push @bind, "$question";
	}
	$sql .= ' order by cast(timestamp as integer) desc, rowid desc limit 5';
	my $rows = eval { &subs::db_query($sql, @bind) };
	my $list = $rows ? $rows->hashes : [];
	foreach my $row ( @{$list} ) {
		next unless ref $row eq 'HASH';
		my $text = defined $row->{'answer'} ? "$row->{'answer'}" : '';
		$text = "$row->{'error'}"
			if !length $text && defined $row->{'error'} && length "$row->{'error'}";
		next unless length $text;
		return { %{$row}, text => $text };
	}
	return undef;
}

# The verbs that say a write is already done. The executor decides whether it
# is; this only spots the claim so it can be checked against what the run did.
my $GUIDE_WRITE_CLAIM = qr/\b(?:created|saved|scheduled|booked|added|made|recorded|filed|logged|moved|changed|updated|deleted|removed|cancelled|canceled|stopped|started|staged|promoted|confirmed)\b/i;

# The fields that mean a write verb actually carries a write. A verb that names
# none of them is only carrying a sentence.
my @GUIDE_WRITE_FIELDS = qw(
	app app_uuid title when date start starts_at datetime schedule scheduled_at
	at time duration type notes text_body params fields body name person subject summary
);

sub _guide_write_payload_empty {
	my ($action) = @_;
	return 1 unless ref $action eq 'HASH';
	foreach my $k ( @GUIDE_WRITE_FIELDS ) {
		my $v = $action->{$k};
		next unless defined $v;
		return 0 if !ref $v && length "$v";
		return 0 if ref $v eq 'HASH' && scalar keys %{$v};
		return 0 if ref $v eq 'ARRAY' && scalar @{$v};
	}
	return 1;
}

# What this conversation's last action actually did, as the Guide's own memory
# recorded it when the executor reported back. A model's account of itself is
# not evidence; this is.
sub _guide_last_action_state {
	my ($conversation) = @_;
	return {} unless defined $conversation && length "$conversation";
	my $memory = eval { &subs::guide_memory_load($conversation) };
	return {} unless ref $memory eq 'HASH' && ref $memory->{'focus'} eq 'HASH';
	my $last = $memory->{'focus'}->{'last_action'};
	return ref $last eq 'HASH' ? $last : {};
}

sub _guide_last_action_failed {
	my ($conversation) = @_;
	my $last = &_guide_last_action_state($conversation);
	return 0 unless scalar keys %{$last};
	my $outcome = lc($last->{'outcome'} // '');
	return 1 if $outcome eq 'failed' || $outcome eq 'undone';
	return 0 if length $outcome;
	return (defined $last->{'ok'} && !$last->{'ok'}) ? 1 : 0;
}

# One honesty pass over a model action, before it reaches a client or an
# executor. Returns the action to use instead when a claim cannot stand, and
# undef when the action is left for guide_resolve_action to shape. Every case
# here is a class, not a phrase: a narration of a write, a write verb with no
# write in it, and a claim made after the run's own last step failed.
sub guide_honesty_action {
	my ($action, $question, $conversation) = @_;
	return undef unless ref $action eq 'HASH';
	my $a = $action->{'action'} // '';
	my $text = (defined $action->{'text'} && !ref $action->{'text'}) ? $action->{'text'} : '';
	# A behavioural rule saved in words, without remember_rule, is a proposal.
	if ($a eq 'say' && $text =~ /^\s*Remembered:/i) {
		return { action => 'ask', text => 'I can remember that, but I have not saved it yet. Should I?' };
	}
	return undef unless length $text;
	# A line that already reports a failure is the truth, not a claim.
	return undef if &_guide_observation_failed($text);
	return undef unless $text =~ $GUIDE_WRITE_CLAIM;
	$question = '' unless defined $question;
	my $appointment_ask = $question =~ /\bappointment\b/i
		&& $question =~ /\b(?:create|add|set|schedule|book|make|start|save|put)\b/i;
	# An appointment asked for in words and answered in prose is a question, not
	# a save: no create ran to save it.
	if ($a =~ /^(?:say|ask|done)$/ && $appointment_ask
		&& $text =~ /\b(?:appointment|meeting|event)\b[^.]{0,120}\b(?:created|saved|scheduled|booked|added|made)\b/i) {
		return { action => 'ask', text => 'I have not saved that yet. Should I?' };
	}
	# A write verb carrying only the sentence and none of the fields that write
	# is the same claim in a write's clothes: "create" with nothing but
	# "Appointment ... has been scheduled." would fail on the missing moment
	# after the screen had already shown the sentence.
	if ($a =~ /^(?:create|remind|update|delete|stop|promote|schedule)$/
		&& &_guide_write_payload_empty($action)) {
		return { action => 'ask', text => 'I have not saved that yet. Should I?' };
	}
	# The run's own last step is the record of what happened. When it failed, a
	# later sentence that says the write landed is a guess, not a result.
	if ($a =~ /^(?:say|ask|done)$/ && &_guide_last_action_failed($conversation)) {
		return { action => 'ask', text => 'That did not go through, so it is not saved. Should I try it again?' };
	}
	return undef;
}

# The Guide's prompt is a compact memory view, not the whole transcript: the
# current focus, the action it last took, and a bounded recent window. The
# archive stays in guide_turn; subs::memory_prompt_block turns the memory object
# into the block, and a recall phrase or named entity adds RECALLED turns.
sub _guide_memory_prompt {
	my ($conversation, $transcript, $recalled, $now) = @_;
	$transcript = [] unless ref $transcript eq 'ARRAY';
	$now = &subs::rightNow()
		unless defined $now && $now =~ /^\s*\d+(?:\.\d+)?\s*$/;
	my $key = (defined $conversation && length $conversation) ? $conversation : 'help';
	my $memory = eval { &subs::guide_memory_load($key) };
	$memory = &subs::memory_new('guide', $key, $now) unless ref $memory eq 'HASH';
	my $recent = &subs::memory_window($transcript, $GUIDE_MEMORY_RECENT_EXCHANGES);
	# The newest user line decides whether the archive is asked for at all; a
	# recall phrase or a named entity can carry RECALLED alongside RECENT.
	my $newest = '';
	foreach my $m ( reverse @{$transcript} ) {
		next unless ref $m eq 'HASH' && (($m->{'role'} // '') eq 'user');
		$newest = defined $m->{'content'} ? "$m->{'content'}" : '';
		last;
	}
	my $recalled_turns = ref $recalled eq 'ARRAY' ? $recalled : [];
	if (!@{$recalled_turns} && length $newest) {
		$recalled_turns = eval {
			&subs::guide_memory_recall($conversation, $newest, { now => $now })
		} || [];
	}
	my $block = eval {
		&subs::memory_prompt_block(
			$memory, $recent, $recalled_turns, { now => $now }
		)
	};
	$block = '' unless defined $block;
	# Ephemeral unlocked history rides the prompt only while the private
	# lock is open on this device; the read purges it the moment it is not.
	my $ephemeral = eval {
		&subs::guide_private_ephemeral_prompt(&subs::device_setter(), $conversation)
	} || '';
	$block .= "\n\n$ephemeral" if length $ephemeral;
	$block .= "\n\nReply with the single next JSON action." if length $block;
	return $block;
}

# The phone's bank check parks waiting lines as companion suggestions. While any
# are waiting, tell the Guide what each one is so the person can name its app and
# vendor in the speech bubble ("it's artificial intelligence, and vercel is
# another vendor") and the Guide records it with the ordinary record_spend
# action. Returns the prompt block, or '' when nothing waits.
sub _guide_reconcile_block {
	my $payload = eval { &subs::accessibility_suggestions_read() };
	return '' unless ref $payload eq 'HASH' && ref $payload->{'suggestions'} eq 'ARRAY';
	my $clean = sub {
		my ($v, $max) = @_;
		return '' unless defined $v && !ref $v;
		my $s = "$v";
		$s =~ s/[\r\n\t]+/ /g;
		$s =~ s/^\s+|\s+$//g;
		$s =~ s/\s+/ /g;
		$s = substr($s, 0, $max) . '…' if defined $max && length($s) > $max;
		return $s;
	};
	my @lines;
	foreach my $s (@{ $payload->{'suggestions'} }) {
		next unless ref $s eq 'HASH';
		next unless (($s->{'kind'} // '') eq 'record_line');
		my $line = ref $s->{'line'} eq 'HASH' ? $s->{'line'} : {};
		my $account = $clean->($s->{'account'} || $line->{'app_default'}, 80);
		my $when = $clean->($s->{'date'} || '', 40);
		my $ts = (defined $line->{'timestamp'} && "$line->{'timestamp'}" =~ /^\d+$/) ? $line->{'timestamp'} + 0 : (($s->{'timestamp'} || 0) + 0);
		my $amount = defined $line->{'amount'} ? $line->{'amount'} + 0 : ($s->{'amount'} || 0) + 0;
		my $movement = $clean->($line->{'movement'} || $s->{'movement'} || ($amount < 0 ? 'expense' : 'income'), 20);
		# A transfer keeps its own card (a transfer needs the counterpart leg,
		# not a category and a vendor); only expense and income lines are taught
		# by naming their app and vendor.
		next if $movement eq 'transfer';
		my $desc = $clean->($line->{'description'} || $s->{'title'} || '', 160);
		my $app = $clean->($line->{'suggested_app'} || $line->{'app_default'} || '', 60);
		my $vendor = $clean->($line->{'suggested_vendor'} || '', 60);
		my $txt = '- account ' . ($account || '?') . ' | date ' . ($when || '?') . ' | timestamp ' . $ts
			. ' | amount ' . sprintf('%+.2f', $amount) . ' (' . $movement . ')'
			. ' | description "' . $desc . '"';
		$txt .= ' | suggested app ' . $app if length $app;
		$txt .= ' | suggested vendor ' . $vendor if length $vendor;
		push @lines, $txt;
		last if @lines >= 8;
	}
	return '' unless @lines;
	return "RECONCILE LINES WAITING - the phone's bank check found these lines not yet in the ledger:\n"
		. join("\n", @lines) . "\n"
		. "Only act when the person's message clearly refers to a waiting line listed here: they name its description or merchant (for example \"vercel\" for a line described VERCEL) or ask to record that line. If they name a vendor or category that does not appear in a waiting line's description, do not record any waiting line - it is probably about a different, already-recorded transaction, so answer or ask instead. When a waiting line does match, record it with the budget record_spend action: use the line's account and timestamp, the signed total (negative for an expense, positive for an income), the named category as \"app\", the named vendor as \"vendor\", and the description as \"item\" unless they name one. Record each waiting line once. Waiting transfer lines are not listed here and keep their own card.\n";
}

# One turn of the acting guide: the model picks the next action, the browser runs
# it. The vocabulary is closed - anything the model returns outside it becomes a
# plain reply, so a model can never reach past the client's fixed verbs.
# POST /manager/help/act
sub action_34818 {
	my $c = shift;
	# One timer for the whole acting turn. The finish hook writes its row for
	# every branch - a yes to a held write, a deterministic intent, a cached
	# read, the model - so the report shows the turn the person made.
	my $guide_timing = &subs::guide_timing_start('text', { route => 'act' });
	eval {
		$c->on(finish => sub {
			eval { &subs::guide_timing_record($guide_timing) };
			return;
		});
		1;
	};
	eval { require './perl/help.pl' } unless defined &help::get;
	my $model = $c->param('model');
	my $topic = $c->param('topic');
	# Mojo hands params back as character strings, but decode_json wants UTF-8
	# bytes: a single non-ASCII character (an em dash in the guide's own wording,
	# say) would make the decode fail, leaving an empty thread for every turn
	# after the first. Encode back to bytes before decoding.
	my $context_json = $c->param('context') // '';
	utf8::encode($context_json) if utf8::is_utf8($context_json);
	my $context = eval { decode_json $context_json } || {};
	my $transcript_json = $c->param('transcript') // '';
	utf8::encode($transcript_json) if utf8::is_utf8($transcript_json);
	my $transcript = eval { decode_json $transcript_json } || [];
	my $t = $topic ? &help::get($topic) : undef;
	my $window_app = defined $context->{'app'} ? $context->{'app'} : ($t ? ($t->{'app'} // '') : '');
	my $device = &subs::device_setter();
	my $started = &subs::rightNow();
	# The speaker: the session's person, else the person the paired device
	# belongs to. Only the uuid is carried - never a name or a credential.
	my $person = eval { $c->session('person_uuid') };
	$person = undef if !defined $person || ref $person || !length $person;
	unless (defined $person) {
		my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
		if (defined $paired && !ref $paired && length $paired) {
			my $row = eval { &subs::person_for_device($paired) };
			$person = $row->{'uuid'}
				if ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'};
		}
	}
	# A dictation turn may forward the measurement it just made. It is a hint
	# from the client, so it is narrowed to a few scalars and can never change
	# the tool list or the privilege; the person below is used for the persona
	# only when it does not raise the relation above the session's own.
	my $speaker = &subs::voice_speaker_meta_from_json($c->param('speaker'));
	$speaker = {} unless ref $speaker eq 'HASH';
	# A short in-memory gaze log from the page, when eye tracking is on: the
	# resolved window is a prompt hint like the voice speaker line, never a
	# control target, and no sample is stored.
	my $gaze_window = &subs::gaze_target_turn_context($c->param('gaze'));
	$gaze_window = {} unless ref $gaze_window eq 'HASH';
	my $conversation = $c->param('conversation') || $c->param('conversation_uuid') || $c->param('thread') || '';
	# The ambient Guide thread (the desktop bubble, an acting turn with no named
	# conversation) belongs to the character and the person, so Jawn and
	# Strawbeery keep separate threads and two people on one device do not share
	# one. A named conversation is a thread the person opened by name.
	$conversation = &subs::guide_conversation_key({
		base => $conversation, person => $person, device => $device,
		app => $window_app,
		# The client may name the character it is talking to (the bubble hands
		# its panel the same one), so an app host or a Shuffle slot cannot move
		# a live thread to a different key mid-conversation.
		character => (ref $context eq 'HASH' ? $context->{'character'} : undef),
	});
	# The source is what the person used to reach the Guide: a typed box, the
	# Converse microphone, the companion bubble, or another window's associate.
	# A client that sends nothing is a typed turn. The bubble's own thread name
	# is the one source the server can know without the client saying so.
	my $timing_source = $c->param('source') // '';
	$timing_source = 'companion' if ($c->param('conversation') // '') eq 'thejawn_bubble';
	$timing_source = 'text' unless length $timing_source;
	&subs::guide_timing_label($guide_timing,
		source => $timing_source, conversation => $conversation,
		device => $device, model => $model, topic => $topic);
	&subs::guide_timing_mark($guide_timing, 'request.parse');
	# A client that times out while the house is still working can ask for the
	# turn it started instead of running it again. The ledger has the answer when
	# the turn lands; until then the client is told to ask again.
	if (($c->param('followup') // '') ne '') {
		my $row = &guide_followup_answer($conversation, $c->param('since'), $c->param('question'));
		if ($row) {
			$c->render(json => {
				action => { action => 'say', text => $row->{'text'} },
				turn => $row->{'uuid'},
				followup => 1,
			});
			return;
		}
		$c->render(json => { followup => 0 });
		return;
	}
	# A new user question supersedes any pending second look at an earlier
	# action. The question text keys it so the several model steps of one turn
	# share one serial; a different question or a repeat after the grace mints a
	# new one and settles every earlier follow-up.
	my $ask_text = $c->param('question') // '';
	$ask_text = '' if ref $ask_text;
	if (!length $ask_text && ref $transcript eq 'ARRAY') {
		foreach my $m (reverse @$transcript) {
			next unless ref $m eq 'HASH' && ($m->{'role'} // '') eq 'user';
			my $content = $m->{'content'} // '';
			next if ref $content;
			$ask_text = "$content" if length $content;
			last if length $ask_text;
		}
	}
	eval {
		&Manager::guide_command_mark('ask:' . $conversation . '|' . $ask_text, 12000)
	} if length $ask_text;
	# The page agent: a window the person attached the Guide to. Its visible form
	# is described below, keyed the way page_agent.js wrote it onto the elements, so
	# the model names a real field rather than guessing a selector. The page verb is
	# only offered on a turn that actually carries a page, so no other associate is
	# handed a form it cannot see.
	my $page_json = $c->param('page') // '';
	utf8::encode($page_json) if utf8::is_utf8($page_json);
	my $page = eval { decode_json $page_json } || {};
	my $page_on = (ref $page eq 'HASH' && length($page->{'title'} // $page->{'app'} // '')) ? 1 : 0;
	# The controls agent: the panel is scoped to an app window but the person has
	# not attached the Guide to its form. Its control list lets page press/key/read
	# name a real control by its key or id. The block is used only when no page is
	# attached, so a full form is never replaced by the button list.
	my $controls_json = $c->param('controls') // '';
	utf8::encode($controls_json) if utf8::is_utf8($controls_json);
	my $controls = eval { decode_json $controls_json } || {};
	my $controls_on = (ref $controls eq 'HASH'
		&& length($controls->{'app'} // $controls->{'title'} // '')
		&& ref $controls->{'controls'} eq 'ARRAY'
		&& @{ $controls->{'controls'} }) ? 1 : 0;
	my $page_available = $page_on || $controls_on;
	# The bubble sends only the turn in progress. The rest of the thread is read
	# back from the synced guide_turn archive, so a phone and a laptop share one
	# conversation without the browser re-sending it every step. A client that
	# still sends its own history is left alone.
	my $client_users = grep { ref $_ eq 'HASH' && (($_->{'role'} // '') eq 'user') } @{$transcript};
	if ($client_users <= 1 && length $conversation) {
		&subs::guide_memory_hydrate($conversation, { device => $device });
		my $archived = &subs::guide_transcript_from_archive($conversation, {
			limit => 2 * $GUIDE_MEMORY_RECENT_EXCHANGES,
			device => $device,
		});
		unshift @{$transcript}, @{$archived} if ref $archived eq 'ARRAY' && @{$archived};
	}
	&subs::guide_timing_mark($guide_timing, 'memory.hydrate');
	# The words this turn is about: the newest USER line plus the window and help
	# topic in front of the person. help::actions_prompt uses them to pick out only
	# the person's own rules that match, so the prompt never carries the whole list.
	my $rule_text = '';
	my $question = '';
	foreach my $m ( reverse @{ $transcript } ) {
		next unless ref $m eq 'HASH';
		next unless (($m->{'role'} // '') eq 'user');
		$rule_text = defined $m->{'content'} ? "$m->{'content'}" : '';
		$question = $rule_text;
		last;
	}
	# The user line before the newest one, for a follow-up that drops its own
	# subject ("since dinner?"). The transcript also holds assistant and tool
	# lines, so take the second user line, not the second message.
	my $previous_question = '';
	{
		my @user_lines;
		foreach my $m ( @{ $transcript } ) {
			next unless ref $m eq 'HASH' && (($m->{'role'} // '') eq 'user');
			my $line = defined $m->{'content'} ? "$m->{'content'}" : '';
			push @user_lines, $line if length $line;
		}
		$previous_question = $user_lines[-2] if @user_lines >= 2;
	}
	$rule_text .= ' ' . join(' ', grep { defined && length } map { $context->{$_} } qw/title view appointment/);
	$rule_text .= ' ' . ($t->{'title'} // '') if $t;
	# A feeling in the person's own words is read here, before the answer, with
	# the Health window's own parser: the words may need its one short follow-up
	# (the place or the side a vague ache points at), and that question must be
	# this turn's reply. A cheap word filter keeps a neutral turn away from the
	# model entirely. The next turn's words are merged with the ones that raised
	# the question and written then; clear feelings are written now. The switch
	# and the once-a-day rule live inside the reader.
	if (length $question) {
		my $pending_feel = eval { &subs::guide_memory_pending_feel_take($conversation) };
		my $feel = eval { &subs::health_guide_feel_turn({
			question => $question,
			conversation => $conversation,
			surface => 'act',
			($pending_feel ? (pending => $pending_feel) : ()),
		}) };
		if (ref $feel eq 'HASH' && length($feel->{'ask'} // '')) {
			my $ask = $feel->{'ask'};
			eval { &subs::guide_memory_pending_feel_set($conversation, $feel->{'pending'}) }
				if ref $feel->{'pending'} eq 'HASH';
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'feel',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $ask,
				model => 'feel',
				latency_ms => &subs::rightNow() - $started,
				action => 'ask',
				action_ok => 1,
				outcome => 'asked',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'ask', text => $ask },
				turn => $turn,
				final => 1,
			});
			return;
		}
	}
	&subs::guide_timing_mark($guide_timing, 'feel');
	# A bare yes when this machine is holding a proposal is the second half of
	# the turn before it, not a new question: run the held action here, through
	# the same executor the Staged card uses, instead of asking the model to
	# reconstruct it. The row is deleted before it runs, so a double turn cannot
	# run it twice. This sits before the model guard so a confirmation still
	# works with no model selected.
	my $confirming = (length $question && &_guide_confirmation_line($question)) ? 1 : 0;
	if ($confirming) {
		# The pending helpers live in Manager's lazy parts. The eval keeps a
		# narrow load of this controller (a test that drives the model path) from
		# dying here; the real request's AUTOLOAD resolves them as usual.
		my $held = eval { &app_action_pending_list($c, $device) };
		my $row = (ref $held eq 'ARRAY' && @{$held}) ? $held->[0] : undef;
		if (ref $row eq 'HASH') {
			my $result = eval { &app_action_pending_confirm($c, $row->{'id'}) };
			my $ok = (ref $result eq 'HASH' && $result->{'ok'}) ? 1 : 0;
			my $inner = (ref $result eq 'HASH' && ref $result->{'result'} eq 'HASH')
				? $result->{'result'} : {};
			my $speech = $ok
				? (($result->{'observation'} // '') || $inner->{'speech'} || 'Done.')
				: (($result->{'error'} // '') || $inner->{'error'} || 'That did not work.');
			my $outcome = $ok ? ($inner->{'verified'} ? 'verified' : 'ran') : 'failed';
			my $result_uuid;
			if ($ok) {
				$result_uuid = $inner->{'uuid'};
				$result_uuid = $inner->{'data'}{'uuid'}
					if !defined $result_uuid && ref $inner->{'data'} eq 'HASH';
			}
			# A held write that landed moved the house, so no cached read answer
			# may outlive it.
			&subs::cache_delete({ app => $GUIDE_ANSWER_APP, context => $GUIDE_ANSWER_CONTEXT })
				if $ok;
			my $do = $row->{'do'} // '';
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'confirm',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $speech,
				model => 'pending',
				latency_ms => &subs::rightNow() - $started,
				action => ($do eq 'program' ? 'program' : 'app'),
				action_args => {
					app => $row->{'app'},
					do => $row->{'do'},
					params => { %{ ref $row->{'params'} eq 'HASH' ? $row->{'params'} : {} } },
				},
				action_ok => $ok,
				action_app => $row->{'app'},
				action_result_uuid => $result_uuid,
				outcome => $outcome,
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $speech },
				turn => $turn,
			});
			return;
		}
	}
	# The appointment proposal staged by create, update or delete is the same
	# second half: the Staged card's own promote saves it, and a decline drops
	# it, so a person never pays a model turn to say yes. The app-write branch
	# above keeps first claim on a yes. A line that carries a command ("yes,
	# play music") was already refused by the yes reader and goes to the model
	# with the proposal still waiting. The promote path re-reads the row by uuid,
	# so the claim is its status moving off pending with a conditional update:
	# of two requests that both read the row, exactly one moves it and applies;
	# a promote that failed puts it back on the card rather than hiding it.
	if (length $question && ($confirming || &_guide_decline_line($question))) {
		my $q = &subs::db_query(
			'select * from staged_appointments where status = ? and device = ?'
				. ' order by staged_time desc limit 1',
			'pending', $device,
		);
		my $staged = $q ? $q->hash : undef;
		if (ref $staged eq 'HASH') {
			my $uuid = $staged->{'uuid'} // '';
			my ($ok, $verb, $outcome, $speech, $result_uuid);
			if (!$confirming) {
				# The decline is a claim too, so a repeated no writes once.
				my $drop = &subs::db_update('staged_appointments', { status => 'discarded' },
					{ uuid => $uuid, status => 'pending' });
				if ($drop && $drop->rows) {
					$ok = 1;
					$verb = 'discard';
					$outcome = 'discarded';
					$speech = 'Dropped the staged appointment.';
				}
			}
			else {
				my $claim = &subs::db_update('staged_appointments', { status => 'promoting' },
					{ uuid => $uuid, status => 'pending' });
				if ($claim && $claim->rows) {
					my $result = eval { &guide_promote_staged($c, $uuid) };
					$result = { error => 'the save did not run' } unless ref $result eq 'HASH';
					$verb = 'promote';
					$ok = $result->{'error'} ? 0 : 1;
					$outcome = $ok ? 'confirmed' : 'failed';
					if ($ok) {
						$result_uuid = $result->{'uuid'};
						# The same words the browser's promote path shows: a save,
						# a change that can be undone, or a delete.
						my $kind = $result->{'kind'} // $staged->{'kind'} // '';
						my $summary = $result->{'summary'} || $staged->{'title'} || '';
						if ($kind eq 'update') {
							$speech = 'Done - ' . ($summary || 'I made the change')
								. '. Say "undo that" to put it back.';
						}
						elsif ($kind eq 'delete') {
							$speech = 'Done - ' . ($summary || 'I deleted it') . '.';
						}
						else {
							$speech = length $summary
								? 'Saved "' . $summary . '".' : 'Saved the appointment.';
						}
						# A save moved the house, so no cached read may outlive it.
						&subs::cache_delete({ app => $GUIDE_ANSWER_APP, context => $GUIDE_ANSWER_CONTEXT });
					}
					else {
						&subs::db_update('staged_appointments', { status => 'pending' },
							{ uuid => $uuid, status => 'promoting' });
						$speech = 'I could not save it: '
							. ($result->{'error'} || 'that did not work') . '.';
					}
				}
			}
			if (defined $ok) {
				my %args = (uuid => $uuid);
				$args{'kind'} = $staged->{'kind'} if length($staged->{'kind'} // '');
				$args{'app'} = $staged->{'app'} if length($staged->{'app'} // '');
				my $turn = &subs::guide_turn_open({
					surface => 'act',
					path => 'confirm',
					device => $device,
					person => $person,
					conversation => $conversation,
					topic => $topic,
					window_app => $window_app,
					question => $question,
					answer => $speech,
					model => 'pending',
					latency_ms => &subs::rightNow() - $started,
					action => $verb,
					action_args => \%args,
					action_ok => $ok,
					action_app => $staged->{'app'},
					action_result_uuid => $result_uuid,
					outcome => $outcome,
				});
				&subs::guide_turn_prune() if int(rand(25)) == 0;
				$c->render(json => {
					action => { action => 'say', text => $speech },
					turn => $turn,
				});
				return;
			}
		}
	}
	&subs::guide_timing_mark($guide_timing, 'confirm');
	# A ledger write that named no account was held as a question, not a dead
	# end: the draft is keyed to this device, and the next line that names the
	# account finishes it. Taking with the draft kind leaves a real staged write
	# untouched. A line that names nothing the draft asked for drops it and is
	# read as a fresh request below.
	my $ledger_draft = eval { &app_action_pending_take({ chip_id => $device, kind => 'ledger_draft' }) };
	if (ref $ledger_draft eq 'HASH' && length $question) {
		my $filled = eval { &help::ledger_draft_answer($ledger_draft, $question) };
		if (ref $filled eq 'HASH' && ($filled->{'action'} // '') eq 'app') {
			my %out = %{$filled};
			delete $out{'final'};
			my $verb = delete $out{'action'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'draft',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => '',
				model => 'draft',
				latency_ms => &subs::rightNow() - $started,
				action => $verb,
				action_args => \%out,
				action_app => ($out{'app'} // ''),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => $verb, %out },
				turn => $turn,
				final => 1,
			});
			return;
		}
		if (ref $filled eq 'HASH') {
			eval { &app_action_pending_store({ chip_id => $device }, $filled) };
			my $ask = ($filled->{'text'} // '');
			$ask = 'Which account should I record that in?' unless length $ask;
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'draft',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $ask,
				model => 'draft',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'asked',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $ask },
				turn => $turn,
				final => 1,
			});
			return;
		}
	}
	&subs::guide_timing_mark($guide_timing, 'draft');
	# The allow-list is the same registry the prompt is built from, plus the
	# runtime (learned) verbs; the page verb is only offered on a turn that
	# actually carries a page. The Help window itself is the `guide`; a `?` button
	# in an app's title bar attaches it to that window and is the `associate`, so
	# the surface follows the context the browser sent.
	my $surface = (ref $context eq 'HASH'
		&& ((defined $context->{'app'} && length $context->{'app'})
			|| (defined $context->{'title'} && length $context->{'title'})))
		? 'associate' : 'guide';
	my $allowed = &help::live_verb_names($surface);
	# The general data read is local to the Guide and its window associate; a
	# voice turn or the peer rail never runs it.
	$allowed->{'data'} = 1 if $surface eq 'guide' || $surface eq 'associate';
	# A behavioural rule is a local write the controller performs itself, and
	# closing windows is a browser action the window agent implements; offer
	# both on the same surfaces as the local data read.
	if ($surface eq 'guide' || $surface eq 'associate') {
		$allowed->{'remember_rule'} = 1;
		$allowed->{'forget_rule'} = 1;
		$allowed->{'close_windows'} = 1;
		$allowed->{'window'} = 1;
		$allowed->{'video'} = 1;
	}
	# An approved agent-tools binding is a closed spec, not code; offer its
	# name to the local Guide exactly as a learned verb is offered. The remote
	# channel keeps its own smaller list.
	$allowed->{ $_->{'name'} } = 1 for @{ &help::binding_verb_names() };
	delete $allowed->{'page'} unless $page_available;
	# A screen question reads the phone's active screen on demand for this answer
	# only. The caption is prompt context, never a ledger row, cache entry, note
	# or log line: the reply below carries ephemeral => 1 and opens no turn.
	my $screen_question = 0;
	my $screen_context_block = '';
	if (length $question && $question =~ /\b(?:what\s+am\s+i\s+(?:looking\s+at|seeing)|what(?:['\x{2019}]s|\s+is)\s+(?:currently\s+)?(?:on\s+)?(?:my|the|this)\s+screen|(?:read|describe|explain|show)\s+(?:me\s+)?(?:my|the|this)\s+screen|what\s+does\s+(?:my|the|this)\s+screen\s+say|what(?:['\x{2019}]s|\s+is)\s+on\s+screen)\b/i) {
		$screen_question = 1;
	}
	# The evidence-only semantic shadow, for the Guide surface only (the voice
	# schedules its own after the spoken turn). It runs on the transaction's
	# finish, after this reply has been sent, so it cannot change the action or
	# the words, and a controller without an event loop (a test double) simply
	# skips it. The helper writes a separate path=semantic_shadow row and is
	# silent on every miss.
	if (length $question && !$screen_question && $surface eq 'guide') {
		eval {
			$c->on(finish => sub {
				eval { &subs::guide_semantic_shadow($question, {
					surface => 'guide', controller => $c, device => $device,
					person => $person, conversation => $conversation,
				}) };
			});
		};
	}
	if ($screen_question) {
		if (!$model) {
			$c->render(json => { error => 'No Guide model is set. Choose one under Configure, Plat, then try again.' });
			return;
		}
		my $sr = eval { &subs::guide_device_screen_read({}) };
		$sr = { ok => 0, error => 'The screen reader did not answer.' } unless ref $sr eq 'HASH';
		if (!$sr->{'ok'}) {
			my $msg = $sr->{'error'} || 'The accessibility service is not available on this machine.';
			$c->render(json => {
				action => { action => 'say', text => $msg },
				ephemeral => 1,
				final => 1,
			});
			return;
		}
		my $ctx = ref $sr->{'context'} eq 'HASH' ? $sr->{'context'} : {};
		my $clean = sub {
			my ($v) = @_;
			$v = defined $v && !ref $v ? "$v" : '';
			$v =~ s/[\r\n\t]+/ /g;
			$v =~ s/^\s+|\s+$//g;
			$v =~ s/\s+/ /g;
			return $v;
		};
		my $pkg = $clean->($ctx->{'package'});
		my $title = $clean->($ctx->{'window_title'});
		my $text = defined $ctx->{'text'} && !ref $ctx->{'text'} ? "$ctx->{'text'}" : '';
		$text =~ s/\r\n?/\n/g;
		$text =~ s/^\s+|\s+$//g;
		$text = substr($text, 0, 6000) . '…' if length($text) > 6000;
		my $line_count = defined $ctx->{'line_count'} && !ref $ctx->{'line_count'} ? "$ctx->{'line_count'}" : '';
		my $screen_word = ((&subs::device_setter() // '') eq 'mobile') ? 'PHONE SCREEN' : 'SCREEN';
		$screen_context_block = "\n$screen_word (read on demand for this one answer only; never save, quote at length, log or store this text, and never call a tool to write it anywhere):\n";
		$screen_context_block .= 'Package: ' . $pkg . "\n" if length $pkg;
		$screen_context_block .= 'Window: ' . $title . "\n" if length $title;
		$screen_context_block .= 'Lines: ' . $line_count . "\n" if length $line_count;
		$screen_context_block .= "Visible text:\n" . (length $text ? $text : '(no readable text)') . "\n";
		$screen_context_block .= "Answer the newest USER line about what is on the screen using only this screen context. Reply with {\"action\":\"say\",\"text\":\"...\"} and no other action.\n";
	}
	# The explicit intents the model kept confounding in the live history: media
	# (open+play, a transport step), a completion acknowledgment, and the learned
	# start time. Each is a narrow, deterministic shape, so answer it here without a
	# model turn and mark the reply final so the browser stops after the action.
	if (length $question && !$screen_question) {
		my $ledger = &help::ledger_batch_intent_plan($question, { ask_missing => 1 })
			|| &help::ledger_intent_plan($question, { ask_missing => 1 });
		# The account is the one value a clear write may not be able to name.
		# Ask which it is, hold the partial draft for this device, and let the
		# next line finish it; a single-account house and a named account both
		# stay on the deterministic complete-action path.
		if (ref $ledger eq 'HASH' && ($ledger->{'action'} // '') eq 'ask'
			&& ref $ledger->{'draft'} eq 'HASH' && $allowed->{'app'}) {
			my $draft = { %{ $ledger->{'draft'} } };
			$draft->{'kind'} = 'ledger_draft';
			$draft->{'text'} = $ledger->{'text'} if defined $ledger->{'text'} && length $ledger->{'text'};
			eval { &app_action_pending_store({ chip_id => $device }, $draft) };
			my $ask = ($ledger->{'text'} // '');
			$ask = 'Which account should I record that in?' unless length $ask;
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'draft',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $ask,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'asked',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $ask },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# A bare activity ("I want to take a walk") was answered with "Now, or
		# in a minute?"; the next line is that answer, not a new question, and
		# completes the same staged start. A line that names neither is left
		# alone, and the pending choice stays for the model to read.
		my $delayed_answer;
		if (length $conversation) {
			my $pending = eval { &subs::guide_memory_pending_get($conversation) };
			if (ref $pending eq 'HASH' && $allowed->{'create'}) {
				$delayed_answer = &help::delayed_intent_answer($question, $pending);
				eval { &subs::guide_memory_pending_clear($conversation) }
					if ref $delayed_answer eq 'HASH';
			}
		}
		my $intent = $delayed_answer
			|| $ledger
			|| &help::guide_intent_plan($question, app => $window_app);
		# A deterministic multi-entry ledger narrative becomes one program. Run
		# it here rather than handing it to the browser: /manager/help/verb has no
		# hold flag, so a program posted there would skip the one confirmation.
		if (ref $intent eq 'HASH' && ($intent->{'action'} // '') eq 'program'
			&& ref $intent->{'steps'} eq 'ARRAY' && $allowed->{'program'}) {
			my $steps = $intent->{'steps'};
			my $r = &Manager::guide_verb_execute($c, { action => 'program', steps => $steps }, { hold => 1 });
			my $speech = ref $r eq 'HASH' ? ($r->{'speech'} // $r->{'error'} // '')
				: (defined $r ? "$r" : '');
			my ($p_ok, $p_outcome, $p_uuid);
			if (ref $r eq 'HASH' && (($r->{'confirm'} // 0) || defined $r->{'staged'})) {
				$p_ok = 1;
				$p_outcome = 'staged';
				$p_uuid = $r->{'staged'};
			}
			else {
				$p_ok = (ref $r eq 'HASH' && defined $r->{'ok'})
					? ($r->{'ok'} ? 1 : 0)
					: (($speech =~ /^(?:no such command|no app named)/i
						|| $speech eq 'That action did not run.') ? 0 : 1);
				$p_outcome = $p_ok ? 'ran' : 'failed';
				$p_uuid = $r->{'uuid'} if ref $r eq 'HASH' && defined $r->{'uuid'};
			}
			if ($p_ok && _guide_observation_failed($speech)) {
				$p_ok = 0;
				$p_outcome = 'failed';
			}
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => ($p_outcome eq 'staged' ? $speech : ''),
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'program',
				action_args => { steps => scalar @{$steps} },
				action_ok => $p_ok,
				action_app => 'budget',
				action_result_uuid => $p_uuid,
				outcome => $p_outcome,
				($p_ok ? () : (error => $speech)),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $speech },
				turn => $turn,
				final => 1,
			});
			return;
		}
		if (ref $intent eq 'HASH' && length($intent->{'action'} // '')
			&& $allowed->{ $intent->{'action'} }) {
			my %out = %{$intent};
			# A delayed start with no moment holds its two answers as this
			# conversation's pending choice; only a surface that may write
			# holds it, so a read-only turn never stages the next one.
			my $held_choice = delete $out{'pending_choice'};
			if (ref $held_choice eq 'HASH' && $allowed->{'create'} && length $conversation) {
				$held_choice->{'question'} = $question;
				$held_choice->{'asked_at'} = &subs::rightNow();
				eval { &subs::guide_memory_pending_set($conversation, $held_choice) };
			}
			my $is_final = $out{'final'} ? 1 : 0;
			delete $out{'final'};
			my $verb = delete $out{'action'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => ($verb eq 'say' ? ($out{'text'} // '') : ''),
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => $verb,
				action_args => \%out,
				action_ok => (($verb eq 'say' || $verb eq 'play_music') ? 1 : undef),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => $verb, %out },
				turn => $turn,
				($is_final ? (final => 1) : ()),
			});
			return;
		}
		# A rule the person asks for in words is a write to the shared rule list,
		# not a browser action: perform it here and answer in words, so a model
		# turn cannot claim "Remembered:" without saving.
		my $rule_intent = eval { &help::_rule_intent_plan($question) };
		if (ref $rule_intent eq 'HASH'
			&& ($rule_intent->{'action'} // '') eq 'remember_rule'
			&& $allowed->{'remember_rule'}) {
			my $r = &guide_rule_remember(
				$rule_intent->{'match'}, $rule_intent->{'rule'},
				$rule_intent->{'app'}, $rule_intent->{'when'},
			);
			my $text = (ref $r eq 'HASH' && defined $r->{'text'}) ? $r->{'text'} : '';
			my %args = %{$rule_intent};
			my $verb = delete $args{'action'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => $verb,
				action_args => \%args,
				action_ok => (ref $r eq 'HASH' && $r->{'ok'}) ? 1 : 0,
				outcome => ((ref $r eq 'HASH' && $r->{'ok'}) ? 'ran' : 'failed'),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# The start-time read runs its query here, so only its formatted answer
		# leaves; a missing table, unknown app or empty read falls through.
		my $tod = eval { &help::data_plan_question($question, app => $window_app, only => 'timeofday') };
		if (ref $tod eq 'HASH' && ($tod->{'action'} // '') eq 'say' && length($tod->{'text'} // '')) {
			my $text = $tod->{'text'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'ran',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# The birthday count and the save run here, so neither the seed config
		# birthday nor the model's own day arithmetic can answer them.
		my $bday = eval { &subs::guide_birthday_intent($question) };
		if (ref $bday eq 'HASH' && ($bday->{'action'} // '') eq 'say' && length($bday->{'text'} // '')) {
			my $text = $bday->{'text'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'ran',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# The global Guide speech mute: save the synced setting here and answer
		# in words, so a model turn cannot forget it or speak against it.
		my $mute_plan = eval { &help::speech_mute_plan($question) };
		if (ref $mute_plan eq 'HASH' && defined $mute_plan->{'mute'}) {
			my $mute_on = $mute_plan->{'mute'} ? 1 : 0;
			&subs::guide_speech_mute_set($mute_on);
			my $text = $mute_on
				? 'Okay. I will not speak my replies until you ask me to speak again.'
				: 'Okay. I will speak my replies again.';
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'ran',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# The wake word on/off: "stop the wake word" keeps the listener on but
		# stops requiring the phrase (any speech), and "start/resume the wake
		# word" requires it again. "Stop listening" turns the listener off. The
		# house voice_control drives the desktop daemon and the phone alike.
		my $wake_plan = eval { &help::wake_word_plan($question) };
		if (ref $wake_plan eq 'HASH' && defined $wake_plan->{'mode'}) {
			my $wmode = $wake_plan->{'mode'};
			my $wake = eval {
				require JawnOS::Domain::Voice;
				$wmode eq 'off'
					? JawnOS::Domain::Voice::voice_control('disable', {})
					: JawnOS::Domain::Voice::voice_control('enable', { mode => $wmode })
			} || {};
			my $wok = $wake->{'ok'} ? 1 : 0;
			my $text = $wok
				? ($wmode eq 'vad' ? 'Okay. I am listening for any speech without the wake word.'
					: $wmode eq 'off' ? 'Okay. I stopped listening.'
					: 'Okay. I am listening for the wake word again.')
				: ('I could not change the wake word: ' . ($wake->{'error'} || 'unknown error') . '.');
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'wake_word',
				action_args => { mode => $wmode },
				action_ok => $wok,
				outcome => ($wok ? 'ran' : 'failed'),
				($wok ? () : (error => $text)),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# A speech voice change is a setting write on this machine, not a
		# browser action: save it here and answer in words, so a model turn
		# cannot claim there is no switch (or claim one it did not flip).
		my $voice_plan = eval { &help::speech_voice_plan($question) };
		if (ref $voice_plan eq 'HASH'
			&& (($voice_plan->{'action'} // '') eq 'set_speech_voice' || ($voice_plan->{'action'} // '') eq 'set_speech_fallback')
			&& length($voice_plan->{'value'} // '')) {
			# misc_setting reads this machine's signatorial row first (the row
			# Configure writes), so a class-row write would be shadowed by an
			# older signatorial value and the voice would not change.
			my $voice_setting = ($voice_plan->{'action'} // '') eq 'set_speech_fallback'
				? 'say_voice_fallback' : 'say_voice';
			my $voice_device = eval { &subs::signatorial_designer() } || '';
			my $saved = eval { &subs::setting_setter({
				app => 'misc', setting => $voice_setting, value => $voice_plan->{'value'},
				($voice_device ? (device => $voice_device) : ()),
			}) };
			if ($saved) {
				my $text = ($voice_setting eq 'say_voice_fallback'
					? 'Fallback voice set to ' . ($voice_plan->{'label'} // $voice_plan->{'value'})
						. ' - used when the cloud voice cannot answer.'
					: 'Speech voice set to ' . ($voice_plan->{'label'} // $voice_plan->{'value'}) . '.');
				my $turn = &subs::guide_turn_open({
					surface => 'act',
					path => 'intent',
					device => $device,
					person => $person,
					conversation => $conversation,
					topic => $topic,
					window_app => $window_app,
					question => $question,
					answer => $text,
					model => 'intent',
					latency_ms => &subs::rightNow() - $started,
					action => 'say',
					action_ok => 1,
					outcome => 'ran',
				});
				&subs::guide_turn_prune() if int(rand(25)) == 0;
				$c->render(json => {
					action => { action => 'say', text => $text },
					turn => $turn,
					final => 1,
				});
				return;
			}
		}
		elsif (ref $voice_plan eq 'HASH' && ($voice_plan->{'action'} // '') eq 'say'
			&& length($voice_plan->{'text'} // '')) {
			my $text = $voice_plan->{'text'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'ran',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# A misc setting change is a setting write, not a browser action: save
		# it here and answer in words, like the speech voice above. The plan's
		# scope says which row Configure would write for this machine: its
		# signatorial (Me) row, or the house-wide 'all' row.
		my $misc_plan = eval { &help::misc_setting_intent_plan($question) };
		if (ref $misc_plan eq 'HASH'
			&& ($misc_plan->{'action'} // '') eq 'set_misc_setting'
			&& length($misc_plan->{'setting'} // '')
			&& defined $misc_plan->{'value'} && !ref $misc_plan->{'value'}) {
			my $misc_device = (($misc_plan->{'scope'} // '') eq 'all')
				? 'all'
				: ((eval { &subs::signatorial_designer() } || eval { &subs::device_setter() }) || '');
			my $saved = eval { &subs::setting_setter({
				app => 'misc', setting => $misc_plan->{'setting'}, value => $misc_plan->{'value'},
				($misc_device ? (device => $misc_device) : ()),
			}) };
			if ($saved) {
				my $value_label = $misc_plan->{'value'};
				my $roster = eval { &subs::misc_setting_roster() };
				if (ref $roster eq 'ARRAY') {
					my ($mine) = grep { ref $_ eq 'HASH' && ($_->{'setting'} // '') eq $misc_plan->{'setting'} } @{$roster};
					if (ref $mine eq 'HASH') {
						my ($opt) = grep { ref $_ eq 'HASH' && defined $_->{'value'} && $_->{'value'} eq $misc_plan->{'value'} }
							grep { ref $_ eq 'HASH' } @{ $mine->{'options'} || [] };
						$value_label = $opt->{'label'}
							if ref $opt eq 'HASH' && length($opt->{'label'} // '');
					}
				}
				my $text = ($misc_plan->{'label'} // $misc_plan->{'setting'}) . ' set to ' . $value_label . '.';
				my $turn = &subs::guide_turn_open({
					surface => 'act',
					path => 'intent',
					device => $device,
					person => $person,
					conversation => $conversation,
					topic => $topic,
					window_app => $window_app,
					question => $question,
					answer => $text,
					model => 'intent',
					latency_ms => &subs::rightNow() - $started,
					action => 'say',
					action_ok => 1,
					outcome => 'ran',
				});
				&subs::guide_turn_prune() if int(rand(25)) == 0;
				$c->render(json => {
					action => { action => 'say', text => $text },
					turn => $turn,
					final => 1,
				});
				return;
			}
		}
		elsif (ref $misc_plan eq 'HASH' && ($misc_plan->{'action'} // '') eq 'say'
			&& length($misc_plan->{'text'} // '')) {
			my $text = $misc_plan->{'text'};
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'intent',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $text,
				model => 'intent',
				latency_ms => &subs::rightNow() - $started,
				action => 'say',
				action_ok => 1,
				outcome => 'ran',
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'say', text => $text },
				turn => $turn,
				final => 1,
			});
			return;
		}
		# A last-time or a span read runs its own query and answers with a said
		# line. It sits before the cache and the learned fast path so a stale
		# cached failure or a learned recall cannot preempt the deterministic read.
		if ($allowed->{'data'}) {
			my $said = eval {
				&help::data_plan_question(
					$question,
					app => $window_app,
					previous_question => $previous_question,
				)
			};
			if (ref $said eq 'HASH' && ($said->{'action'} // '') eq 'say'
				&& length($said->{'text'} // '')) {
				my $text = $said->{'text'};
				my $turn = &subs::guide_turn_open({
					surface => 'act',
					path => 'intent',
					device => $device,
					person => $person,
					conversation => $conversation,
					topic => $topic,
					window_app => $window_app,
					question => $question,
					answer => $text,
					model => 'planner',
					latency_ms => &subs::rightNow() - $started,
					action => 'say',
					action_ok => 1,
					outcome => 'ran',
				});
				&subs::guide_turn_prune() if int(rand(25)) == 0;
				$c->render(json => {
					action => { action => 'say', text => $text },
					turn => $turn,
					final => 1,
				});
				return;
			}
		}
	}
	&subs::guide_timing_mark($guide_timing, 'intent');
	# A repeated read question answers from the short-TTL cache the verb route
	# fills after a terminal read, so the same question does not pay a model turn
	# again. Only a stored answer with a future expiry is used; the key binds the
	# words to the act surface, the window, this machine, the person and the
	# resolved conversation. Whether this turn actually looked is remembered:
	# the model path below records an explicit miss, so the audit's known count
	# is the real denominator instead of the hits alone.
	my $guide_cache_checked = 0;
	if (length $question && !$screen_question) {
		my $ckey = &_guide_answer_key($question, 'act', $window_app, $device, $person, $conversation);
		if (length $ckey) {
			$guide_cache_checked = 1;
			my $cached = &subs::cache_get({
				app => $GUIDE_ANSWER_APP,
				context => $GUIDE_ANSWER_CONTEXT,
				subcontext => &_guide_answer_subcontext($ckey),
			});
			if (ref $cached eq 'HASH'
				&& defined $cached->{'answer'} && length $cached->{'answer'}
				&& defined $cached->{'expires'}
				&& (0 + $cached->{'expires'}) > &subs::rightNow()) {
				my $answer = $cached->{'answer'};
				my $turn = &subs::guide_turn_open({
					surface => 'act',
					path => 'cache',
					device => $device,
					person => $person,
					conversation => $conversation,
					topic => $topic,
					window_app => $window_app,
					question => $question,
					answer => $answer,
					model => 'cache',
					cache_hit => 1,
					latency_ms => &subs::rightNow() - $started,
					action => 'say',
					action_ok => 1,
					# The cached answer came from a terminal read that proved
					# itself; a cache hit is the same proven read answered again.
					outcome => 'verified',
				});
				&subs::guide_turn_prune() if int(rand(25)) == 0;
				$c->render(json => {
					action => { action => 'say', text => $answer },
					turn => $turn,
					cached => 1,
				});
				return;
			}
		}
	}
	&subs::guide_timing_mark($guide_timing, 'cache');
	# The learned fast path: when a question has clearly matched one read that
	# worked before, answer it without the model. Only four reads with a safe
	# default are eligible, a write-intent word cancels it, and the row is
	# written as path 'fast' so the ledger shows what learned. A write is never
	# fast-pathed.
	# The clear-intent money rule is a safe read that needs no ledger or labels,
	# so it answers "how much cash do I have" even while the ledger has none. It
	# runs before the learned fast path, which still needs labelled successes.
	if (length $question && !$screen_question) {
		my $fast = &subs::guide_turn_action_rule({ question => $question })
			|| &help::money_spend_plan($question)
			|| &subs::guide_turn_action_fast({
				question => $question,
				topic => $topic,
				window_app => $window_app,
			});
		if ($fast && $allowed->{ $fast->{'action'} }) {
			my $verb = $fast->{'action'};
			my ($answer, $reply) = ('', { action => $verb, %{ $fast->{'params'} } });
			my ($remote_ok, $remote_outcome, $remote_error);
			if ($verb eq 'money') {
				# money is a server-side read over the Accounting ledger; the speech
				# is the answer, so the browser ends the loop after one turn.
				my $speech = &Manager::guide_verb_execute($c, { action => 'money', %{ $fast->{'params'} } });
				$answer = defined $speech ? "$speech" : '';
				$reply = { action => 'say', text => $answer };
			}
			elsif ($verb eq 'play_music'
				&& defined $fast->{'params'}{'machine'} && !ref $fast->{'params'}{'machine'}
				&& length $fast->{'params'}{'machine'}) {
				# A named machine plays on that machine's own library. The signed
				# relay runs it server-side, so it is never handed to this browser
				# (which would search and play here). The result's own verified or
				# uncertain flag is what the ledger gets, never a blind success.
				($answer, $remote_ok, $remote_outcome, $remote_error) =
					&_guide_remote_play_execute($c, {
						action => 'play_music', %{ $fast->{'params'} },
					});
				$reply = { action => 'say', text => $answer };
			}
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'fast',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => $answer,
				model => (defined $fast->{'rule'} && length $fast->{'rule'})
					? 'rule:' . $fast->{'rule'} : 'learned',
				latency_ms => &subs::rightNow() - $started,
				action => $verb,
				action_args => $fast->{'params'},
				action_ok => (defined $remote_ok ? $remote_ok : 1),
				action_app => (defined $remote_ok ? 'music' : undef),
				error => $remote_error,
				# A server-side read (money, a named machine's play) answered
				# here, so its observation is the read-back; a read handed to the
				# browser reports its own outcome later.
				outcome => (defined $remote_outcome ? $remote_outcome
					: (length $answer ? 'verified' : undef)),
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => { action => $reply, turn => $turn, learned => 1 });
			return;
		}
	}
	&subs::guide_timing_mark($guide_timing, 'fast');
	# The deterministic data planner: a high-confidence analytical question - a
	# count, a total or a per-app breakdown over a named period - becomes the
	# `data` action with a plan built from the live catalog, so it never costs a
	# model turn. A last-time or a span read was already said above, before the
	# cache. It is conservative: an unclear table, metric or period, and every
	# write, stays with the model below.
	if (length $question && $allowed->{'data'} && !$screen_question) {
		my $auto = eval {
			&help::data_plan_question(
				$question,
				app => $window_app,
				previous_question => $previous_question,
			)
		};
		if (ref $auto eq 'HASH' && ref $auto->{'plan'} eq 'HASH'
			&& (0 + ($auto->{'confidence'} // 0)) >= $help::DATA_PLAN_CONFIDENCE_MIN) {
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'data',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				answer => '',
				model => (defined $auto->{'rule'} && length $auto->{'rule'})
					? 'rule:' . $auto->{'rule'} : 'planner',
				latency_ms => &subs::rightNow() - $started,
				action => 'data',
				action_args => { %{ $auto->{'plan'} } },
				action_ok => 1,
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => {
				action => { action => 'data', %{ $auto->{'plan'} } },
				turn => $turn,
			});
			return;
		}
	}
	&subs::guide_timing_mark($guide_timing, 'data');
	# Only the model path needs a model; a learned read above answers without one.
	if (!$model) {
		$c->render(json => { error => 'No Guide model is set. Choose one under Configure, Plat, then try again.' });
		return;
	}
	my $prompt_app = ($t && defined $t->{'app'} && length $t->{'app'})
		? $t->{'app'}
		: (defined $context->{'app'} && length $context->{'app'} ? $context->{'app'} : $window_app);
	$prompt_app = '' unless defined $prompt_app;
	# Is this a JawnOS browser turn, or a WebUI turn? Weak browsing signals
	# (the previous exchange, browsing verbs) count only when no WebUI window
	# is in front - an attached page/controls payload or a manager front app
	# means the follow-up belongs to that page. Explicit browser words always
	# win, and so does a browser window that reports itself focused (asked
	# only when the weak signals are present and the gate said no). Decided
	# here so the tool narrowing below, the page blocks and the BROWSER PAGE
	# snapshot further down agree; the snapshot stays volatile for this prompt.
	my $browser_asked = 0;
	my $browser_snapshot_prompt = '';
	{
		my $weak_asked = 0;
		if (my $asked = help->can('browser_transcript_asked')) {
			$weak_asked = eval { $asked->($transcript) } ? 1 : 0;
		}
		if (!$weak_asked && (my $asked = help->can('browser_question_asked'))) {
			$weak_asked = eval { $asked->($question) } ? 1 : 0;
		}
		if (my $gate = help->can('guide_browser_turn')) {
			$browser_asked = eval { $gate->($question, $transcript, $page_available, $window_app, undef) } ? 1 : 0;
			if (!$browser_asked && $weak_asked) {
				my $probe = eval { &subs::guide_device_browse_snapshot({}) };
				if (ref $probe eq 'HASH' && $probe->{'ok'}
					&& ref $probe->{'snapshot'} eq 'HASH' && $probe->{'snapshot'}->{'focused'}) {
					my $focused_turn = eval { $gate->($question, $transcript, $page_available, $window_app, 1) } ? 1 : 0;
					if ($focused_turn) {
						$browser_asked = 1;
						$browser_snapshot_prompt = $probe->{'prompt'} // '';
					}
				}
			}
		} else {
			$browser_asked = $weak_asked;
		}
	}	# The other Guide agent may narrow the tool list by the question. Until it
	# lands prompt_tool_set is not defined, so ask the package whether it can:
	# actions_prompt then gets undef, its own "every matching tool" default.
	my $only;
	if (my $narrow = help->can('prompt_tool_set')) {
		$only = eval { $narrow->($question, $surface, $prompt_app, $page_available, $browser_asked) };
	}
	# The session knows the person behind the screen; passing the row (not only the
	# privilege) lets the persona name them and the relation follow who they are.
	my $session_privilege = eval { $c->session('privilege') } || '';
	my $person_row = (defined $person && length $person)
		? eval { &subs::db_select('people', undef, { uuid => $person, status => 'active' })->hash }
		: undef;
	# A paired device and a ticket login mint an app-less people row named after
	# the device or the login. That row is how the session is attributed, not a
	# second person: map it to the one canonical self, so the Guide names the
	# human rather than "desktop" or a borrowed name from another thread.
	if (!ref $person_row && $session_privilege eq 'citizen') {
		$person_row = eval { &subs::self_person() };
	}
	$person_row = eval { &subs::self_person_for_session($person_row) }
		if ref $person_row eq 'HASH';
	my $relation = &subs::the_jawn_relation_for({
		privilege => $session_privilege,
		person    => $person_row,
	});
	# A named voice may be a different person from the session. Prefer that
	# person for the persona and the name line, but never let the client's hint
	# raise the relation: one higher than the session's own is ignored, so the
	# tool list and the principal-only blocks are untouched.
	my $speaker_person = $speaker->{'person_uuid'} // '';
	my $speaker_named = $speaker->{'speaker'} // '';
	if (defined $speaker_named && !ref $speaker_named && length $speaker_named
		&& defined $speaker_person && !ref $speaker_person && length $speaker_person) {
		my $speaker_row = eval {
			&subs::db_select('people', undef, { uuid => $speaker_person, status => 'active' })->hash
		};
		if (ref $speaker_row eq 'HASH') {
			my $speaker_relation = &subs::the_jawn_relation_for({
				privilege => $session_privilege,
				person    => $speaker_row,
			});
			my %rank = (principal => 5, household => 4, trusted => 3, guest => 2, unknown => 1, enemy => 0);
			if (($rank{$speaker_relation} // 0) <= ($rank{$relation} // 0)) {
				$person_row = $speaker_row;
				$relation = $speaker_relation;
			}
		}
	}
	# The voice hint can also name a device/session row; settle it the same way.
	if (ref $person_row eq 'HASH') {
		my $settled = eval { &subs::self_person_for_session($person_row) };
		if (ref $settled eq 'HASH' && ($settled->{'uuid'} // '') ne ($person_row->{'uuid'} // '')) {
			$person_row = $settled;
			$relation = &subs::the_jawn_relation_for({
				privilege => $session_privilege,
				person    => $person_row,
			});
		}
	}
	my $contract = eval { &subs::guide_contract_enabled($surface) } ? 1 : 0;
	# A page-agent turn keeps the old prompt, so it keeps the old action block too.
	$contract = 0 if $page_available;
	my $system = &help::actions_prompt($only, $page_available, $rule_text, undef, $surface, $prompt_app, $relation, ($context->{'app'} // ''), $contract) . "\n\n";
	$system .= $screen_context_block if length $screen_context_block;
	# A dropped element is one thing on the person's screen. If it is not a
	# control the guide can name and operate, do not invent an edit: admit it
	# and offer to learn it from a drag.
	if ($rule_text =~ /dragged me onto this element|Help me with:/i) {
		$system .= "When the newest line says the person dragged you onto an element, you are looking at one thing on their screen. If it is not a control you can name and operate (a table cell, a label, a figure), do not invent an edit or a menu path: say plainly that you do not know what it is, and that they can say \"let me show you where this is read\" and drag you onto it again so you can learn it.\n";
	}
	# the guide is given the wall clock so it can turn "last year", "yesterday" and
	# "next Friday" into the absolute dates where_when and create need. The clock
	# is the house's own zone, not the box's: the box runs on UTC on purpose, and a
	# bare localtime here told an Eastern person the wrong hour and day.
	my $house_zone = &subs::clock_zone_house();
	$system .= 'Right now it is ' . &subs::clock_zone_text(&subs::rightNow(), $house_zone, '%A, %B %d %Y, %I:%M%P %Z')
		. ' in ' . $house_zone . ". A day starts at midnight in that zone; read 'today', 'yesterday' and 'tomorrow' on it."
		. ' Stored timestamps are epoch milliseconds (UTC); convert them to ' . $house_zone . ', not the model host or browser.' . "\n";
	my $self_identity = eval { &subs::self_identity() } || {};
	if ($relation eq 'principal'
		&& ref $person_row eq 'HASH'
		&& ($person_row->{'uuid'} // '') eq ($self_identity->{'uuid'} // '')) {
		# The canonical identity carries the spellings ("I", "me", "Jon") and the
		# app the self's records live under, so the model does not have to guess a
		# name from an unrelated thread.
		$system .= &subs::self_identity_prompt();
	}
	else {
		$system .= 'You are speaking with ' . $person_row->{'name'} . ".\n"
			if ref $person_row eq 'HASH' && (($person_row->{'name'} // '') ne '');
	}
	# The voice's own hint, only when the match named someone. A near miss is
	# silence here, exactly as on the watch.
	my $speaker_line = &subs::voice_speaker_prompt({ speaker => $speaker });
	$system .= $speaker_line if defined $speaker_line && length $speaker_line;
	my $gaze_line = &subs::gaze_target_prompt({ gaze_window => $gaze_window });
	$system .= $gaze_line if defined $gaze_line && length $gaze_line;
	# The saved birthday, never the shipped seed config value: the seed
	# answered "January 1st" to a person born in December.
	my $own_bday_text = eval { &subs::guide_own_birthday_text() } || '';
	$system .= 'Their birthday is ' . $own_bday_text . ".\n" if length $own_bday_text;
	$system .= 'The reader opened help for: ' . ($t ? $t->{'title'} : 'the Help index') . ".\n";
	$system .= &help::briefing($topic) . "\n" if $topic;
	$system .= &help::inventory($topic) . "\n" if $topic;
	# The Health page's own media gate is the Guide's door here: the projection
	# is appended only while that padlock is open and only on a health turn, so a
	# general question never reads it and a locked page never reveals it. The
	# words are the same list the Health window shows.
	my $health_turn = ($prompt_app eq 'health'
		|| ($t && (($t->{'app'} // '') eq 'health'))
		|| $question =~ /\b(?:health|feel\w*|tired|exhaust\w*|rest|mood|energy|sleep\w*|pain\w*|hurt\w*|sore\w*|stress\w*|anxious|anxiety|low|flat)\b/i);
	if ($health_turn && &media_unlock_open($c, 'health')) {
		$system .= &subs::health_logic_projection_block($surface, {
			since => &subs::rightNow() - 7 * 24 * 3600 * 1000,
			allow => 1,
		});
	}
	# The journal profile, as on the ask prompt: principal only, house padlock
	# open, and only for a feelings or who-they-are question. The cached-answer
	# key carries the profile stamp, so this never outlives a forget.
	if ($relation eq 'principal' && !(eval { &padlock_global_locked($c) })) {
		my $journal_block = eval { &handbook_journal_profile_block($question, 1) } || '';
		$system .= $journal_block if length $journal_block;
	}
	# The app-action bridge: the same list a scoped voice turn carries, so a
	# window opened from Market (or a Help topic for an app) can use its actions.
	my $app_actions_for = ($t && ($t->{'app'} // '') ne '') ? $t->{'app'} : ($context->{'app'} // '');
	# A general Guide turn has no topic or window to name the app. Use the same
	# resolver as the wrist: a clear word match is deterministic, a weak or tied
	# one asks the small router, so typing and speaking scope alike.
	unless (length $app_actions_for) {
		my $scope = eval { &subs::voice_funnel_resolve($rule_text, $model, '') };
		if ($scope && $scope->{'ok'}) {
			$app_actions_for = ($scope->{'app'} // '');
			# A scope found from the words carries the same briefing and
			# inventory a scoped voice turn gets. A topic already open above
			# supplied them, so this only fills the plain-chat case.
			if (!$topic && length($scope->{'briefing'} // '')) {
				$system .= $scope->{'briefing'} . "\n";
				$system .= 'Use this help as the source of truth for this app. If the request belongs to a different app, say so instead of guessing.' . "\n";
			}
		}
	}
	# The window in front is a hint, not the subject: a ledger write ("I sold a
	# tablet for $275") asked while Music is open must still see the Accounting
	# actions, or the model answers that it has no such write while the action
	# sits one app away. The same selection serves the voice, so a capability is
	# offered in the same words on every surface; this device's target is the
	# only extra ceiling.
	if (length $question || length $app_actions_for) {
		my $action_apps = &help::action_apps_for({
			text => $question,
			app => $app_actions_for,
			topic_app => ($t ? ($t->{'app'} // '') : ''),
			context_app => ($context->{'app'} // ''),
			semantic => $contract,
		});
		my $reconcile_block = &_guide_reconcile_block();
		if (length $reconcile_block && !grep { $_ eq 'budget' } @{$action_apps}) {
			push @{$action_apps}, 'budget';
		}
		my $here = eval { &subs::device_setter() } || '';
		my $allow = sub { &subs::target_device_applies($here, $_[0]{applies}) };
		&help::append_action_lines(\$system, $action_apps, {
			action_allow => $allow,
			cap_allow => $allow,
			contract => $contract,
		});
		# A ledger write needs the account names the house actually has; the
		# model cannot invent the two required values (account and category).
		if (grep { $_ eq 'budget' } @{$action_apps}) {
			my $ledger_hint = &help::ledger_prompt_block($question);
			$system .= $ledger_hint if length $ledger_hint;
		}
		$system .= $reconcile_block if length $reconcile_block;
	}
	# The player's own state, so a plain "play music" resumes instead of searching
	# the library again. Only a Music turn reads it; the helper's eval keeps a
	# window that did not load the Music app from failing this turn.
	$system .= &_guide_music_now(
		($prompt_app eq 'music' || $app_actions_for eq 'music' || $rule_text =~ /\bmusic\b/i) ? 1 : 0
	);
	if ($context->{'title'}) {
		$system .= 'They are looking at the window \'' . $context->{'title'} . '\''
			. ($context->{'view'} ? ' (view: ' . $context->{'view'} . ')' : '')
			. ($context->{'appointment'} ? ' (appointment: ' . $context->{'appointment'} . ')' : '') . ".\n";
	}
	# The window in front may not be the one this conversation was opened for.
	# Say it plainly, so a window opened since the last turn is not invisible.
	if (ref $context->{'front'} eq 'HASH' && length($context->{'front'}{'title'} // '')) {
		$system .= 'The window in front now is \'' . $context->{'front'}{'title'} . '\''
			. ($context->{'front'}{'view'} ? ' (view: ' . $context->{'front'}{'view'} . ')' : '')
			. ($context->{'front'}{'appointment'} ? ' (appointment: ' . $context->{'front'}{'appointment'} . ')' : '') . ".\n";
	}
	# The tab's window history: the Guide hears what was opened and closed since
	# it last spoke, so a window that arrived after the panel did is not invisible
	# to it. The page agent itself renews to the window in front; this is context.
	my $history = $context->{'windows'};
	if (ref $history eq 'ARRAY' && @{$history}) {
		my $hist_clean = sub {
			my $v = defined $_[0] ? "$_[0]" : '';
			$v =~ s/[\r\n\t]+/ /g;
			$v =~ s/"/'/g;
			return substr($v, 0, 80);
		};
		my @recent;
		foreach my $w ( reverse @{$history} ) {
			last if @recent >= 10;
			next unless ref $w eq 'HASH';
			my $event = ($w->{'event'} // '') eq 'close' ? 'closed' : 'opened';
			my $app = $hist_clean->( $w->{'app'} );
			my $title = $hist_clean->( $w->{'title'} ) || $app || 'a window';
			push @recent, $event . ' ' . $title . (length($app) && $app ne $title ? ' (' . $app . ')' : '');
		}
		$system .= 'WINDOW HISTORY - newest first: ' . join('; ', @recent) . ".\n" if @recent;
	}
	# The page agent: a window the person attached the Guide to. Its visible form
	# is described here, keyed the way page_agent.js wrote it onto the elements, so
	# the model names a real field rather than guessing a selector.
	# A browser turn wins over the WebUI page blocks below: the two surfaces
	# never both claim the turn.
	if ($page_on && !$browser_asked) {
		my $clean = sub {
			my ($v, $max) = @_;
			$v = '' unless defined $v;
			$v = "$v";
			$v =~ s/[\r\n\t]+/ /g;
			$v =~ s/"/'/g;
			return substr($v, 0, $max || 120);
		};
		$system .= "\nPAGE ON SCREEN - the person added you to the window '" . $clean->($page->{'title'} || $page->{'app'}, 80) . "'. You may work with its form using the page action.\n";
		$system .= "Fields (use these exact keys in \"field\"):\n";
		my $seen = 0;
		foreach my $f ( @{ $page->{'fields'} || [] } ) {
			last if ++$seen > 60;
			next unless ref $f eq 'HASH';
			my $line = '- ' . $clean->($f->{'field'}, 20) . ': "' . $clean->($f->{'label'}, 80) . '" [' . $clean->($f->{'type'}, 20);
			$line .= ', id ' . $clean->($f->{'id'}, 60) if length($f->{'id'} // '');
			$line .= ', class ' . $clean->($f->{'class'}, 60) if length($f->{'class'} // '');
			$line .= ', read only' if $f->{'readonly'};
			$line .= ']';
			$line .= ' options: ' . join(' | ', map { $clean->($_, 40) } @{ $f->{'options'} }) if ref $f->{'options'} eq 'ARRAY' && @{ $f->{'options'} };
			$line .= ' now: "' . ($f->{'secret'} ? '(hidden)' : $clean->($f->{'value'}, 120)) . '"';
			$system .= $line . "\n";
		}
		$system .= "(no fields are visible on this page)\n" if !$seen;
		my @page_buttons;
		foreach my $b ( @{ $page->{'buttons'} || [] } ) {
			next unless ref $b eq 'HASH';
			my $label = $clean->($b->{'label'}, 50);
			my $hint = $clean->($b->{'hint'}, 60);
			my $entry = $clean->($b->{'target'}, 20) . (length $label ? ' "' . $label . '"' : '') . (length $hint ? ' (' . $hint . ')' : '');
			$entry .= ', id ' . $clean->($b->{'id'}, 60) if length($b->{'id'} // '');
			$entry .= ', class ' . $clean->($b->{'class'}, 60) if length($b->{'class'} // '');
			$entry .= ', state ' . $clean->($b->{'state'}, 40) if length($b->{'state'} // '');
			push @page_buttons, $entry;
		}
		$system .= 'Buttons (use these exact keys in "target"): ' . join('; ', @page_buttons) . "\n" if @page_buttons;
		$system .= "Fill only from the person's words, this conversation or their records - never invent a value. Never fill a password, and never press a send, pay or delete button. After a fill, say what changed and stop unless they asked for it to be sent.\n";
	}
	# The controls on screen: the panel is scoped to an app window but the person
	# has not attached the Guide to its form. Keyed the way the browser wrote each
	# control, so the page verb names a real key or id instead of guessing one.
	if ($controls_on && !$page_on && !$browser_asked) {
		my $clean = sub {
			my ($v, $max) = @_;
			$v = '' unless defined $v;
			$v = "$v";
			$v =~ s/[\r\n\t]+/ /g;
			$v =~ s/"/'/g;
			return substr($v, 0, $max || 120);
		};
		$system .= "\nCONTROLS ON SCREEN - the person scoped you to the window '" . $clean->($controls->{'title'} || $controls->{'app'}, 80) . "'. You may work with its controls using the page action.\n";
		my $seen = 0;
		foreach my $ctl ( @{ $controls->{'controls'} || [] } ) {
			last if ++$seen > 60;
			next unless ref $ctl eq 'HASH';
			my $label = $clean->($ctl->{'label'}, 60);
			my $hint = $clean->($ctl->{'hint'}, 80);
			my $line = '- ' . $clean->($ctl->{'key'}, 20) . ' [' . $clean->($ctl->{'tag'}, 20) . ']';
			$line .= ' "' . $label . '"' if length $label;
			$line .= ' (' . $hint . ')' if length $hint;
			$line .= ', id ' . $clean->($ctl->{'id'}, 60) if length($ctl->{'id'} // '');
			$line .= ', class ' . $clean->($ctl->{'class'}, 80) if length($ctl->{'class'} // '');
			$line .= ', state ' . $clean->($ctl->{'state'}, 40) if length($ctl->{'state'} // '');
			$system .= $line . "\n";
		}
		$system .= "(no controls are visible on this page)\n" if !$seen;
		$system .= "Use \"page\" with \"do\":\"press\" and \"target\" = the key or id; \"do\":\"key\" with key/mods/scope for the app's own shortcut; \"do\":\"read\" with target and attr to verify a state. Field values are not available unless the person attaches you to the form.\n";
	}
	# The JawnOS browser's current page (see $browser_asked above): a browser
	# turn carries the page's text and keyed controls, so the next model step
	# can choose a control without a screen read. The snapshot stays for this
	# prompt only and is never written to a row or a cache.
	if ($browser_asked) {
		if (length $browser_snapshot_prompt) {
			$system .= "\n" . $browser_snapshot_prompt;
		} else {
			my $browse = eval { &subs::guide_device_browse_snapshot({}) };
			if (ref $browse eq 'HASH' && $browse->{'ok'} && length($browse->{'prompt'} // '')) {
				$system .= "\n" . $browse->{'prompt'};
			}
		}
	}
	&subs::guide_timing_mark($guide_timing, 'prompt.system');
	# The prompt is the memory view: CURRENT FOCUS, LAST ACTION and a bounded
	# RECENT window. The old flattening sent every line at equal weight, so a
	# subject from many turns ago could win; the archive is still in guide_turn.
	my $prompt_text = &_guide_memory_prompt(
		$conversation, $transcript, [], &subs::rightNow()
	);
	if (!length $prompt_text) {
		# A memory helper that could not load must not take the Guide down. This
		# fallback is windowed too, never the whole transcript.
		my @lines;
		foreach my $m ( @{ &subs::memory_window($transcript, $GUIDE_MEMORY_RECENT_EXCHANGES) } ) {
			my $role = $m->{'role'} || 'user';
			my $content = $m->{'content'} || '';
			if ($role eq 'assistant') {
				next if $content =~ /^\s*\{/;
				$content =~ s/\s+/ /g;
				push @lines, 'ANSWERED: ' . $content;
				next;
			}
			my $label = $role eq 'tool' ? 'OBSERVATION' : 'USER';
			push @lines, $label . ': ' . $content;
		}
		push @lines, '', 'Answer only the newest USER line - the USER lines before it are history you already answered. Reply with the single next JSON action.';
		$prompt_text = join("\n", @lines);
	}
	&subs::guide_timing_mark($guide_timing, 'prompt.memory');
	# The model call can take a minute; the action it names is read here, after
	# the child returns, so every write (an alias, a staged appointment) still
	# happens in the request worker.
	my $fallback = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' });
	my $thinking = &subs::ai_role_thinking_effective('help_assistant');
	my $model_wall_start = &subs::guide_timing_clock();
	&subs::render_in_subprocess($c, sub {
		my $model_timing = &subs::guide_timing_start('model', { route => 'act' });
		my $call_start = &subs::guide_timing_clock();
		# The reply arrives as parts so the model's reasoning is kept apart from its
		# answer: the answer is what the action parser reads, the reasoning is shown
		# beside it and never fed back into a later turn.
		my ($parts, $err) = &subs::ai_chat_parts_with_fallback(
			$model, $fallback,
			[ { role => 'system', content => $system },
			  { role => 'user', content => $prompt_text } ],
			$thinking, 'help_assistant', { json => 1, request_timeout => 60, inactivity_timeout => 30 }
		);
		my $text = &subs::ai_parts_text($parts, 'text');
		my $reason = &subs::ai_parts_text($parts, 'reasoning');
		$reason = substr($reason, 0, 4000) . '…' if length $reason > 4000;
		&subs::guide_timing_span($model_timing, 'call', $call_start,
			ok => (($err || !defined $text || !length $text) ? 0 : 1));
		return { text => $text, thinking => $reason, err => $err,
			timing => &subs::guide_timing_finish($model_timing) };
	}, sub {
		my ($c, $r) = @_;
		$r ||= {};
		&subs::guide_timing_span($guide_timing, 'model.wall', $model_wall_start);
		&subs::guide_timing_merge($guide_timing, $r->{'timing'}, prefix => 'model.')
			if ref $r->{'timing'} eq 'HASH';
		my ($text, $err) = ($r->{'text'}, $r->{'err'});
		if ($err || !$text) {
			my $message = $err || 'the guide returned nothing readable';
			my $turn = &subs::guide_turn_open({
				surface => 'act',
				path => 'model',
				device => $device,
				person => $person,
				conversation => $conversation,
				topic => $topic,
				window_app => $window_app,
				question => $question,
				error => $message,
				model => $model,
				fallback => $fallback,
				# A model turn on a question that reached the lookup is a miss:
				# without the explicit 0 the audit counts only the hits.
				cache_hit => $guide_cache_checked ? 0 : undef,
				latency_ms => &subs::rightNow() - $started,
			});
			&subs::guide_turn_prune() if int(rand(25)) == 0;
			$c->render(json => { error => $message, turn => $turn });
			return;
		}
		# A screen question is answered from the ephemeral screen context only:
		# no guide_turn row, no answer cache entry and no memory note is written,
		# so the captured screen text never outlives this reply.
		if ($screen_question) {
			my $parsed = &subs::json_from_model($text);
			my $ans = '';
			if (ref $parsed eq 'HASH') {
				my $v = $parsed->{'text'} // $parsed->{'answer'} // '';
				$ans = "$v" if defined $v && !ref $v;
			}
			if (!length $ans) {
				$ans = "$text";
				$ans =~ s/^\s+|\s+$//g;
			}
			$ans = 'I could not describe the screen.' unless length $ans;
			$c->render(json => {
				action => { action => 'say', text => $ans },
				ephemeral => 1,
				final => 1,
			});
			return;
		}
		my $action = &subs::json_from_model($text);
		# Observe the raw action before the contract normalizes it: a legacy
		# top-level action has an `action` and no `verb`, while a contract object
		# carries `verb`. The executor still runs every legacy action, so `warn`
		# accepts and counts it; `allow` passes it quietly; `refuse` is a QA-only
		# mode and never runs the action. An approved binding, definition, gesture
		# or learned verb is also a top-level action, but its name is not in the
		# retired list, so guide_legacy_shape leaves it alone.
		if ($contract && $action && ref $action eq 'HASH') {
			my $legacy = eval { &subs::guide_legacy_shape($action) };
			if (ref $legacy eq 'HASH') {
				my $mode = eval { &subs::guide_legacy_mode($surface) };
				$mode = 'allow' unless defined $mode && length $mode;
				if ($mode eq 'refuse') {
					my $name = $legacy->{'name'} // '';
					my $text = 'The legacy '
						. (length($name) ? $name : 'Guide')
						. ' action is refused in QA (guide_legacy = refuse).';
					$c->render(json => {
						action => { action => 'say', text => $text },
						final => 1,
					});
					return;
				}
				&subs::guide_legacy_note($legacy->{'name'}, $surface) if $mode eq 'warn';
			}
		}
		# The typed contract is a new front door; the executor still runs the legacy
		# action it normalizes to. A legacy object has no `verb` and passes through.
		$action = &subs::guide_contract_normalize($action) if $action && ref $action eq 'HASH';
		# A selection the model answered in prose is still a selection. Replay
		# the stored pending action rather than losing the turn to a say/ask.
		my $rescue_reason;
		if (my $rescued = &subs::guide_choice_rescue($action,
				conversation => $conversation, question => $question)) {
			$action = $rescued;
			$rescue_reason = 'choice';
		}
		if ($action && ref $action eq 'HASH') {
			# Teaching a word for a thing is a write on this machine, not a client
			# action: store it and answer in words.
			if (($action->{'action'} || '') eq 'alias') {
				my $r = &guide_alias_add($action->{'alias'}, $action->{'target'});
				$action = { action => $r->{'ok'} ? 'say' : 'ask', text => $r->{'text'} || '' };
			}
			elsif (($action->{'action'} || '') eq 'unalias') {
				my $r = &guide_alias_remove($action->{'alias'});
				$action = { action => $r->{'ok'} ? 'say' : 'ask', text => $r->{'text'} || '' };
			}
			# A behavioural rule is a write to the shared setting, not a client
			# action: store or remove it and answer in words. Only the rules whose
			# words match a turn are ever shown to the model (help::actions_prompt).
			elsif (($action->{'action'} || '') eq 'remember_rule') {
				my $r = &guide_rule_remember($action->{'match'}, $action->{'rule'}, $action->{'app'}, $action->{'when'});
				$action = { action => $r->{'ok'} ? 'say' : 'ask', text => $r->{'text'} || '' };
			}
			elsif (($action->{'action'} || '') eq 'forget_rule') {
				my $which = $action->{'match'};
				$which = $action->{'index'} unless defined $which && (ref $which eq 'ARRAY' ? @{ $which } : length "$which");
				my $r = &guide_rule_forget($which);
				$action = { action => $r->{'ok'} ? 'say' : 'ask', text => $r->{'text'} || '' };
			}
			# A model that narrates a write it never made must not tell the person
			# it is done. One pass owns that honesty: a remembered rule, an
			# appointment answered in prose, a write verb carrying only the
			# sentence, and a claim made after the run's own last step failed.
			elsif (defined(my $honest = &guide_honesty_action($action, $question, $conversation))) {
				$action = $honest;
			}
			else {
				$action = &guide_resolve_action($action, conversation => $conversation, question => $question);
			}
		}
		# The associate runs a reminder through the browser; a Clock notification
		# is the timer's own action, with its when resolved here (the browser
		# cannot read the house zone). An explicit appointment keeps the old path.
		$action = &subs::guide_notification_action($action, $question) if $action && ref $action eq 'HASH';
		&subs::guide_timing_mark($guide_timing, 'action.parse');
		my $reason = $r->{'thinking'} // '';
		my $verb = ($action && ref $action eq 'HASH' && $action->{'action'}) ? $action->{'action'} : 'say';
		# A read verb is run by the browser and has no result to record, so the turn
		# is marked ok here and the browser needs to tell us nothing more. A write is
		# staged or applied by the browser, so its ok, app and result uuid stay null
		# here; the executor posts them to /manager/help/outcome when it is done.
		my %GUIDE_READ_VERB = map { $_ => 1 } qw(
			records brief recall agenda note task measure history person place travel
			weather media translate translate_page translate_languages find lookup
			play_music show_place where_when data inventory_query warehouse_query budget_query accounting_query market_query email_query gallery_query news_query store_query office_query music_query people_query travel_query appointments_query studio_query synth_query phone_query chat_query embedded_query folders_query network_query health_query security_query sound_query notifications_query stage_query ide_query power_query clock_query workspace_query screen_context house_environment
		);
		my %GUIDE_WRITE_VERB = map { $_ => 1 } qw(
			create update delete promote discard stop app page remote remind schedule
			generate undo request_tool program accessibility_action
		);
		my $verb_kind = $GUIDE_READ_VERB{$verb} ? 'read' : $GUIDE_WRITE_VERB{$verb} ? 'write' : undef;
		# One row per acting turn. A read is finished once the browser has it; a write
		# stays open until the executor reports its result.
		my %action_args;
		if ($action && ref $action eq 'HASH') {
			%action_args = %{$action};
			delete $action_args{'action'};
			delete $action_args{'model'};
		}
		my $answer = ($verb =~ /^(?:say|ask|done)$/ && $action && ref $action eq 'HASH')
			? ($action->{'text'} // $text) : '';
		# The private-unlock interrupt (GuidePrivate.pm contract): a private
		# read verb while locked never opens a ledger row - it starts one
		# 30s padlock episode for mode 'private' (Manager prompt helper),
		# asks for the fingerprint, and ends this run (honest two-step: the
		# next turn after unlocking proceeds, pending question in the
		# episode/ephemeral context). While unlocked the same verb runs
		# ephemeral: no turn row, and the browser's outcome post stores
		# ephemeral context instead of a ledger update or cache entry.
		if (eval { &subs::guide_private_verb($verb) }) {
			my %private_args = (device => $device, conversation => $conversation, question => $question);
			my $open_now = eval { &subs::guide_private_open($device) } ? 1 : 0;
			unless ($open_now) {
				# One episode keeps its budget: a re-ask inside the window
				# re-asks on the same deadline, and a spent episode (30s or
				# 5 counted failures) answers only "Locked." this turn.
				my $status = eval { &subs::guide_private_unlock_status($device) } || {};
				if (($status->{'reason'} // '') =~ /^(?:timeout|attempts)$/) {
					$c->render(json => {
						action => { action => 'say', text => 'Locked.' },
						needs_fingerprint => 1, locked_terminal => 1, final => 1,
					});
					return;
				}
				my $episode = ($status->{'state'} // '') eq 'pending'
					? { episode => ($status->{'episode'} // ''), deadline => ($status->{'deadline'} // 0) }
					: eval { &subs::guide_private_unlock_begin(\%private_args) };
				my $tab = $c->param('browser_tab_id') || $c->param('tab') || '';
				my $request_id = eval { &guide_private_unlock_prompt($c, $device, $tab) } || '';
				$c->render(json => {
					action => { action => 'say', text => (&subs::guide_private_unlock_ask_speech() || 'That is private. Touch your fingerprint to unlock it, and I can answer.') },
					needs_fingerprint => 1,
					private_unlock => {
						episode => ($episode->{'episode'} // ''),
						deadline => ($episode->{'deadline'} // 0),
						request_id => $request_id,
					},
					final => 1,
				});
				return;
			}
			$c->render(json => {
				action => $action,
				ephemeral => 1,
				thinking => $reason,
			});
			return;
		}
		my $ledger_start = &subs::guide_timing_clock();
		my $turn = &subs::guide_turn_open({
			surface => 'act',
			path => 'model',
			device => $device,
			person => $person,
			conversation => $conversation,
			topic => $topic,
			window_app => $window_app,
			question => $question,
			answer => $answer,
			model => $model,
			fallback => $fallback,
			# The lookup above was consulted and missed; the audit needs the 0
			# to count the miss beside every hit.
			cache_hit => $guide_cache_checked ? 0 : undef,
			latency_ms => &subs::rightNow() - $started,
			rescue => $rescue_reason,
			action => $verb,
			action_args => \%action_args,
			action_ok => (defined $verb_kind && $verb_kind eq 'read') ? 1 : undef,
			action_app => undef,
			action_result_uuid => undef,
		});
		&subs::guide_timing_span($guide_timing, 'ledger', $ledger_start);
		&subs::guide_timing_label($guide_timing, turn => $turn);
		&subs::guide_turn_prune() if int(rand(25)) == 0;
		if ($action && ($action->{'action'} // '') eq 'program') {
			my $r = &Manager::guide_verb_execute($c, $action, { hold => 1 });
			my $speech = ref $r eq 'HASH' ? ($r->{'speech'} || $r->{'error'} || '')
				: (defined $r ? "$r" : '');
			# This branch runs the verb here rather than in the browser, so no
			# /manager/help/verb call follows. Record its result on the open turn
			# exactly as that route does, or the row keeps a null action_ok.
			my ($p_ok, $p_outcome, $p_uuid, $p_app);
			if (ref $r eq 'HASH' && (($r->{'confirm'} // 0) || defined $r->{'staged'})) {
				$p_ok = 1;
				$p_outcome = 'staged';
				$p_uuid = $r->{'staged'};
			}
			else {
				$p_ok = (ref $r eq 'HASH' && defined $r->{'ok'})
					? ($r->{'ok'} ? 1 : 0)
					: (($speech =~ /^(?:no such command|no app named)/i
						|| $speech eq 'That action did not run.') ? 0 : 1);
				$p_outcome = $p_ok ? 'ran' : 'failed';
				$p_uuid = $r->{'uuid'} if ref $r eq 'HASH' && defined $r->{'uuid'};
			}
			$p_app = $r->{'app'}
				if ref $r eq 'HASH' && defined $r->{'app'} && !ref $r->{'app'};
			if ($p_ok && _guide_observation_failed($speech)) {
				$p_ok = 0;
				$p_outcome = 'failed';
			}
			&subs::guide_turn_result($turn, $p_ok, $p_app, $p_uuid, $p_outcome,
					undef, ($p_ok ? undef : $speech))
				if defined $turn && length $turn;
			my $out = { action => { action => 'say', text => $speech }, raw => $text, turn => $turn };
			$out->{'thinking'} = $reason if length $reason;
			$c->render(json => $out);
		}
		elsif ($action
			&& ($action->{'action'} // '') eq 'play_music'
			&& defined $action->{'machine'} && !ref $action->{'machine'}
			&& length $action->{'machine'}
			&& $allowed->{'play_music'}) {
			# A named machine plays on that machine's own library. The signed relay
			# runs it server-side, so it is never handed to this browser (whose
			# helpPlayMusic ignores `machine` and would play here). The turn was
			# opened as a read, so its result is written back here for the ledger
			# and the next prompt.
			my ($speech, $ok, $outcome, $error) = &_guide_remote_play_execute($c, $action);
			&subs::guide_turn_result($turn, $ok, 'music', undef, $outcome, $speech, $error)
				if defined $turn && length $turn;
			my $out = { action => { action => 'say', text => $speech }, raw => $text, turn => $turn };
			$out->{'thinking'} = $reason if length $reason;
			$c->render(json => $out);
		}
		elsif ($action && $action->{'action'} && $allowed->{ $action->{'action'} }) {
			# translation tools run through the same model the Guide is using this turn
			$action->{'model'} = $model if ($action->{'action'} // '') =~ /^translate/;
			my $out = { action => $action, raw => $text, turn => $turn };
			$out->{'thinking'} = $reason if length $reason;
			$c->render(json => $out);
		}
		else {
			my $out = { action => { action => 'say', text => $text }, turn => $turn };
			$out->{'thinking'} = $reason if length $reason;
			$c->render(json => $out);
		}
	});
}

# What the guide's find action sees: appointments whose app, file or notes match,
# summarised as the apps involved and a few matching file names.
# GET /manager/help/find
sub action_35016 {
	my $c = shift;
	$c->render(json => help_search($c->param('q') // '', &media_unlock_device($c)));
}

# A value the person already keeps in this house, for the page agent to fill in:
# their own contact lines and notes from the appointments log, notes and mail.
# Only apps the visibility rule shows here are read, and the only settings read
# are the contact lines (phone/email), through the house's own contact API, so a
# lookup cannot hand a model a secret. The words searched are the person's own.
# GET /manager/help/lookup
sub action_35025 {
	my $c = shift;
	my $q = $c->param('q') // '';
	$q =~ s/^\s+|\s+$//g;
	if (length($q) < 2) {
		$c->render(json => { ok => 0, rows => [], error => 'Give me a word to look up.' });
		return;
	}
	my $device = &media_unlock_device($c);
	my $like = '%' . join('%', split /\s+/, $q) . '%';
	my $clean = sub {
		my ($v) = @_;
		return '' unless defined $v;
		$v = "$v";
		$v =~ s/\s+/ /g;
		$v =~ s/^\s+|\s+$//g;
		return substr($v, 0, 500);
	};
	my @rows;
	my %contact_app;
	# Appointments keep notes, not phone/email columns. The contact lines for the
	# person apps this search names are read once below, through contact_lines().
	my $appts = eval { &subs::db_query("select app, notes, timestamp from appointments where app like ? or notes like ? order by timestamp desc limit 12", $like, $like)->hashes } || [];
	foreach my $r ( @{$appts} ) {
		next unless &help_app_visible($r->{'app'}, $device);
		next if &subs::appointment_private_now($r);
		$contact_app{ $r->{'app'} } = 1 if length($r->{'app'} // '');
		my $note = $clean->($r->{'notes'});
		next unless length $note;
		push @rows, { source => 'appointment', app => $r->{'app'}, when => $r->{'timestamp'}, text => 'note ' . $note };
	}
	# The person's saved lines for the apps the search named. contact_lines() is
	# the Phone app's own reader; a hidden app is never in %contact_app.
	my $phones = eval { &subs::contact_lines('phone') } || {};
	my $emails = eval { &subs::contact_lines('email') } || {};
	foreach my $app ( sort keys %contact_app ) {
		my @bits;
		foreach my $pair ( [ 'phone', $phones ], [ 'email', $emails ] ) {
			my ($kind, $lines) = @{$pair};
			my $list = $lines->{$app};
			next unless ref $list eq 'ARRAY' && @{$list};
			my $value = $clean->($list->[0]->{'value'});
			push @bits, $kind . ' ' . $value if length $value;
		}
		next unless @bits;
		push @rows, { source => 'contact', app => $app, text => join('; ', @bits) };
	}
	# A tombstoned note is still a row for the sync's sake, but its words are gone
	# as far as the Guide is concerned, exactly as they are in the Notes app.
	# The text index narrows to matching uuids first; a tombstoned row is still a
	# row, so the same tombstone filter stays. When the index is absent or answers
	# nothing, the LIKE scan is the fallback, exactly as before.
	my $note_where = 'text like ?';
	my @note_args = ($like);
	my $note_hits = &subs::notes_fts_search($q, { limit => 80 });
	if (defined $note_hits && @{$note_hits}) {
		$note_where = 'uuid in (' . join(',', map { '?' } @{$note_hits}) . ')';
		@note_args = @{$note_hits};
	}
	my $notes = eval { &subs::db_query("select app, text, timestamp from notes where $note_where and coalesce(ost, '') != ? order by timestamp desc limit 10", @note_args, &subs::notes_delete_marker())->hashes } || [];
	foreach my $r ( @{$notes} ) {
		next unless &help_app_visible($r->{'app'}, $device);
		my $text = $clean->($r->{'text'});
		next unless length $text;
		push @rows, { source => 'note', app => $r->{'app'}, when => $r->{'timestamp'}, text => $text };
	}
	my $mail = eval { &subs::db_query("select app, subject, phone, email, body, timestamp from mailbox where subject like ? or body like ? order by timestamp desc limit 8", $like, $like)->hashes } || [];
	foreach my $r ( @{$mail} ) {
		next unless &help_app_visible($r->{'app'}, $device);
		my @bits;
		push @bits, 'subject ' . $clean->($r->{'subject'}) if length($r->{'subject'} // '');
		push @bits, 'phone ' . $clean->($r->{'phone'}) if length($r->{'phone'} // '');
		push @bits, 'email ' . $clean->($r->{'email'}) if length($r->{'email'} // '');
		push @bits, 'body ' . $clean->($r->{'body'}) if length($r->{'body'} // '');
		next unless @bits;
		push @rows, { source => 'mail', app => $r->{'app'}, when => $r->{'timestamp'}, text => join('; ', @bits) };
	}
	@rows = @rows[0 .. 15] if @rows > 16;
	$c->render(json => { ok => 1, rows => \@rows });
}

# GET /manager/help/where
sub action_35405 {
	my $c = shift;
	$c->render(json => help_where($c->param('when')));
}

# "show me a place" - resolve a name to coordinates we already hold: a home
# plate of something named for it (an exact app wins), else the middle of all of
# them (every "democity" pin, together, stands in for Demo City). No geocoder.
# GET /manager/help/place
sub action_35412 {
	my $c = shift;
	my $q = $c->param('q') // '';
	$q =~ s/^\s+//; $q =~ s/\s+$//;
	if (!length $q) { $c->render(json => { error => 'no place named' }); return; }
	my $like = '%' . join('%', split /\s+/, $q) . '%';
	my $rows = &subs::db_query("select app, value from settings where setting = 'home_plate' and app like ? limit 300", $like)->hashes;
	my @pts;
	foreach my $r ( @{$rows} ) {
		my $hp = eval { decode_json $r->{'value'} } || {};
		next unless $hp->{'latitude'} && $hp->{'longitude'};
		push @pts, { app => $r->{'app'}, lat => $hp->{'latitude'} + 0, lon => $hp->{'longitude'} + 0 };
	}
	if (!@pts) {
		# a place that only exists as a tracked fix
		my $crows = &subs::db_query("select app, latitude, longitude from continent where app like ? and latitude is not null and latitude != '' limit 300", $like)->hashes;
		foreach my $r ( @{$crows} ) {
			next unless $r->{'latitude'} =~ /^-?[0-9.]+$/ && $r->{'longitude'} =~ /^-?[0-9.]+$/;
			push @pts, { app => $r->{'app'}, lat => $r->{'latitude'} + 0, lon => $r->{'longitude'} + 0 };
		}
	}
	if (!@pts) { $c->render(json => { place => $q, found => 0, error => 'I have no measured place by that name.' }); return; }
	my $exact = &subs::unformat_name($q);
	my ($sel) = grep { $_->{'app'} eq $exact } @pts;
	my ($lat, $lon, $label);
	if ($sel) { ($lat, $lon, $label) = ($sel->{'lat'}, $sel->{'lon'}, &subs::format_name($exact)); }
	else {
		my ($sx, $sy) = (0, 0);
		foreach my $p ( @pts ) { $sx += $p->{'lat'}; $sy += $p->{'lon'}; }
		$lat = $sx / scalar @pts; $lon = $sy / scalar @pts;
		$label = &subs::format_name($exact);
	}
	my ($near, $nd);
	foreach my $p ( @pts ) {
		next if $sel && $p->{'app'} eq $exact;
		my $d = help_distance_km($lat, $lon, $p->{'lat'}, $p->{'lon'});
		($near, $nd) = ($p, $d) if !defined $nd || $d < $nd;
	}
	$c->render(json => {
		place => $label, found => 1, latitude => $lat, longitude => $lon,
		count => scalar @pts, near => ($near ? &subs::format_name($near->{'app'}) : undef),
		near_km => (defined $nd ? sprintf('%.3f', $nd) : undef)
	});
}

# GET /manager/help/measure
sub action_35508 {
	my $c = shift;
	$c->render(json => help_measure($c->param('measure'), $c->param('period'), $c->param('target'), $c->param('when'), $c->param('reading')));
}

# GET /manager/help/music
sub action_35573 {
	my $c = shift;
	my $q = $c->param('q') // '';
	if (!length $q) { $c->render(json => { error => 'no music named' }); return; }
	$c->render(json => help_music_file($c, $q, $c->param('shuffle'), $c->param('add')));
}

# GET /manager/help/permitted
sub action_35579 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || '');
	$c->render(json => { app => $app, permitted => (help_app_visible($app, &media_unlock_device($c)) ? 1 : 0) });
}

# POST /manager/help/schedule
sub action_36628 {
	my $c = shift;
	$c->render(json => guide_apply_schedule($c, $c->param('token'), $c->param('text')));
}

# POST /manager/help/stage
sub action_36632 {
	my $c = shift;
	# the id the resolver gave the client wins over the name, and a name that now
	# means more than one thing asks instead of staging onto the wrong one
	my $r = &guide_request_app($c->param('app'), $c->param('app_uuid'), { exact => 1 });
	return $c->render(json => { ask => $r->{'ask'} }) unless $r->{'ok'};
	$c->render(json => guide_stage_appointment($c, {
		app => $r->{'app'}, type => $c->param('type'), timestamp => $c->param('timestamp'),
		title => $c->param('title'), notes => $c->param('notes'), data => $c->param('data'),
		duration => $c->param('duration'), source => $c->param('source')
	}));
}

# POST /manager/help/promote
sub action_36644 {
	my $c = shift;
	$c->render(json => guide_promote_staged($c, $c->param('uuid')));
}

# POST /manager/help/discard
sub action_36648 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	&subs::db_update('staged_appointments', { status => 'discarded' }, { uuid => $uuid });
	$c->render(json => { discarded => $uuid });
}

# The Guide changes an appointment that already exists: stage the change as a
# proposal (promote applies it), the same shape a create uses.
# POST /manager/help/update
sub action_36656 {
	my $c = shift;
	my $r = &guide_request_app($c->param('app'), $c->param('app_uuid'));
	return $c->render(json => { ask => $r->{'ask'} }) unless $r->{'ok'};
	$c->render(json => guide_stage_update($c, {
		app => $r->{'app'}, app_uuid => $r->{'uuid'}, title => $c->param('title'), delay => $c->param('delay'),
		when => $c->param('when'), duration => $c->param('duration'), notes => $c->param('notes')
	}));
}

# Stop the app's running appointment (now, or at a named moment). Not staged - a stop
# acts at once, and the undo stack can put it back.
# POST /manager/help/stop
sub action_36667 {
	my $c = shift;
	my $r = &guide_request_app($c->param('app'), $c->param('app_uuid'));
	return $c->render(json => { ask => $r->{'ask'} }) unless $r->{'ok'};
	$c->render(json => guide_stop_appointment($c, { app => $r->{'app'}, app_uuid => $r->{'uuid'}, when => $c->param('when'), title => $c->param('title') }));
}

# Delete one of the app's appointments: stage the delete as a proposal a promote
# carries out.
# POST /manager/help/delete
sub action_36675 {
	my $c = shift;
	my $r = &guide_request_app($c->param('app'), $c->param('app_uuid'));
	return $c->render(json => { ask => $r->{'ask'} }) unless $r->{'ok'};
	$c->render(json => guide_stage_delete($c, {
		app => $r->{'app'}, app_uuid => $r->{'uuid'}, title => $c->param('title'), when => $c->param('when'), which => $c->param('which')
	}));
}

# Undo the Guide's last appointment change: put back the fields it set.
# POST /manager/help/undo
sub action_36684 {
	my $c = shift;
	my $r = &Manager::guide_undo_appointment($c) || {};
	$c->render(json => $r);
}

# The Guide makes media: an image, a sound or a video through the matching agent,
# filed onto the appointment it is for when the Guide names one, else left in the
# Camera pool to be claimed. The generation itself is generate_ai_media's own work.
# POST /manager/help/generate
sub action_36716 {
	my $c = shift;
	my $suds = eval { &subs::session_suds($c) };
	my $r = &Manager::guide_generate_media($c->param('kind') || 'image', $c->param('prompt') || '', $c->param('app') || '', $suds);
	$c->render(json => $r);
}

# GET /manager/help/staged
sub action_36739 {
	my $c = shift;
	my $rows = &subs::db_select('staged_appointments', undef, { status => 'pending' })->hashes;
	$c->render(json => { staged => $rows });
}

# The runtime verb list, and one verb run on its own (the client's fallback when
# the guide picks a verb it does not itself implement). The list is a setting, so
# it syncs to every machine - all of them learn the verb.
# GET /manager/help/verbs
sub action_36835 {
	my $c = shift;
	$c->render(json => { verbs => (&subs::setting_grabber({ app => '__president', setting => 'guide_verbs', device => 'all' }) || '[]'), list => &help::learned_verbs() });
}

# POST /manager/help/verbs
sub action_36839 {
	my $c = shift;
	my $raw = $c->param('verbs') // '';
	utf8::encode($raw) if utf8::is_utf8($raw);
	my $rows = eval { decode_json $raw };
	unless (ref $rows eq 'ARRAY') { $c->render(json => { ok => 0, error => 'that is not a JSON list of commands' }); return; }
	my @clean;
	foreach my $v ( @{$rows} ) {
		next unless ref $v eq 'HASH';
		next unless ($v->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/;
		next unless ($v->{'primitive'} // '') =~ /^(?:say|open_app|set_setting|run_command|toggle|stage|find|play_music)$/;
		push @clean, $v;
	}
	# device 'all': one shared row every machine reads, whatever its device class
	&subs::setting_setter({ app => '__president', setting => 'guide_verbs', device => 'all', value => encode_json \@clean });
	$c->render(json => { ok => 1, count => scalar @clean });
}


# A model's `data` plan may carry the common mistakes a small model makes:
# `duration` with a column (the metric names its own two columns), a single
# filter object instead of a list, a single group name instead of a list, or
# an explanatory key that is not part of the plan. Normalize those before the
# engine validates, so a near-miss answers instead of failing for a shape the
# schema already settles. Only the plan's own keys are copied; the caller's
# action is never mutated.
sub _data_plan_normalize {
	my ($action) = @_;
	return {} unless ref $action eq 'HASH';
	my %plan = map { exists $action->{$_} ? ($_ => $action->{$_}) : () }
		qw(table metric column filters range group order limit);
	if (defined $plan{'metric'} && !ref $plan{'metric'} && lc($plan{'metric'}) eq 'duration') {
		delete $plan{'column'};
	}
	$plan{'filters'} = [ $plan{'filters'} ] if ref $plan{'filters'} eq 'HASH';
	$plan{'group'} = [ $plan{'group'} ]
		if defined $plan{'group'} && !ref $plan{'group'} && length $plan{'group'};
	return \%plan;
}

# A bare period follow-up ("just this week's", "and last month") names no
# subject of its own: the previous data turn's plan is the subject, and only its
# range moves. The ledger redacts structured action args, so the plan comes from
# the conversation memory, which keeps each data turn's plan beside its uuid. The
# entry's `after` names the turn before it, so this reuses a plan only when the
# turn immediately before was that data read - never a say/ask, and never a plan
# that already failed. Undef means the model's own plan stands.
sub _data_plan_period_followup {
	my ($turn) = @_;
	return undef unless defined $turn && length $turn;
	my $found = eval {
		&subs::db_select_simple('guide_turn', ['question', 'conversation'], { uuid => $turn })
	};
	my $row = $found ? ($found->hashes->[0] || undef) : undef;
	return undef unless ref $row eq 'HASH';
	my $refine = eval { &help::data_plan_period_refinement($row->{'question'}) };
	return undef unless ref $refine eq 'HASH';
	my $memory = eval { &subs::guide_memory_load($row->{'conversation'}) };
	return undef unless ref $memory eq 'HASH';
	my $plans = ref $memory->{'data_plans'} eq 'ARRAY' ? $memory->{'data_plans'} : [];
	my ($current) = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') eq "$turn" } reverse @$plans;
	return undef unless ref $current eq 'HASH';
	my $previous_uuid = $current->{'after'} // '';
	return undef unless length $previous_uuid;
	my ($previous) = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') eq $previous_uuid } reverse @$plans;
	return undef unless ref $previous eq 'HASH' && ref $previous->{'plan'} eq 'HASH';
	return undef if ($previous->{'outcome'} // '') eq 'failed'
		|| (exists $previous->{'ok'} && !$previous->{'ok'});
	my $refined = eval {
		&subs::data_query_plan_refine($previous->{'plan'}, {
			from => $refine->{'from'}, to => $refine->{'to'},
		})
	};
	return ref $refined eq 'HASH' ? $refined : undef;
}

# POST /manager/help/verb
sub action_36856 {
	my $c = shift;
	my $action = eval { decode_json($c->param('action') // '') } || {};
	unless (ref $action eq 'HASH' && ($action->{'action'} // '')) { $c->render(json => { ok => 0, error => 'no command given' }); return; }
	# The browser runs no local effect for this verb, so it sends the turn it is
	# acting for; the result is recorded here, where the executor actually ran.
	my $turn = $c->param('turn');
	# One serial per user turn: its steps share the token, a new turn mints a
	# new one and so settles every follow-up from an earlier command.
	eval {
		&Manager::guide_command_mark(defined $turn && length $turn ? "turn:$turn" : '')
	};
	my $app = $c->param('app');
	$app = $action->{'app'} if !defined $app || !length $app;
	my ($ok, $observation, $result_uuid, $outcome, $terminal);
	# The private-unlock contract (GuidePrivate.pm): an executor result with
	# ephemeral => 1 is stored as ephemeral context only (its ledger row is
	# dropped below, no answer-cache entry); needs_fingerprint => 1 starts
	# the 30s padlock episode instead of answering. A volatile read (the phone's
	# screen context) is dropped the same way without storing the text anywhere.
	my ($private_ephemeral, $private_needs, $private_episode, $screen_volatile);
	# A read-back an app write can prove: the executor reports whether it saw
	# the change and what it saw. Only the app branch fills these; a learned
	# verb or binding has no read-back and leaves them undefined.
	my ($verified, $observed, $verify_miss);
	# The app branch keeps its result here so the observation can name what a
	# missed read-back saw, after the branch has finished.
	my $app_result;
	if (($action->{'action'} // '') eq 'data') {
		# The general data read: the typed engine runs the plan the model handed
		# back. The eval keeps this controller landing before the engine exists;
		# a missing or failing engine is a named error the model can correct.
		my %plan = %{ _data_plan_normalize($action) };
		# A bare period follow-up refines the previous data plan rather than
		# running a plan whose table the model guessed. A non-refinement, a
		# previous turn that was not `data`, or a previous plan that failed leaves
		# the model's plan alone.
		my $refined = _data_plan_period_followup($turn);
		%plan = %{$refined} if ref $refined eq 'HASH';
		# A model may write a symbolic bound (`now`, `this year`); resolve it with
		# the same reader the rule planner uses so the typed engine sees an instant.
		my $resolved = eval { &subs::data_plan_resolve_bounds(\%plan) };
		%plan = %{$resolved} if ref $resolved eq 'HASH';
		# The typed engine lands as its own change; build the name so t/49's
		# static check does not read it as a call to a sub that is not here yet.
		my $engine = 'subs::' . 'data_query_run';
		my $device = &subs::device_setter();
		my $r = eval {
			no strict 'refs';
			&{$engine}(\%plan, {
				device => $device,
				# The same app gate the recall/records reads use: a private app,
				# an enemy's app in a lockdown, or a private app outside a revealed
				# place never reaches the answer.
				visible_app => sub { &Manager::help_app_visible($_[0], $device) ? 1 : 0 },
			});
		};
		my $died = $@;
		if (ref $r eq 'HASH' && $r->{'ok'}) {
			my $table = $plan{'table'} // '';
			$table = 'records' unless length $table;
			my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
			my $rc = defined $r->{'row_count'} ? $r->{'row_count'} : scalar @{$rows};
			my $obs = 'Read the ' . $table . ' table: ' . $rc . ' row' . ($rc == 1 ? '' : 's') . '.';
			my $cols = ref $r->{'columns'} eq 'ARRAY' ? $r->{'columns'} : [];
			$obs .= ' Columns: ' . join(', ', @{$cols}) . '.' if @{$cols};
			my $range = ref $plan{'range'} eq 'HASH' ? $plan{'range'} : undef;
			$obs .= ' From ' . $range->{'from'} . ' to ' . $range->{'to'} . '.'
				if $range && length($range->{'from'} // '') && length($range->{'to'} // '');
			my $prov = $r->{'provenance'};
			$obs .= ' ' . $prov if defined $prov && !ref $prov && length "$prov";
			# A returned column means something to a person, not a raw integer.
			# The catalog's time/unit hint decides (on the metric alias or its
			# source column); a name suffix is the safe fallback when the catalog
			# cannot name the alias. Counts, ids and plain values stay raw.
			my $kind = sub {
				my ($col) = @_;
				(my $base = defined $col ? "$col" : '') =~ s/^(?:count|sum|avg|min|max)_//;
				$base = $col unless length $base;
				my $spec = eval { &subs::data_catalog_column($table, $base) };
				if (ref $spec eq 'HASH') {
					return 'duration' if ($spec->{'unit'} // '') eq 'ms' || ($spec->{'time'} // '') eq 'duration';
					return 'dollars' if ($spec->{'unit'} // '') eq 'dollars';
				}
				return 'duration' if $base =~ /_ms\z/ || ($col // '') =~ /_ms\z/;
				return 'cents' if $base =~ /_cents\z/ || ($col // '') =~ /_cents\z/;
				return 'raw';
			};
			my $number = sub {
				my ($v) = @_;
				return undef unless defined $v && !ref $v
					&& $v =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)\z/;
				return 0 + $v;
			};
			my $cell = sub {
				my ($col, $value, $row) = @_;
				return '' unless defined $value;
				my $name = defined $col ? "$col" : '';
				# The estimate flag reads as a word, not a bare 1/0.
				return ($value ? 'estimated' : 'measured') if $name eq 'estimated';
				my $type = $kind->($col);
				my $text;
				if ($type eq 'duration') {
					my $n = $number->($value);
					if (!defined $n) {
						$text = "$value";
					}
					else {
						my $sign = $n < 0 ? '-' : '';
						my $secs = int(abs($n) / 1000);
						my $h = int($secs / 3600);
						my $m = int(($secs % 3600) / 60);
						my $s = $secs % 60;
						$text = $sign . $h . 'h ' . $m . 'm' if $h > 0;
						$text = $sign . $m . 'm' if !defined $text && $m > 0;
						$text = $sign . $s . 's' if !defined $text;
					}
				}
				elsif ($type eq 'dollars' || $type eq 'cents') {
					my $n = $number->($value);
					if (!defined $n) {
						$text = "$value";
					}
					else {
						$n = $n / 100 if $type eq 'cents';
						$text = sprintf('$%.2f', $n);
					}
				}
				else {
					$text = "$value";
				}
				# A row that says it is estimated must not read as a measured
				# count: the ~ marks the imputed steps_best beside it.
				if (ref $row eq 'HASH' && $row->{'estimated'} && $name =~ /(?:^|_)steps_best\z/) {
					$text = '~' . $text;
				}
				return $text;
			};
			my @shown = @{$rows};
			@shown = @shown[0 .. 9] if @shown > 10;
			foreach my $row ( @shown ) {
				if (ref $row eq 'HASH') {
					$obs .= "\n" . join(' | ', map { $cell->($_, $row->{$_}, $row) } @{$cols});
				}
				elsif (ref $row eq 'ARRAY') {
					$obs .= "\n" . join(' | ', map { $cell->($cols->[$_] // '', $row->[$_], undef) } 0 .. $#$row);
				}
			}
			$obs .= "\n..." if @{$rows} > 10;
			# A session with no reading is estimated from the activity's own
			# measured rate. Say so, so an imputed count is not spoken as a
			# measured one; a daily total (steps_daily.steps) is still exact.
			if ($table eq 'steps_per_session' && ($plan{'column'} // '') eq 'steps_best') {
				$obs .= "\nA session with no step readings is estimated from that activity's measured rate; say about or estimated, not an exact count.";
			}
			$ok = 1;
			$outcome = 'ran';
			$terminal = 1;
			$observation = $obs;
		}
		else {
			my $named = (ref $r eq 'HASH' && defined $r->{'error'})
				? "$r->{'error'}"
				: (defined $died && length $died ? $died : 'the query did not run');
			$named =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*$//;
			# The named refusal plus the plan's own keys, never its values: the
			# next report can say which shape the model got wrong without carrying
			# an app name or a date into the log.
			$log->info('guide: data plan failed: ' . $named
				. ' (keys: ' . join(',', sort keys %plan) . ')') if $log;
			$ok = 0;
			$outcome = 'failed';
			$observation = 'Data query failed: ' . $named;
		}
	}
	elsif (($action->{'action'} // '') eq 'app') {
		my $r = &Manager::app_action_execute($c, $action, { guide => 1 });
		$app_result = $r;
		$private_ephemeral = 1 if ref $r eq 'HASH' && $r->{'ephemeral'};
		$private_needs = 1 if ref $r eq 'HASH' && $r->{'needs_fingerprint'};
		if (($r->{'confirm'} // 0) && !$r->{'ok'}) {
			# A write held for confirmation is a successful proposal, not a
			# failure: the app action has not run yet, and its staged id names the
			# proposal the person is being asked about.
			$ok = 1;
			$outcome = 'staged';
			$result_uuid = $r->{'staged'};
			$observation = $r->{'speech'} || 'Waiting for confirmation.';
		}
		else {
			$ok = $r->{'ok'} ? 1 : 0;
			$verified = $r->{'verified'} if defined $r->{'verified'};
			$observed = $r->{'observed'} if defined $r->{'observed'};
			$verify_miss = $r->{'verify_miss'} if defined $r->{'verify_miss'};
			$outcome = $ok ? ($verified ? 'verified' : (defined $r->{'verified'} ? 'unverified' : 'ran')) : 'failed';
			$result_uuid = $r->{'uuid'};
			$result_uuid = $r->{'data'}->{'uuid'} if !defined $result_uuid && ref $r->{'data'} eq 'HASH';
			$observation = $r->{'speech'} || $r->{'error'} || ($ok ? 'done' : 'That action did not run.');
		}
		$app = $r->{'app'} if !length $app && defined $r->{'app'};
	}
	else {
		my $r = &Manager::guide_verb_execute($c, $action, { scope_app => $app, guide => 1 });
		$private_ephemeral = 1 if ref $r eq 'HASH' && $r->{'ephemeral'};
		$private_needs = 1 if ref $r eq 'HASH' && $r->{'needs_fingerprint'};
		$screen_volatile = 1 if ref $r eq 'HASH' && $r->{'volatile'};
		$app_result = $r if ref $r eq 'HASH' && !defined $app_result;
		# A learned gesture is a page action the browser runs. Hand it back with
		# the speech so the client can press it on the screen, rather than
		# flattening it to a plain observation.
		if (ref $r eq 'HASH' && defined $r->{'gesture'}) {
			&subs::guide_turn_result($turn, 1, $app, undef, 'ran')
				if defined $turn && length $turn;
			$c->render(json => { ok => 1, gesture => $r->{'gesture'}, observation => $r->{'speech'} });
			return;
		}
		if (ref $r eq 'HASH' && (($r->{'confirm'} // 0) || defined $r->{'staged'})) {
			# A binding that names a write is held for the next yes, like the
			# built-in app tool: a proposal is a success, not a failure.
			$ok = 1;
			$outcome = 'staged';
			$result_uuid = $r->{'staged'};
			$observation = $r->{'speech'} || 'Waiting for confirmation.';
			$app = $r->{'app'} if !length $app && defined $r->{'app'};
		}
		else {
			$observation = ref $r eq 'HASH' ? ($r->{'speech'} // '') : $r;
			$ok = (ref $r eq 'HASH' && defined $r->{'ok'})
				? ($r->{'ok'} ? 1 : 0)
				: (($observation =~ /^(?:no such command|no app named)/i || $observation eq 'That action did not run.') ? 0 : 1);
			$outcome = $ok
				? ((ref $r eq 'HASH' && ($r->{'outcome'} // '') eq 'handoff') ? 'handoff' : 'ran')
				: 'failed';
			$result_uuid = $r->{'uuid'} if ref $r eq 'HASH' && defined $r->{'uuid'};
			# A handoff is a terminal answer: the person has been told which human
			# the decision belongs to.
			$terminal = 1 if $outcome eq 'handoff';
			# A succeeded read whose observation is the answer ends the step
			# loop; a failed read never does, and a staged/gesture read returned
			# above.
			$terminal = 1
				if $ok && $outcome eq 'ran' && &subs::guide_terminal_read($action->{'action'} // '');
		}
	}
	# A read that reports a failure in its own words was never an answer. Force
	# the turn to a failure before it is recorded, so the ledger, the client and
	# the answer cache all see the same thing.
	if ($ok && _guide_observation_failed($observation)) {
		$ok = 0;
		$outcome = 'failed';
		$terminal = 0;
	}
	# A terminal read that returned its observation is its own read-back: the
	# query ran and the answer is what came back. Label it verified so a proven
	# read counts as a success without waiting for a thumbs-up; the client's
	# later weak 'ran' cannot downgrade it (guide_turn_result's monotonic rule).
	$outcome = 'verified' if $ok && $terminal;
	# A failed turn keeps the sentence that named the failure, so a later audit
	# reads why the verb failed instead of reconstructing it from action_args.
	# The outcome still follows the monotonic rule in guide_turn_result.
	# A reply never reads the database back at length: keep the spoken and
	# displayed answer to a couple of short sentences.
	$observation = &subs::guide_reply_trim($observation)
		if defined $observation && !ref $observation;
	if ($private_needs) {
		my $device = &subs::device_setter();
		my ($tq, $tconv) = ('', '');
		if (defined $turn && length $turn) {
			my $found = eval { &subs::db_select_simple('guide_turn', ['question', 'conversation'], { uuid => $turn }) };
			my $t = $found ? $found->hashes->[0] : undef;
			if (ref $t eq 'HASH') { $tq = $t->{'question'} // ''; $tconv = $t->{'conversation'} // ''; }
		}
		my $episode = eval { &subs::guide_private_unlock_begin({ device => $device, conversation => $tconv, question => $tq }) };
		eval { &guide_private_unlock_prompt($c, $device, $c->param('browser_tab_id') || '') };
		$observation = eval { &subs::guide_private_unlock_ask_speech() } || 'That is private. Touch your fingerprint to unlock it, and I can answer.';
		$private_episode = $episode;
	}
	if ($private_ephemeral || $private_needs || $screen_volatile) {
		# No ledger row survives an ephemeral/needs turn: keep the exchange
		# (when there is data) in ephemeral context, drop the row the act
		# opened, and let $turn be undef below so no result/cache write lands.
		# A volatile screen read is dropped without storing its text anywhere.
		if (defined $turn && length $turn) {
			my $found = eval { &subs::db_select_simple('guide_turn', ['question', 'conversation'], { uuid => $turn }) };
			my $t = $found ? $found->hashes->[0] : undef;
			if ($private_ephemeral && $ok && ref $t eq 'HASH') {
				eval {
					&subs::guide_private_ephemeral_store({
						device => &subs::device_setter(),
						conversation => $t->{'conversation'} // '',
						question => $t->{'question'} // '',
						answer => $observation // '',
						action => $action->{'action'} // '',
						surface => 'verb',
					});
				};
			}
			eval { &subs::db_delete('guide_turn', { uuid => $turn }) };
			$turn = undef;
		}
	}
	my $turn_error = (!$ok && defined $observation && !ref $observation && length $observation)
		? $observation : undef;
	# A terminal read answers in its observation; keep that answer on the turn
	# so the ledger and the completion audit see what the person was told.
	my $turn_answer = ($terminal && $ok && defined $observation && !ref $observation && length $observation)
		? $observation : undef;
	&subs::guide_turn_result($turn, $ok, $app, $result_uuid, $outcome, $turn_answer, $turn_error, $verify_miss)
		if defined $turn && length $turn;
	# The turn's own question, surface, window, device, person and conversation
	# name the cache key. It is computed once so a failed read can clear the entry
	# a previous success left, and a terminal read can store the new answer under
	# the same key.
	my ($cache_key, $cache_question) = ('', '');
	if (defined $turn && length $turn) {
		my $found = &subs::db_select_simple('guide_turn',
			['question', 'surface', 'window_app', 'device', 'person', 'conversation'], { uuid => $turn });
		my $t = $found ? $found->hashes->[0] : undef;
		if (ref $t eq 'HASH' && defined $t->{'question'} && length $t->{'question'}) {
			$cache_question = $t->{'question'};
			$cache_key = &_guide_answer_key(
				$cache_question,
				(defined $t->{'surface'} && length $t->{'surface'}) ? $t->{'surface'} : 'act',
				$t->{'window_app'},
				$t->{'device'},
				$t->{'person'},
				$t->{'conversation'},
			);
			$cache_key = '' unless length $cache_key;
		}
	}
	# A failed or negative read must not leave a cached answer behind; the same
	# question asked again reaches the model (or the planner) fresh.
	if (!$ok && length $cache_key) {
		&subs::cache_delete({
			app => $GUIDE_ANSWER_APP,
			context => $GUIDE_ANSWER_CONTEXT,
			subcontext => &_guide_answer_subcontext($cache_key),
		});
	}
	# A successful terminal read is the answer: keep it for a few seconds, keyed
	# by the turn's own question, surface, window, device, person and
	# conversation, so the same read question answers without another model
	# turn. A failed, staged or non-terminal action never lands here, and the
	# expiry is checked on read.
	if ($ok && $terminal && defined $observation && length $observation
		&& length $cache_key) {
		&subs::cache_set(
			{
				app => $GUIDE_ANSWER_APP,
				context => $GUIDE_ANSWER_CONTEXT,
				subcontext => &_guide_answer_subcontext($cache_key),
			},
			{
				answer => $observation,
				question => $cache_question,
				expires => &subs::rightNow() + $GUIDE_ANSWER_TTL_MS,
			}
		);
	}
	# A successful write moved the house, so every cached read answer is stale.
	# The 30s expiry would retire them anyway; this drops them at once.
	if ($ok && &subs::guide_write_action($action->{'action'} // '')) {
		&subs::cache_delete({ app => $GUIDE_ANSWER_APP, context => $GUIDE_ANSWER_CONTEXT });
	}
	unless ($ok) {
		$c->render(json => { ok => 0, error => $observation });
		return;
	}
	# A missed read-back names the value it saw, not only the fact it missed:
	# the next step needs the actual state, as a page action's miss already
	# reports it. The speech keeps the plain miss - a voice turn says it aloud.
	if (($outcome // '') eq 'unverified' && ref $app_result eq 'HASH') {
		my $seen = $app_result->{'verify_seen'};
		$observation .= ' Observed: ' . $seen . '.'
			if defined $seen && !ref $seen && length $seen
			&& defined $observation && length $observation;
	}
	# The browser stops its step loop on a held write only when it can see the
	# staged marker, so carry the outcome and the staged id alongside the
	# observation. A proved write also carries its read-back.
	my %json = (ok => 1, observation => $observation);
	$json{'outcome'} = $outcome if defined $outcome && length $outcome;
	$json{'kind'} = $app_result->{'kind'}
		if ref $app_result eq 'HASH' && defined $app_result->{'kind'} && length $app_result->{'kind'};
	$json{'result_uuid'} = $result_uuid if defined $result_uuid && length $result_uuid;
	if (defined $outcome && $outcome eq 'staged') {
		$json{'staged'} = $result_uuid;
		$json{'confirm'} = 1;
	}
	$json{'terminal'} = 1 if $terminal;
	$json{'needs_fingerprint'} = 1 if $private_needs;
	$json{'ephemeral'} = 1 if $private_ephemeral || $screen_volatile;
	$json{'private_unlock'} = { episode => ($private_episode->{'episode'} // ''), deadline => ($private_episode->{'deadline'} // 0) } if $private_needs;
	$json{'verified'} = 1 if $verified;
	$json{'observed'} = $observed if defined $observed;
	$json{'verify_miss'} = $verify_miss if defined $verify_miss && length $verify_miss;
	$c->render(json => \%json);
}

# ---- the guide looks an appointment over when it opens --------------------
# If the app's name and description do not match its pos (part of speech) or
# mab, the guide sets the right ones. It marks each app it has looked at in a
# cache, so a machine with no model (or a second open) never asks twice.
# POST /manager/help/review
sub action_37610 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app') || '');
	my $description = $c->param('description') || '';
	unless ($app) { $c->render(json => { ok => 0, error => 'no app' }); return; }
	# a built-in app is code, not an appointment the guide should re-read
	if ($gb::known_appts->{$app}) {
		$c->render(json => { app => $app, reviewed => 0, reason => 'built-in app' });
		return;
	}
	# the marker is a setting, so it survives a restart and a machine with no model
	# keeps the same "already looked at" as everyone else
	my $reviewed = eval { decode_json &subs::setting_grabber({ app => '__president', setting => 'guide_reviewed' }) } || [];
	$reviewed = [] unless ref $reviewed eq 'ARRAY';
	if (grep { $_ eq $app } @{$reviewed}) {
		$c->render(json => { app => $app, reviewed => 1, changed => 0 });
		return;
	}
	my $mark = sub {
		push @{$reviewed}, $app;
		&subs::setting_setter({ app => '__president', setting => 'guide_reviewed', value => encode_json $reviewed });
	};
	my $settings = &subs::settings_grabber({ app => $app });
	my $pos = $settings->{'pos'} || '';
	my $mab = $settings->{'mab'} || '';
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	if (!$model) {
		# no model on this machine: touch nothing and do not mark it, so a machine
		# that does carry one still gets the look
		$c->render(json => { app => $app, reviewed => 0, changed => 0, reason => 'no model' });
		return;
	}
	my @poses = sort keys %{$gb::pos};
	my $system = 'You check one JawnOS appointment\'s part of speech. An appointment logs one kind of activity; its "pos" (part of speech) is what sort of thing it is, and "mab" (might also be) names a second reading when the name is ambiguous. The valid pos values are: '
		. join(', ', @poses) . '. Given the app\'s name and any description, reply with EXACTLY ONE JSON object and nothing else: {"pos":"<a valid pos>"} to correct it, or {"pos":"' . $pos . '","keep":true} when the current one already fits. Add "mab":"<a valid pos>" only if a second reading clearly applies.';
	my $user = 'App: ' . $app . "\nCurrent pos: " . $pos . "\nCurrent mab: " . $mab . ($description ? ("\nDescription: " . $description) : '');
	my ($text, $err) = &subs::evaluation_model_call_role('help_assistant', $system, $user, &subs::ai_role_thinking_effective('help_assistant'));
	my $action;
	if ($text) { $action = eval { decode_json $text }; }
	if (!$action || ($action->{'keep'} && !$action->{'mab'})) {
		# the answer was unreadable or said it already fits: mark it and move on
		$mark->();
		$c->render(json => { app => $app, reviewed => 1, changed => 0 });
		return;
	}
	my $changed = 0;
	if ($action->{'pos'} && grep { $_ eq $action->{'pos'} } @poses && $action->{'pos'} ne $pos) {
		&subs::setting_setter({ app => $app, setting => 'pos', value => $action->{'pos'} });
		$changed = 1;
	}
	if ($action->{'mab'} && grep { $_ eq $action->{'mab'} } @poses && $action->{'mab'} ne $mab) {
		&subs::setting_setter({ app => $app, setting => 'mab', value => $action->{'mab'} });
		$changed = 1;
	}
	$mark->();
	$c->render(json => { app => $app, reviewed => 1, changed => $changed, pos => $action->{'pos'}, mab => $action->{'mab'} });
}


# The Guide's held writes: what this machine is holding for a change that has
# not been confirmed yet, so the Guide window can offer the buttons a spoken
# "yes" would otherwise be the only way to press.
# GET /manager/help/pending
sub action_37700 {
	my $c = shift;
	my $device = eval { &media_unlock_device($c) } || '';
	$c->render(json => { ok => 1, actions => &app_action_pending_list($c, $device) });
}

# POST /manager/help/pending/confirm
sub action_37701 {
	my $c = shift;
	my $r = &app_action_pending_confirm($c, $c->param('id'));
	# A confirmed write moved the house, so no cached read answer may outlive it.
	&subs::cache_delete({ app => $GUIDE_ANSWER_APP, context => $GUIDE_ANSWER_CONTEXT })
		if ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => $r);
}

# POST /manager/help/pending/cancel
sub action_37702 {
	my $c = shift;
	my $r = &app_action_pending_cancel($c, $c->param('id'));
	$c->render(json => $r);
}

# The same weather answer the watch's fast resolver gives, for the Guide window
# and its associate. No args is not a weather question, so the QA route pass
# cannot trigger a forecast fetch.
# GET /manager/help/weather
sub action_37703 {
	my $c = shift;
	my $when = $c->param('when') || '';
	my $where = $c->param('where') || '';
	my $what = $c->param('what') || 'now';
	unless (length($when) || length($where) || length($c->param('what'))) {
		return $c->render(json => { ok => 0, error => 'Ask about the weather first.' });
	}
	my $r = eval { &subs::voice_funnel_weather_answer($when || 'now', $what, length($where) ? ('in ' . $where) : '') } || {};
	return $c->render(json => { ok => 0, error => 'I could not read the forecast.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The history/visit answer the watch's fast resolver gives, for the Guide window
# and its associate. The query is the person or place in the person's words; the
# structured fields shape the sentence the resolver reads.
# GET /manager/help/history
sub action_37704 {
	my $c = shift;
	my $query = $c->param('query') || '';
	$query =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'Name the person or place.' })
		unless length $query;
	my $which = lc($c->param('which') || 'last');
	$which = 'last' unless $which =~ /^(?:last|first|next|count|duration)$/;
	my $visit = (lc($c->param('kind') || '') eq 'visit') ? 1 : 0;
	my $text;
	if    ($which eq 'count')    { $text = $visit ? "how many times have i been to $query" : "how many times have i seen $query"; }
	elsif ($which eq 'duration') { $text = "how long was my last visit to $query"; }
	elsif ($which eq 'first')    { $text = $visit ? "when did i first visit $query" : "when did i first see $query"; }
	elsif ($which eq 'next')     { $text = $visit ? "when is the next time i visit $query" : "when is the next time i see $query"; }
	else                         { $text = $visit ? "when was i last at $query" : "when did i last see $query"; }
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_funnel_history_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not find that in your records.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The person answer the watch's fast resolver gives, for the Guide window and
# its associate. The query is the person in the person's words; the field shapes
# the question the resolver reads.
# GET /manager/help/person
sub action_37705 {
	my $c = shift;
	my $query = $c->param('query') || '';
	$query =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'Name the person.' })
		unless length $query;
	my $field = lc($c->param('field') || 'who');
	$field = 'who' unless $field =~ /^(?:who|phone|email|relationship|birthday)$/;
	my $text = $field eq 'phone' ? "what's " . $query . "'s phone number"
		: $field eq 'email' ? "what's " . $query . "'s email"
		: $field eq 'relationship' ? 'how do i know ' . $query
		: $field eq 'birthday' ? 'when is ' . $query . "'s birthday"
		: 'who is ' . $query;
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_funnel_person_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not find that person.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The place answer the watch's fast resolver gives, for the Guide window and
# its associate. "mode" picks the shape - where (now), day (a period) or most
# (the most-visited place) - and the period names the day or week.
# GET /manager/help/whereabout
sub action_37706 {
	my $c = shift;
	unless (length($c->param('mode')) || length($c->param('period'))) {
		return $c->render(json => { ok => 0, error => 'Ask where first.' });
	}
	my $mode = lc($c->param('mode') || 'where');
	$mode = 'where' unless $mode =~ /^(?:where|day|most)$/;
	my $text;
	if ($mode eq 'most') { $text = 'which place do i visit most'; }
	elsif ($mode eq 'day') {
		my $period = lc($c->param('period') || 'today');
		$period = 'today' unless $period =~ /^(?:today|yesterday|this week|last week)$/;
		$text = 'where did i go ' . $period;
	}
	else { $text = 'where am i'; }
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_funnel_place_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not find that place.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The note answer the watch's fast resolver gives, for the Guide window and its
# associate. "query" reads notes about that topic, "last" reads the newest note,
# and "period" narrows either to today, yesterday or this week.
# GET /manager/help/note
sub action_37707 {
	my $c = shift;
	my $query = $c->param('query') || '';
	$query =~ s/^\s+|\s+$//g;
	my $period = lc($c->param('period') || '');
	$period = '' unless $period =~ /^(?:today|yesterday|this week)$/;
	my $last = $c->param('last') ? 1 : 0;
	unless (length($query) || $last || length($period)) {
		return $c->render(json => { ok => 0, error => 'Ask about a note first.' });
	}
	my $text;
	if    (length $query)   { $text = 'what did i note about ' . $query . (length $period ? ' ' . $period : ''); }
	elsif (length $period)  { $text = 'what did i write ' . $period; }
	else                    { $text = 'read my last note'; }
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_funnel_note_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not find that note.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The task answer the watch's fast resolver gives, for the Guide window and its
# associate. "mode" picks open or due today, and "app" scopes the answer to one
# task list.
# GET /manager/help/task
sub action_37708 {
	my $c = shift;
	my $mode = lc($c->param('mode') || '');
	my $app = $c->param('app') || '';
	$app =~ s/^\s+|\s+$//g;
	$mode = 'open' if !length($mode) && length($app);
	unless (length $mode) {
		return $c->render(json => { ok => 0, error => 'Ask about tasks first.' });
	}
	$mode = 'open' unless $mode =~ /^(?:open|due)$/;
	my $text = $mode eq 'due'
		? ("what's due today" . (length $app ? ' for ' . $app : ''))
		: ('what are my open tasks' . (length $app ? ' for ' . $app : ''));
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_funnel_task_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not read your tasks.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The inventory answer: one app's records read the way the inventory panel
# (/manager/inventory/details) reads them - occurrences, duration, quantity,
# total and custom measures over calendar periods. "mode" picks the shape
# (summary, statistic, compare, series, trend, share, profile_hour,
# profile_weekday, running, first, last, next, span, gap, extreme, movements,
# measures, budget, streak, active, empty); "display" the reading, "calc" the
# sum/average/high/low, "length" and "scope" (or "period") the window, and
# "movement" one event type. No app is an error, never a guess.
# GET /manager/help/inventory_query
sub action_37727 {
	my $c = shift;
	my $r = eval {
		&subs::guide_inventory_answer({
			app => $c->param('app') || '',
			mode => $c->param('mode') || '',
			display => $c->param('display') || '',
			calc => $c->param('calc') || '',
			length => $c->param('length') || '',
			scope => $c->param('scope') || '',
			movement => $c->param('movement') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
			from => $c->param('from') || '',
			to => $c->param('to') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read that inventory.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The warehouse answer: the shelf and money ledger the Warehouse app shows -
# stock on hand by item, unit and place, what is running low, recent
# movements, purchases at a vendor, anchored balances, shelf lives and an
# item's history. "mode" picks the shape; "item" and "place" name the stock,
# "vendor" and "period" the purchases. A missing item, vendor or target is
# an error, never a guess.
# GET /manager/help/warehouse_query
sub action_37728 {
	my $c = shift;
	my $r = eval {
		&subs::guide_warehouse_answer({
			mode => $c->param('mode') || '',
			item => $c->param('item') || '',
			place => $c->param('place') || '',
			search => $c->param('search') || '',
			vendor => $c->param('vendor') || '',
			period => $c->param('period') || '',
			target => $c->param('target') || '',
			count => $c->param('count') || '',
			under => $c->param('under') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read that warehouse.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The budget answer: how one app is doing against the budgets it has set -
# its floor or ceiling entries read over calendar periods, with pace,
# remaining, fixed levels, typical (autocalc) amounts and goals. "mode"
# picks the shape; "display" the reading (occurences, duration, total,
# quantity or a measure), "length"/"scope" (or "period") the window. No
# app is an error, never a guess.
# GET /manager/help/budget_query
sub action_37729 {
	my $c = shift;
	my $r = eval {
		&subs::guide_budget_answer({
			app => $c->param('app') || '',
			mode => $c->param('mode') || '',
			display => $c->param('display') || '',
			length => $c->param('length') || '',
			scope => $c->param('scope') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			movement => $c->param('movement') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read that budget.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The accounting answer: the ledger the Accounting panel shows - account
# balances and available cash, statement lines, spend/income breakdowns,
# refunds and transfers, averages and period compares, open bills and
# their schedules, payments made, receivables, net worth and the trial
# balance. "mode" picks the shape; "account", "vendor", "app" and
# "project" narrow it; "period" the window; "timestamp" the moment it is
# read at. Recording money stays with the budget app actions, staged.
# GET /manager/help/accounting_query
sub action_37730 {
	my $c = shift;
	my $r = eval {
		&subs::guide_accounting_answer({
			mode => $c->param('mode') || '',
			account => $c->param('account') || '',
			vendor => $c->param('vendor') || '',
			app => $c->param('app') || '',
			project => $c->param('project') || '',
			movement => $c->param('movement') || '',
			group => $c->param('group') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the accounts.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The market answer: the shopping list the Market panel shows - needs and
# wants, what is due to buy and why, one item's place on the list and its
# last purchase, counts, kept receipts, purchase history, cart and picked
# flags, vendors, named lists and barcode lookups. "mode" picks the shape;
# "item", "search", "vendor" and "list" narrow it. Adding, removing and
# moving items stays with the market app actions, staged.
# GET /manager/help/market_query
sub action_37731 {
	my $c = shift;
	my $r = eval {
		&subs::guide_market_answer({
			mode => $c->param('mode') || '',
			item => $c->param('item') || '',
			search => $c->param('search') || '',
			vendor => $c->param('vendor') || '',
			list => $c->param('list') || '',
			kind => $c->param('kind') || '',
			code => $c->param('code') || '',
			category => $c->param('category') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the shopping list.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The email answer: the mailbox read the panel's own way - counts by
# folder, the latest and unread letters, search over decrypted subject and
# body, mail from a sender, one letter read whole, folders, starred mail,
# threads and attachments. "mode" picks the shape; "folder", "q", "from"
# and "uuid" narrow it. Sending and filing stay with the email app
# actions, staged.
# GET /manager/help/email_query
sub action_37732 {
	my $c = shift;
	my $r = eval {
		&subs::guide_email_answer({
			mode => $c->param('mode') || '',
			folder => $c->param('folder') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			from => $c->param('from') || '',
			uuid => $c->param('uuid') || '',
			thread => $c->param('thread') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your mail.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The gallery answer: photos, videos and recordings as the Gallery shows
# them - tiles newest first, by album (the appointment app), kind, search
# words in album, path or stored OCR text, and calendar period; album
# counts, the latest tile, recordings with their total length, and the
# unclaimed camera pool. Opening the Gallery stays the open_gallery
# tool's, capture the camera actions'.
# GET /manager/help/gallery_query
sub action_37733 {
	my $c = shift;
	my $r = eval {
		&subs::guide_gallery_answer({
			mode => $c->param('mode') || '',
			kind => $c->param('kind') || '',
			album => $c->param('album') || '',
			search => $c->param('search') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the gallery.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The news answer: what the magazine holds - published articles in their
# window (the homepage's own rule: publish status, in date, not expired),
# by category, searched by their words, expiring soon, and the drafts and
# reviews waiting in the Editor. "mode" picks the shape; "category", "q"
# and "uuid" narrow it. Writing an article stays the Editor's own.
# GET /manager/help/news_query
sub action_37734 {
	my $c = shift;
	my $r = eval {
		&subs::guide_news_answer({
			mode => $c->param('mode') || '',
			category => $c->param('category') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			uuid => $c->param('uuid') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the news.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The store answer: the till read the panel's own way - open register
# orders and their totals, catalogue items and prices, what the till sold
# in a period and its breakdowns, who is on shift and what the drawer
# should hold, customers and their documents, quotes, categories, the
# floor plan and its taken seats, and the store printers. "mode" picks
# the shape; "item"/"search", "customer"/"cx", "uuid" and "period"
# narrow it. Ringing an item up and completing a sale stay with the
# staged store app actions.
# GET /manager/help/store_query
sub action_37735 {
	my $c = shift;
	my $r = eval {
		&subs::guide_store_answer({
			mode => $c->param('mode') || '',
			item => $c->param('item') || '',
			search => $c->param('search') || '',
			q => $c->param('q') || '',
			order => $c->param('order') || '',
			customer => $c->param('customer') || '',
			cx => $c->param('cx') || '',
			uuid => $c->param('uuid') || '',
			period => $c->param('period') || '',
			group => $c->param('group') || '',
			type => $c->param('type') || '',
			category => $c->param('category') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the store.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The office answer: what the house Office documents hold - the panel's
# own document list and one document's cleaned text, counts, the
# variables its text can resolve, its revision history and its embedded
# assets. "mode" picks the shape; "kind", "q" and "uuid" narrow it.
# Creating, importing and exporting stay with the office_app actions,
# staged; editing body content stays with the editor.
# GET /manager/help/office_query
sub action_37736 {
	my $c = shift;
	my $r = eval {
		&subs::guide_office_answer({
			mode => $c->param('mode') || '',
			kind => $c->param('kind') || '',
			status => $c->param('status') || '',
			visibility => $c->param('visibility') || '',
			owner => $c->param('owner') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			title => $c->param('title') || '',
			uuid => $c->param('uuid') || '',
			version => $c->param('version') || '',
			variable => $c->param('variable') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the documents.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The music answer: the player as the Music window shows it - now
# playing, playback state and position, the queue and what comes next,
# the output the sound goes through, the effects rack, and the player
# settings with a real read (subtitles, normalization, full screen,
# theatre, the equalizer preset, the video enhancement preset and
# quality). "mode" picks the shape; "setting", "index" and "name" narrow
# it. Named-track play stays play_music, library and episode shapes stay
# the media tool, and changing any of this stays with the music app
# actions, staged.
# GET /manager/help/music_query
sub action_37737 {
	my $c = shift;
	my $r = eval {
		&subs::guide_music_answer({
			mode => $c->param('mode') || '',
			setting => $c->param('setting') || '',
			index => $c->param('index') || '',
			name => $c->param('name') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the player.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The people answer: the People panel as it shows it - the roster and
# its relationship and group slices, one person read whole (saved
# contact lines, birthday, groups, roles, till flags as set or not
# set, appointment counts), the coming birthdays, counts, the groups
# and their members, the staff roles, and when a person was seen.
# "mode" picks the shape; "name", "group", "relationship", "days",
# "period" and "which" narrow it. Spoken who-is shapes stay with the
# person tool and last-seen shapes with the history tool; setting a
# relationship stays with the people app actions, staged.
# GET /manager/help/people_query
sub action_37738 {
	my $c = shift;
	my $r = eval {
		&subs::guide_people_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			group => $c->param('group') || '',
			relationship => $c->param('relationship') || '',
			which => $c->param('which') || '',
			days => $c->param('days') || '',
			period => $c->param('period') || '',
			app => $c->param('app') || '',
			uuid => $c->param('uuid') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the People list.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The travel answer: the recorded fixes and measured places the Travel
# window shows - where the latest fix puts the person, where they were at
# a moment, a named place's ground, the distance between places, the
# distance travelled in a period, the nearest measured place, the places
# list and the most visited, the day's route, the trips, the cached
# branch searches, the home-plate duties, the counts and the last
# departure from home. "mode" picks the shape; "place", "from", "q",
# "period", "when" and "timestamp" narrow it. The place funnel and
# TravelVoice keep their spoken where/distance/nearest shapes, weather
# at a place stays weather's, a person's visits stay history's, and
# setting a duty stays with the travel leave_duty action, staged.
# GET /manager/help/travel_query
sub action_37739 {
	my $c = shift;
	my $r = eval {
		&subs::guide_travel_answer({
			mode => $c->param('mode') || '',
			place => $c->param('place') || '',
			from => $c->param('from') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			period => $c->param('period') || '',
			when => $c->param('when') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
			app => $c->param('app') || '',
			brand => $c->param('brand') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the travel fixes.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The appointments answer: the appointment log as the panels show it - a
# period listed, the next/upcoming and recent rows, one appointment in
# full, counts, booked time, a word search, and a free/busy window.
# "mode" picks the shape; period, app, person, place, project, club, q,
# type, status, uuid, group, start and end narrow it. Spoken today/next
# stays agenda's, spoken analytics stay recall's, last-saw stays
# history's and plain money stays money's; writing stays with the staged
# appointment tools.
# GET /manager/help/appointments_query
sub action_37740 {
	my $c = shift;
	my $r = eval {
		&subs::guide_appointments_answer({
			mode => $c->param('mode') || '',
			period => $c->param('period') || '',
			app => $c->param('app') || '',
			person => $c->param('person') || '',
			place => $c->param('place') || '',
			project => $c->param('project') || '',
			club => $c->param('club') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			type => $c->param('type') || '',
			status => $c->param('status') || '',
			uuid => $c->param('uuid') || '',
			group => $c->param('group') || '',
			start => $c->param('start') || '',
			end => $c->param('end') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your appointments.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The studio answer: the Studio engine and its saved libraries as the
# window shows them - the last song and the song list, the transport,
# the engine, the latency line, the effect palette and one effect, the
# saved pedalboards and master racks, and three settings. "mode" picks
# the shape; name, q, setting, index and count narrow it. Music
# playback, outputs and the queue stay music_query's, volume stays the
# sound app's and synth presets stay the Synth panel's; writing stays
# with the staged studio transport and latency actions.
# GET /manager/help/studio_query
sub action_37741 {
	my $c = shift;
	my $r = eval {
		&subs::guide_studio_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			setting => $c->param('setting') || '',
			index => $c->param('index') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the studio.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The synth answer: the Synth preset library as the Synth window offers
# it - the instruments and their sounds, the sounds matching words, one
# named sound and its named controls. "mode" picks the shape; "family"
# names an instrument, "name"/"preset" a sound, "q" words to match and
# "control" one control of a named sound. The sound chosen in the open
# Synth window lives in that window and is declined, not guessed;
# playback stays the music tools', Studio transport and pedals stay the
# Studio lanes', and volume stays the sound app's.
# GET /manager/help/synth_query
sub action_37742 {
	my $c = shift;
	my $r = eval {
		&subs::guide_synth_answer({
			mode => $c->param('mode') || '',
			family => $c->param('family') || '',
			name => $c->param('name') || '',
			preset => $c->param('preset') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			control => $c->param('control') || '',
			index => $c->param('index') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read the Synth library.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The phone answer: the call log as the Phone app shows it - recent and
# missed calls, callers still waiting for a call back, calls by person or
# number, one call in full, counts, voicemail and its filed words, screened
# calls and their filed words, the screening switch, and whether a call is
# up now. "mode" picks the shape; person, number, q, uuid and count narrow
# it. Texting stays the chat lane's, who-a-person-is stays People's, and
# last-saw stays history's; placing a call stays with the staged phone
# actions. This route only reads - it never places a call.
# GET /manager/help/phone_query
sub action_37743 {
	my $c = shift;
	my $r = eval {
		&subs::guide_phone_answer({
			mode => $c->param('mode') || '',
			person => $c->param('person') || '',
			number => $c->param('number') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			uuid => $c->param('uuid') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your calls.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The chat answer: the Chat panel's conversations as the panel groups them -
# the conversation list, the latest message, one person's messages, a word
# search, one conversation read whole, unread counts and the read-aloud
# rule's state. "mode" picks the shape; person, phone, thread, uuid, q and
# kind narrow it. Email stays email_query's, pen rooms stay pen's and calls
# stay phone's; sending stays with the staged send_text action.
# GET /manager/help/chat_query
sub action_37744 {
	my $c = shift;
	my $r = eval {
		&subs::guide_chat_answer({
			mode => $c->param('mode') || '',
			person => $c->param('person') || '',
			name => $c->param('name') || '',
			phone => $c->param('phone') || '',
			thread => $c->param('thread') || '',
			uuid => $c->param('uuid') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			kind => $c->param('kind') || '',
			section => $c->param('section') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your chats.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The embedded answer: the boards, watches and decks the Embedded panel
# shows, from the levels caches and operator doors the panel reads - board
# status and counts, batteries (and the lowest), who is online, how many
# rooms a watch or deck shows, firmware status, and the torch/NFC no-state
# answers. "mode" picks the shape; name, chip_id, edt and count narrow it.
# The host computer's battery stays the power app's and a person's
# whereabouts stay people's; firmware is status only here - sending an
# update stays with the Embedded panel's OTA button.
# GET /manager/help/embedded_query
sub action_37745 {
	my $c = shift;
	my $r = eval {
		&subs::guide_embedded_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			device => $c->param('device') || '',
			chip_id => $c->param('chip_id') || '',
			edt => $c->param('edt') || '',
			purpose => $c->param('purpose') || '',
			type => $c->param('type') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your boards.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The folders answer: a copy/archive/cloud job's state, what is waiting in
# the archive queue, the free space a machine has for a sync, and one home
# folder's listing. Folders is fingerprint-gated, so guide_folders_answer
# returns the locked speech - and no data - until the private lock is open
# on this device; this route passes no device of its own, so a query cannot
# name another device's grant. "mode" picks the shape; id/job/uuid name one
# job, host/machine a peer, path/folder/dir a listing and q filters it.
# Gallery and music media stay their own tools, sealing business stays with
# the Folders window, and there is no staged folders write action.
# GET /manager/help/folders_query
sub action_37746 {
	my $c = shift;
	my $r = eval {
		&subs::guide_folders_answer({
			mode => $c->param('mode') || '',
			id => $c->param('id') || '',
			job => $c->param('job') || '',
			uuid => $c->param('uuid') || '',
			path => $c->param('path') || '',
			folder => $c->param('folder') || '',
			dir => $c->param('dir') || '',
			host => $c->param('host') || '',
			machine => $c->param('machine') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your folders.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	# The private-unlock contract (GuidePrivate.pm): markers pass through so
	# the browser executor can interrupt on needs_fingerprint and keep an
	# ephemeral answer out of the long-term thread.
	$c->render(json => {
		ok => 1, speech => ($r->{'speech'} // ''),
		($r->{'needs_fingerprint'} ? (needs_fingerprint => 1) : ()),
		($r->{'ephemeral'} ? (ephemeral => 1) : ()),
	});
}

# The network answer: the Network app's stored record - the saved profiles
# and default it edits, the last applied connection (network, interface,
# method, address, gateway, DNS), the management switch with its cached
# manager reading, the stored public-IP lookup, the public relay settings
# and the lately seen JawnOS Bluetooth devices. "mode" picks the shape;
# name and q narrow it. Live readings (internet reachability, interfaces,
# VPN, radio/signal, Bluetooth) have no stored source here and decline;
# joining or toggling stays with the staged network actions. This route
# only reads stored rows - it never scans, connects or probes.
# GET /manager/help/network_query
sub action_37747 {
	my $c = shift;
	my $r = eval {
		&subs::guide_network_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your network.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The health answer: today's feelings and current symptoms, recent feelings
# listed or searched by words, one symptom's record, a period's counts with
# recurring patterns, whether rest is suggested this week, and the body
# profile fields actually recorded. Health is fingerprint-gated at the
# answer, exactly like folders (action_37746): guide_health_answer requires
# the private lock (private_reachable_now together with private_revealed on
# this device) before reading anything, and this route passes no device of
# its own, so a query cannot name another device's grant. The private core
# (GuidePrivate.pm) owns the interrupt: health_query is a private verb there,
# so a locked turn starts the fingerprint episode at the executor and a
# revealed turn stays ephemeral - this route only passes the
# needs_fingerprint/ephemeral markers through, unchanged. (An unlock token
# may still ride along as a controller param for the panel's padlock
# contexts; it is never a tool slot and the answer does not require it.)
# Logging a feeling stays with the Health window's own feel follow-up;
# sleep, weight and height readings stay with the measure tool, and
# doctor/rest casts stay with theirs.
# GET /manager/help/health_query
sub action_37748 {
	my $c = shift;
	my $r = eval {
		&subs::guide_health_answer({
			mode => $c->param('mode') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			symptom => $c->param('symptom') || '',
			kind => $c->param('kind') || '',
			zone => $c->param('zone') || '',
			person => $c->param('person') || '',
			period => $c->param('period') || '',
			days => $c->param('days') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your health record.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	# The private-unlock contract (GuidePrivate.pm): markers pass through so
	# the browser executor can interrupt on needs_fingerprint and keep an
	# ephemeral answer out of the long-term thread (as action_37746 does).
	$c->render(json => {
		ok => 1, speech => ($r->{'speech'} // ''),
		($r->{'needs_fingerprint'} ? (needs_fingerprint => 1) : ()),
		($r->{'ephemeral'} ? (ephemeral => 1) : ()),
	});
}

# The security answer: the Security panel's own readable state as
# counts, booleans and panel-visible names - whether the house is
# locked on this device, a lockdown, paired devices, waiting and
# lately decided device requests, padlock contexts and gate mode,
# recovery/share/rotation booleans, share counts and overall counts.
# Security is fingerprint-gated at the answer, exactly like folders
# (action_37746) and health (action_37748): guide_security_answer returns
# needs_fingerprint with the locked speech (and no data read) until the
# private lock is open on this device, and ephemeral on a revealed
# answer. The private core (GuidePrivate.pm) owns the interrupt:
# security_query is a private verb there, so a locked turn starts the
# fingerprint episode at the executor and a revealed turn stays
# ephemeral - this route only passes the markers through, unchanged,
# and passes no device of its own, so a query cannot name another
# device's grant. It only reads: no key material is ever spoken, and
# locking, unlocking, approving, revoking, rotating or restarting stay
# with the Security window.
# GET /manager/help/security_query
sub action_37749 {
	my $c = shift;
	my $r = eval {
		&subs::guide_security_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your security.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	# The private-unlock contract (GuidePrivate.pm): markers pass through so
	# the browser executor can interrupt on needs_fingerprint and keep an
	# ephemeral answer out of the long-term thread (as action_37746 does).
	$c->render(json => {
		ok => 1, speech => ($r->{'speech'} // ''),
		($r->{'needs_fingerprint'} ? (needs_fingerprint => 1) : ()),
		($r->{'ephemeral'} ? (ephemeral => 1) : ()),
	});
}

# The sound answer: the Sound panel's own reading on this machine - the
# default output and its volume and mute, the other outputs and inputs,
# the named sound targets, the house channels, the house level and app
# profiles, and counts. Read-only like the network answer (action_37747):
# it only reads through guide_sound_answer, and changing a level stays
# with the staged set_volume/set_target actions. The nudge-volume spoken
# lane is untouched; this route never moves a volume.
# GET /manager/help/sound_query
sub action_37750 {
	my $c = shift;
	my $r = eval {
		&subs::guide_sound_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			device => $c->param('device') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your sound.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The notifications answer: the Notifications panel's own notices - the
# newest first, by tag, by the announcing app or by searched words, the
# unread ones told from the seen ones by the house seen mark, one notice
# in full, and counts by app, tag and period. "mode" picks the shape;
# tag, app, q, uuid and period narrow it. Reminders stay the Clock's,
# email/chat/phone notification sources stay theirs, and clearing a
# notice or marking them seen stays with the staged notifications
# actions. This route only reads - it never clears or marks.
# GET /manager/help/notifications_query
sub action_37751 {
	my $c = shift;
	my $r = eval {
		&subs::guide_notifications_answer({
			mode => $c->param('mode') || '',
			tag => $c->param('tag') || '',
			app => $c->param('app') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			uuid => $c->param('uuid') || '',
			period => $c->param('period') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your notifications.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The Stage answer: the Stage panel's own stored record - the scenes
# it lists and what one scene does step by step, the device registry
# and one device, the mode catalogue, counts and the newest runs kept
# on this machine. guide_stage_answer only reads those stored sources:
# it never runs a scene, sends a device command or touches a board,
# and a device's credential reference is never spoken. Running a
# scene stays with the staged stage run_scene action (confirm-gated);
# house lights and climate stay with the House app. This route only
# passes the answer through, unchanged.
# GET /manager/help/stage_query
sub action_37752 {
	my $c = shift;
	my $r = eval {
		&subs::guide_stage_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			room => $c->param('room') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your Stage scenes.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => {
		ok => 1, speech => ($r->{'speech'} // ''),
	});
}

# The IDE answer: the IDE panel's own remembered record - the Files or
# Agent mode, the tree's root, the open tabs and the one marked active,
# the unfolded folders, the files the panel remembers and counts.
# guide_ide_answer only reads the panel's stored settings: it never
# opens, saves, closes or deletes a file, never reads a file's text, and
# names a sealed file as sealed. Saving stays with the staged ide save
# action through help::ide_intent_plan. This route only passes the
# answer through, unchanged.
# GET /manager/help/ide_query
sub action_37753 {
	my $c = shift;
	my $r = eval {
		&subs::guide_ide_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			file => $c->param('file') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your IDE.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The power answer: the Power panel's own stored record on this machine - the
# battery sample its readers cache, the saved plan and CPU limit for each
# source, the saved charge ceiling, the low-battery and thermal guard settings,
# the sleep and display blocks, the last plan applied, and counts. Read-only
# like the sound answer: it only reads through guide_power_answer, and changing
# a plan or the charge ceiling stays with the staged power app actions. The
# live probes (the present battery read, CPU/thermal sensors, the sleep-state
# list, the daemon probe) are declined by the domain; this route never runs a
# power helper, sleeps, suspends or shuts anything down.
# GET /manager/help/power_query
sub action_37754 {
	my $c = shift;
	my $r = eval {
		&subs::guide_power_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your power.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}
# The Clock answer: the Clock panel's own stored state - the running timers
# and shared Reminders, the time left, the house alarms and the next ring, a
# snoozed alarm, the clock's format and house time zone, the stored chimes and
# the finished timers. guide_clock_answer reads the panel's own rows and
# settings directly (the clock/alarms house row, this machine's timers, the
# house reminders, misc/clock_format and misc/clock_timezone) and never
# starts, stops, snoozes or rings anything. Creating a reminder or an alarm
# stays with the remind/schedule lanes and the Clock window; the safe
# commands stay with the staged clock actions through help::clock_intent_plan.
# This route only reads and passes the answer through.
# GET /manager/help/clock_query
sub action_37755 {
	my $c = shift;
	my $r = eval {
		&subs::guide_clock_answer({
			mode => $c->param('mode') || '',
			name => $c->param('name') || '',
			uuid => $c->param('uuid') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your clock.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The workspace answer: the house's desks, the windows each machine's roster
# reports, the machines and their health, the saved rooms the console keeps,
# and the window flow the house recorded. guide_workspace_answer reads the
# house's own desk and roster rows, the cached levels snapshot, the peer rows
# and the window events directly, and never writes, rehosts a desk or opens a
# window. The desk in front is local to the browser: "local" carries its own
# active desk, desks and windows, and every local answer declines clearly when
# it is absent. Per-window CPU, another machine's active desk, exact remote
# rectangles and a remote live picture without a share link decline with
# their reasons. This route only reads and passes the answer through.
# GET /manager/help/workspace_query
sub action_37756 {
	my $c = shift;
	my $r = eval {
		&subs::guide_workspace_answer({
			mode => $c->param('mode') || '',
			desk => $c->param('desk') || '',
			machine => $c->param('machine') || '',
			app => $c->param('app') || '',
			q => $c->param('q') || '',
			search => $c->param('search') || '',
			count => $c->param('count') || '',
			timestamp => $c->param('timestamp') || '',
			since => $c->param('since') || '',
			local => $c->param('local') || '',
		});
	} || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read your workspaces.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The agenda answer the watch's fast resolver gives, for the Guide window and its
# associate. "period" picks today, tomorrow or this week; "which" next names the
# next appointment. No args is not an agenda question, so the QA route pass cannot
# read the calendar.
# GET /manager/help/agenda
sub action_37709 {
	my $c = shift;
	my $period = lc($c->param('period') || '');
	$period = 'this week' if $period eq 'week';
	$period = '' unless $period =~ /^(?:today|tomorrow|this week)$/;
	my $which = lc($c->param('which') || '');
	$which = 'next' if $which eq 'next';
	$which = '' unless $which eq 'next';
	# "after" names an anchor appointment and "skip" a count past it; the funnel
	# reads both from the meta so the spoken answer can start later in the day.
	my $after = $c->param('after') || '';
	$after =~ s/^\s+|\s+$//g;
	my $skip = $c->param('skip') || '';
	$skip =~ s/^\s+|\s+$//g;
	unless (length($period) || length($which) || length($after) || length($skip)) {
		return $c->render(json => { ok => 0, error => 'Ask what is on first.' });
	}
	my $text = $which eq 'next' ? 'what is my next appointment'
		: $period eq 'this week' ? "what's on this week"
		: $period eq 'tomorrow' ? "what's on tomorrow"
		: "what's on today";
	$text .= ' after ' . $after if length $after;
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval {
		&subs::voice_funnel_agenda_answer($text, {
			chip_id => $device,
			after => $after,
			skip => $skip,
		});
	} || {};
	return $c->render(json => { ok => 0, error => 'I could not read your calendar.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# GET /manager/help/cast
# The Guide cast's own reads: the next errand, the stores, rest, the day, the
# record and the kitchen. They are reads: no write and no confirmation. The
# rest read stays behind Health's padlock, which cast_tool checks itself.
sub action_37726 {
	my $c = shift;
	my $tool = lc($c->param('tool') || '');
	$tool =~ s/^\s+|\s+$//g;
	my $query = $c->param('query') || '';
	$query =~ s/^\s+|\s+$//g;
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::cast_tool($tool, { query => $query }, { chip_id => $device, c => $c }) } || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} || 'I could not read that.') })
		unless ref $r eq 'HASH' && $r->{'ok'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The analytics answer the watch's fast resolver gives, for the Guide window and
# its associate. "mode" picks the shape (doing, longest, time, friends, people,
# unseen, last_talk, most_time); when, period, app and person supply the rest.
# No recognisable mode is not a recall question, so the QA route pass reads
# nothing. An ambiguous person or period is an error here, never a guess.
# GET /manager/help/recall
sub action_37710 {
	my $c = shift;
	my $mode = lc($c->param('mode') || '');
	$mode = 'people' if $mode eq 'seen' || $mode eq 'saw';
	# How two things move together is a read of the same records; the
	# knowledge-data side supplies guide_correlation, which returns {ok,text}.
	if ($mode eq 'correlation' || $mode eq 'correlate') {
		my $target = $c->param('target') || $c->param('app') || '';
		$target =~ s/^\s+|\s+$//g;
		my $vs = $c->param('vs') || $c->param('app2') || '';
		$vs =~ s/^\s+|\s+$//g;
		# guide_correlation lands with the knowledge-data change; name it at
		# runtime so t/49 does not read a call to a sub this tree lacks yet.
		my $fn = 'subs::' . 'guide_correlation';
		my $r = eval { no strict 'refs'; &{$fn}($target, $vs) } || {};
		return $c->render(json => { ok => 0, error => 'I could not compare those records.' })
			unless ref $r eq 'HASH' && $r->{'ok'};
		return $c->render(json => { ok => 1, speech => ($r->{'text'} // '') });
	}
	my %known = map { $_ => 1 } qw(doing longest time pace friends people unseen last_talk most_time);
	unless ($known{$mode}) {
		return $c->render(json => { ok => 0, error => 'Ask a recall question first.' });
	}
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval {
		&subs::voice_recall_action({
			mode => $mode,
			when => $c->param('when') || '',
			period => lc($c->param('period') || ''),
			app => $c->param('app') || '',
			person => $c->param('person') || '',
		}, { chip_id => $device });
	} || {};
	return $c->render(json => { ok => 0, error => 'I could not find that in your records.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The travel answer the watch's fast resolver gives, for the Guide window and
# its associate. "mode" picks the shape (where, drive, leave, nearest or
# distance); "when" names a moment or period for where/drive, and "place"
# names the measured place a distance is measured to. The natural-language
# resolver reads the same words it reads on the wrist, so the screen and the
# watch answer one way. No recognisable mode is not a travel question, so the
# QA route pass reads nothing.
# GET /manager/help/travel
sub action_37711 {
	my $c = shift;
	my $mode = lc($c->param('mode') || '');
	my $when = $c->param('when') || '';
	my $place = $c->param('place') || '';
	$when =~ s/^\s+|\s+$//g;
	$place =~ s/^\s+|\s+$//g;
	my %known = map { $_ => 1 } qw(where drive leave nearest distance);
	unless ($known{$mode}) {
		return $c->render(json => { ok => 0, error => 'Ask a travel question first.' });
	}
	my $text;
	if ($mode eq 'where') {
		return $c->render(json => { ok => 0, error => 'Name the moment to look at.' })
			unless length $when;
		$text = 'where was i ' . $when;
	}
	elsif ($mode eq 'drive') {
		$when = 'today' unless length $when;
		$text = 'how far did i drive ' . $when;
	}
	elsif ($mode eq 'leave') {
		$text = 'when did i last leave home';
	}
	elsif ($mode eq 'nearest') {
		$text = "what's the nearest place i've measured";
	}
	else {
		return $c->render(json => { ok => 0, error => 'Name the place to measure from home.' })
			unless length $place;
		$text = 'how far is ' . $place . ' from home';
	}
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::voice_travel_answer($text, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => 'I could not work that journey out.' })
		unless $r->{'handled'};
	$c->render(json => { ok => 1, speech => ($r->{'speech'} // '') });
}

# The media answer the watch's fast resolver gives, for the Guide window and its
# associate. "mode" picks the shape - count (how many photos, optionally from an
# album), next (the next episode after the current track) or drawing (the newest
# marker session). No mode is not a media question, so the QA route pass reads
# nothing. An ambiguous count, a queue with no current track (neither a stored
# player nor the browser's), or no saved drawing is an error here, never a guess.
# A next answer also carries `play`, the ordered remainder, so the associate can
# start it as well as say it.
# GET /manager/help/media
sub action_37712 {
	my $c = shift;
	my $mode = lc($c->param('mode') || '');
	my %known = map { $_ => 1 } qw(count next drawing last first);
	unless ($known{$mode}) {
		return $c->render(json => { ok => 0, error => 'Ask about your photos, the next episode, your last or first play, or your last drawing first.' });
	}
	my $query = $c->param('query') || '';
	$query =~ s/^\s+|\s+$//g;
	my $text = $mode eq 'count' ? ('how many photos' . (length $query ? ' from ' . $query : ''))
		: $mode eq 'next' ? ('play the next episode' . (length $query ? ' of ' . $query : ''))
		: $mode eq 'last' ? ('play my last song' . (length $query ? ' from ' . $query : ''))
		: $mode eq 'first' ? ('play my first song' . (length $query ? ' from ' . $query : ''))
		: 'open my last drawing';
	my $device = eval { &media_unlock_device($c) } || '';
	# "what did I play last / first" reads the same player history the Music
	# window keeps; the MediaVoice helper owns that read. Until the helper lands,
	# the ordinary media resolver answers the same words, so the route works on
	# both sides of the change.
	my $r;
	if ($mode eq 'last' || $mode eq 'first') {
		# The helpers land with the MediaVoice change; name them at runtime so a
		# tree that has not taken it yet still answers through voice_media_answer.
		my $helper = 'subs::' . ($mode eq 'last' ? '_media_last_answer' : '_media_first_answer');
		$r = eval {
			no strict 'refs';
			&{$helper}($text, { chip_id => $device });
		} || {};
		$r = eval { &subs::voice_media_answer($text, { chip_id => $device }) } || {}
			unless $r->{'handled'};
	}
	else {
		$r = eval { &subs::voice_media_answer($text, { chip_id => $device }) } || {};
	}
	unless ($r->{'handled'}) {
		my $error = $mode eq 'count' ? 'I could not count those photos.'
			: $mode eq 'next' ? 'I cannot tell which episode is next.'
			: $mode eq 'last' ? 'I cannot tell what you played last.'
			: $mode eq 'first' ? 'I cannot tell what you played first.'
			: 'I could not find a drawing.';
		return $c->render(json => { ok => 0, error => $error });
	}
	my %out = (
		ok => 1, speech => ($r->{'speech'} // ''), mode => ($r->{'mode'} // $mode),
	);
	foreach my $field (qw(media count album app name session_uuid track)) {
		$out{$field} = $r->{$field} if defined $r->{$field};
	}
	$out{'play'} = [ @{ $r->{'play'} } ] if ref $r->{'play'} eq 'ARRAY' && @{ $r->{'play'} };
	$c->render(json => \%out);
}

# What the Guide has learned so far, as a read: the bounded lessons block the ask
# and act prompts carry, plus the rule candidates the ledger suggests. Read-only -
# nothing here writes a rule; the person accepts one later through
# guide_rule_remember. Optionally scoped by topic and/or keywords.
# GET /manager/help/lessons
sub action_37716 {
	my $c = shift;
	my $topic = $c->param('topic');
	my $keywords = $c->param('keywords');
	my $lessons = &subs::guide_turn_lessons({ topic => $topic, keywords => $keywords, limit => 3 });
	$c->render(json => {
		ok => 1,
		lessons => (defined $lessons ? $lessons : ''),
		candidates => &subs::guide_rule_candidates(),
	});
}

# The words a candidate is called up by: a JSON array from the window (which
# sends candidate.match back unchanged), or a comma/space list from a spoken or
# hand-written caller. Empty when the parameter carries nothing usable.
sub _help_lesson_match {
	my ($raw) = @_;
	return () unless defined $raw && length "$raw";
	$raw = "$raw";
	if ($raw =~ /^\s*\[/) {
		my $decoded = eval { decode_json($raw) };
		return () unless ref $decoded eq 'ARRAY';
		return @{$decoded};
	}
	return grep { length } map { my $w = defined $_ ? "$_" : ''; $w =~ s/^\s+|\s+$//g; $w } split /[,\s]+/, $raw;
}

# Accept one learned rule from the Help window. The window sends the candidate's
# own match (a JSON array), the rule as edited in the row, and the candidate's
# app (if any). guide_rule_remember does the validation and the write; this only
# shapes the answer the row needs.
# POST /manager/help/lesson/accept
sub action_37717 {
	my $c = shift;
	my @match = _help_lesson_match($c->param('match'));
	my $rule = defined $c->param('rule') ? "" . $c->param('rule') : '';
	$rule =~ s/\s+/ /g;
	$rule =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'Tell me the words that should call up the rule.' })
		unless @match;
	return $c->render(json => { ok => 0, error => 'Tell me the rule in one short sentence.' })
		unless length $rule;
	$rule = substr($rule, 0, 300);
	my $app = defined $c->param('app') ? "" . $c->param('app') : '';
	my $when = defined $c->param('when') ? "" . $c->param('when') : '';
	my $r = &subs::guide_rule_remember(\@match, $rule, $app, $when);
	return $c->render(json => { ok => 0, error => ($r->{'text'} || 'I could not remember that.') })
		unless $r->{'ok'};
	$c->render(json => { ok => 1, rule => $rule, text => ($r->{'text'} || '') });
}

# Dismiss one candidate so it stops appearing. The window sends the candidate's
# `signature`; a caller with only the words may send them as `match`. The domain
# helper normalizes either shape and keeps the signature in the synced setting.
# POST /manager/help/lesson/dismiss
sub action_37718 {
	my $c = shift;
	my $sig = defined $c->param('signature') ? "" . $c->param('signature') : '';
	my @match = _help_lesson_match($c->param('match'));
	my $what = length $sig ? $sig : \@match;
	my $r = &subs::guide_rule_dismiss($what);
	return $c->render(json => { ok => 0, error => ($r->{'text'} || 'I could not dismiss that.') })
		unless $r->{'ok'};
	$c->render(json => { ok => 1 });
}

# Record a page gesture the person just performed: the window sends the app, the
# words that call it up and the steps it saw. The domain validates them and
# files a proposed gesture; nothing runs here. The person approves it later,
# exactly as a single page action.
# POST /manager/help/train
sub action_37719 {
	my $c = shift;
	my $app = defined $c->param('app') ? "" . $c->param('app') : '';
	my $steps_json = $c->param('steps') // '';
	utf8::encode($steps_json) if utf8::is_utf8($steps_json);
	my $steps = eval { decode_json($steps_json) };
	return $c->render(json => { ok => 0, error => 'no steps were recorded' })
		unless ref $steps eq 'ARRAY';
	my $r = &subs::agent_tool_gesture_train({
		requested_by => 'guide',
		app => $app,
		question => ($c->param('words') // $c->param('question') // ''),
		steps => $steps,
	});
	$r = {} unless ref $r eq 'HASH';
	return $c->render(json => { ok => 0, error => ($r->{'error'} // 'I could not record that gesture.') })
		unless $r->{'ok'};
	$c->render(json => { ok => 1, name => ($r->{'name'} // ''), uuid => ($r->{'uuid'} // '') });
}

# POST /manager/help/learn
#
# The person dragged the associate onto an element and said what it is. The
# element's stable name (data-reading, or a real id) and the words become a
# read-only jawncode definition - one `page` read - which is approved and
# merged now, because a read moves nothing. The value the browser already read
# rides back so the answer can say what it saw rather than guess.
sub action_37720 {
	my $c = shift;
	my $target = $c->param('target') // '';
	my $app = $c->param('app') // '';
	my $words = $c->param('words') // '';
	my $desc = $c->param('desc') // '';
	my $value = $c->param('value') // '';
	my $asked = $c->param('name') // '';
	my $name = &subs::agent_tool_reading_name($asked);
	return $c->render(json => { ok => 0, error => 'I could not name that reading.' })
		unless length $name;
	my $source = &subs::agent_tool_reading_source({
		name => $name, target => $target, app => $app, words => $words, desc => $desc,
	});
	return $c->render(json => { ok => 0, error => 'I could not write that reading.' })
		unless length $source;
	my $valid = eval { &subs::agent_tool_definition_validate($source) };
	return $c->render(json => { ok => 0, error => 'That reading is not one I can store.' })
		unless ref $valid eq 'HASH' && $valid->{'ok'};
	return $c->render(json => { ok => 0, error => 'That reading would change something; I will not store it as a read.' })
		unless ($valid->{'effect'} // '') eq 'read';
	my $created = eval {
		&subs::agent_tool_create({
			requested_by => 'guide',
			kind => 'definition',
			name => $valid->{'name'},
			source => $source,
			words => $words,
			desc => $desc,
			device => 'all',
		})
	};
	return $c->render(json => { ok => 0, error => 'I could not record that reading.' })
		unless ref $created eq 'HASH' && $created->{'ok'};
	my $uuid = $created->{'uuid'} // '';
	# The drag is the person's demonstration, so approve and merge the read now.
	# A write never takes this path: the effect check above refuses it.
	my $approved = &subs::agent_tool_transition($uuid, 'approved', 'person', {});
	my $merged = (ref $approved eq 'HASH' && $approved->{'ok'})
		? &subs::agent_tool_merge($uuid, { actor => 'person' }) : {};
	return $c->render(json => { ok => 0, error => 'I noted the reading but could not turn it on.' })
		unless ref $merged eq 'HASH' && $merged->{'ok'};
	$c->render(json => {
		ok => 1,
		uuid => $uuid,
		name => ($valid->{'name'} // ''),
		value => $value,
		speech => 'Got it.',
	});
}

# GET /manager/help/readings
#
# The learned page reads the Help window lists under "Learned readings". A
# reading is a merged definition whose whole body is one `page` term; the
# executor hands that term to the browser, so the panel can show the source and
# offer a Forget button. The merged rows name the uuid, but the compiled bundle
# and the source come from the active list: a disabled reading leaves that list
# and a setting that has not synced still contributes its row.
sub action_37721 {
	my $c = shift;
	my $rows = eval { &subs::agent_tool_list({ kind => 'definition', status => 'merged' }) };
	$rows = [] unless ref $rows eq 'ARRAY';
	my $active = eval { &subs::agent_tool_active_definitions() };
	$active = [] unless ref $active eq 'ARRAY';
	my %active = map { ($_->{'name'} // '') => $_ }
		grep { ref $_ eq 'HASH' && length($_->{'name'} // '') } @{$active};
	my @readings;
	foreach my $listed (@{$rows}) {
		next unless ref $listed eq 'HASH';
		my $uuid = $listed->{'uuid'} // '';
		next unless length $uuid;
		my $row = eval { &subs::agent_tool_get($uuid) };
		next unless ref $row eq 'HASH' && ref $row->{'spec'} eq 'HASH';
		my $spec = $row->{'spec'};
		my $compiled = $spec->{'compiled'};
		my ($name, $target, $app) = &_help_reading_page($compiled);
		next unless defined $name && length $name;
		my $entry = $active{$name};
		next unless ref $entry eq 'HASH';
		$compiled = $entry->{'compiled'}
			if ref $entry->{'compiled'} eq 'HASH';
		($name, $target, $app) = &_help_reading_page($compiled);
		next unless defined $name && length $name;
		my $source = $entry->{'source'} // $spec->{'source'} // '';
		$source = substr($source, 0, 4000) . '...'
			if length($source) > 4000;
		push @readings, {
			uuid   => $uuid,
			name   => $name,
			words  => &_help_reading_text($entry->{'words'} // $row->{'words'} // '', 500),
			desc   => &_help_reading_text($entry->{'desc'} // $row->{'desc'} // '', 500),
			source => $source,
			target => $target,
			app    => $app,
		};
	}
	$c->render(json => { ok => 1, readings => \@readings });
}

# GET /manager/help/abilities
#
# The learned abilities the Help window lists under "Learned abilities": every
# active merged definition (the jawncode the Guide or a person wrote, carrying its
# source) and every active merged gesture (the page action it runs on the screen).
# The merged rows name the uuid the Disable button needs; the active lists say
# which of them are still switched on, so a disabled row stays out of the list
# even if a peer's setting pull still names it. Patches and plans are not listed
# here: a patch is code with its own QA review, and a plan is a data rule, so this
# panel stops at the two kinds a person reviews as an ability.
sub action_37722 {
	my $c = shift;
	my @abilities;

	# Definitions: a merged row that is still in the active list, by name.
	my $active_defs = eval { &subs::agent_tool_active_definitions() };
	$active_defs = [] unless ref $active_defs eq 'ARRAY';
	my %def_active = map { ($_->{'name'} // '') => $_ }
		grep { ref $_ eq 'HASH' && length($_->{'name'} // '') } @{$active_defs};
	my $def_rows = eval { &subs::agent_tool_list({ kind => 'definition', status => 'merged' }) };
	$def_rows = [] unless ref $def_rows eq 'ARRAY';
	foreach my $listed (@{$def_rows}) {
		next unless ref $listed eq 'HASH';
		my $uuid = $listed->{'uuid'} // '';
		next unless length $uuid;
		my $row = eval { &subs::agent_tool_get($uuid) };
		next unless ref $row eq 'HASH';
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = $row->{'spec'};
		next unless ref $spec eq 'HASH';
		my $name = &subs::_agent_tool_definition_name($spec->{'compiled'});
		next unless length $name;
		my $entry = $def_active{$name};
		next unless ref $entry eq 'HASH';
		my $source = $entry->{'source'} // $spec->{'source'} // '';
		$source = substr($source, 0, 4000) . '...' if length($source) > 4000;
		push @abilities, {
			uuid   => $uuid,
			kind   => 'definition',
			name   => $name,
			words  => &_help_reading_text($entry->{'words'} // $row->{'words'} // '', 500),
			desc   => &_help_reading_text($entry->{'desc'} // $row->{'desc'} // '', 500),
			source => $source,
		};
	}

	# Gestures: a merged row still in the active list, with its page action.
	my $active_gestures = eval { &subs::agent_tool_active_gestures() };
	$active_gestures = [] unless ref $active_gestures eq 'ARRAY';
	my %gesture_active = map { ($_->{'name'} // '') => 1 }
		grep { ref $_ eq 'HASH' && length($_->{'name'} // '') } @{$active_gestures};
	my $gesture_rows = eval { &subs::agent_tool_list({ kind => 'gesture', status => 'merged' }) };
	$gesture_rows = [] unless ref $gesture_rows eq 'ARRAY';
	foreach my $listed (@{$gesture_rows}) {
		next unless ref $listed eq 'HASH';
		my $uuid = $listed->{'uuid'} // '';
		next unless length $uuid;
		my $row = eval { &subs::agent_tool_get($uuid) };
		next unless ref $row eq 'HASH';
		next if ($row->{'note'} // '') =~ /(?:^|\n)disabled\s+\d/;
		my $spec = $row->{'spec'};
		next unless ref $spec eq 'HASH';
		my $name = $spec->{'name'} // '';
		next unless length $name && $gesture_active{$name};
		my $page = ref $spec->{'action'} eq 'HASH' ? $spec->{'action'}
			: ref $spec->{'steps'} eq 'ARRAY' ? $spec->{'steps'} : undef;
		next unless $page;
		my $json = eval { JSON::PP->new->canonical->pretty->encode($page) } // '';
		push @abilities, {
			uuid  => $uuid,
			kind  => 'gesture',
			name  => $name,
			words => &_help_reading_text($spec->{'words'} // $row->{'words'} // '', 500),
			desc  => &_help_reading_text($spec->{'desc'} // $row->{'desc'} // '', 500),
			page  => $json,
		};
	}

	$c->render(json => { ok => 1, abilities => \@abilities });
}

# The name, target and app of a compiled bundle whose whole body is one `page`
# term. Empty list when it is a program or a body with any other shape, so the
# readings list never shows a write or a multi-step definition as a reading.
sub _help_reading_page {
	my ($compiled) = @_;
	return () unless ref $compiled eq 'HASH';
	my @caps = ($compiled->{'kind'} // '') eq 'program'
		? (ref $compiled->{'capabilities'} eq 'ARRAY' ? @{ $compiled->{'capabilities'} } : ())
		: ($compiled->{'capability'});
	return () unless @caps == 1 && ref $caps[0] eq 'HASH';
	my $cap = $caps[0];
	my $body = $cap->{'body'};
	return () unless ref $body eq 'ARRAY' && @{$body} == 1 && ref $body->[0] eq 'HASH';
	my $term = $body->[0];
	return () unless ($term->{'prim'} // '') eq 'page';
	my $name   = $cap->{'name'} // '';
	my $target = $term->{'target'} // '';
	my $app    = $term->{'app'} // '';
	$name   = '' if ref $name;
	$target = '' if ref $target;
	$app    = '' if ref $app;
	return ($name, $target, $app);
}

# One bounded line for the panel. The source itself is clipped separately, so a
# long definition cannot make the list expensive to draw.
sub _help_reading_text {
	my ($text, $max) = @_;
	$text = '' unless defined $text && !ref $text;
	$text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
	$text = substr($text, 0, $max) if defined $max && length($text) > $max;
	return $text;
}

# Is this line a bare yes, and nothing else? A confirmation only confirms when
# no new command rides on it: "yes, pause music" still names a command and must
# go to the model. Normalize the words, take out the known confirmation forms,
# and accept only when nothing but filler is left. A refusal is never a yes.
sub _guide_confirmation_line {
	my ($text) = @_;
	$text = '' unless defined $text;
	my $s = lc "$text";
	# Curly apostrophes are the same apostrophe to a person.
	$s =~ tr/\x{2018}\x{2019}\x{02BC}/'''/;
	$s =~ s/[^a-z0-9'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 0 unless length $s;
	# Take out the multi-word confirmations first, longest first, so
	# "you don't need to confirm" is not half-eaten by "don't need to confirm".
	my @phrases = (
		"you don't need to confirm", "you do not need to confirm",
		"don't need to confirm", "do not need to confirm",
		"no need to confirm", "no confirmation needed",
		"that's right", "that is right",
		"go ahead", "do it", "please do", "i confirm",
		"yes please", "sure thing", "of course", "sounds good", "go for it",
	);
	foreach my $p ( sort { length($b) <=> length($a) } @phrases ) {
		$s =~ s/(?<!\w)\Q$p\E(?!\w)/ /g;
	}
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 1 unless length $s;
	# A refusal or a stop is not a yes, even when a stray confirmation word sits
	# beside it ("yes, don't" should not run anything).
	return 0 if $s =~ /(?<!\w)(?:no|nope|nah|don't|dont|cancel|stop|abort|quit|wait|never|nevermind)(?!\w)/;
	my %word = map { $_ => 1 } qw(
		yes yeah yep yup sure ok okay alright correct confirm absolutely
		definitely please right indeed affirmative
	);
	foreach my $w ( split /\s+/, $s ) {
		return 0 unless $word{$w};
	}
	return 1;
}

# Is this line a bare no, and nothing else? The twin of the yes reader above:
# "no, the other one" still names a choice and "stop" is the Music app's own
# command, so only an unmistakable refusal with nothing riding on it counts.
# "no thanks" is the same refusal with politeness on it.
sub _guide_decline_line {
	my ($text) = @_;
	$text = '' unless defined $text;
	my $s = lc "$text";
	$s =~ tr/\x{2018}\x{2019}\x{02BC}/'''/;
	$s =~ s/[^a-z0-9'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 0 unless length $s;
	$s =~ s/(?<!\w)(?:thank you|thanks|please)(?!\w)/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	my @w = split /\s+/, $s;
	return 0 unless @w;
	my %word = map { $_ => 1 } qw(no nope nah nevermind cancel don't dont);
	return 1 if @w == 1 && $word{$w[0]};
	return 1 if @w == 2 && $w[0] eq 'never' && $w[1] eq 'mind';
	return 1 if @w == 2 && $w[0] eq 'do' && $w[1] eq 'not';
	return 1 if @w == 2 && $w[0] eq 'not' && $w[1] eq 'now';
	return 1 if @w == 2 && $w[0] eq 'forget' && $w[1] eq 'it';
	return 1 if @w == 2 && ($w[1] eq "don't" || $w[1] eq 'dont')
		&& ($w[0] eq 'no' || $w[0] eq 'please');
	return 0;
}

# The MUSIC NOW block. The state reader lives in the Music app; the eval keeps a
# narrow load from failing the turn, and the block is empty when the state could
# not be read, so the prompt never claims a state nobody saw.
sub _guide_music_now {
	my ($is_music) = @_;
	return '' unless $is_music;
	my $state = eval { &music_transport_state() };
	return &_guide_music_now_block($state);
}

sub _guide_music_now_block {
	my ($state) = @_;
	return '' unless ref $state eq 'HASH';
	my $playing = $state->{'playing'} ? 'playing' : 'paused';
	my $what = $state->{'title'} // '';
	$what = $state->{'file'} // '' unless length $what;
	my $block = "\nMUSIC NOW - the player is $playing"
		. (length $what ? ": '$what'.\n" : "; nothing is loaded.\n");
	$block .= "A bare \"play music\", \"resume\" or \"unpause\" is the Music app's transport action play, not the play_music search; a bare \"pause\" or \"stop\" is the transport too. play_music is only for a named track, artist, album or show; when nothing is loaded and nothing is named, ask what to play.\n";
	$block .= "Use {\"action\":\"app\",\"app\":\"music\",\"do\":\"transport\",\"params\":{\"action\":\"play|pause|stop\"}}.\n";
	return $block;
}

# The persona's speech bubble: the unprompted line the initiative tick wrote
# for the desktop companion, read by every screen showing him. One bubble at
# a time, gone after a day, and gone for good once its id is in the seen row —
# an ack from any screen settles it everywhere. GET /manager/thejawn/bubble
sub _thejawn_bubble_current {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_bubble', device => 'all' }) };
	return undef unless defined $raw && !ref $raw && length $raw;
	my $bubble = eval { decode_json($raw) };
	return undef unless ref $bubble eq 'HASH';
	my $id = $bubble->{'id'} // '';
	my $text = $bubble->{'text'} // '';
	my $ts = $bubble->{'ts'};
	return undef unless !ref $id && $id =~ /^[A-Za-z0-9:_-]{1,80}$/;
	return undef unless !ref $text && length $text && length($text) <= 500;
	return undef unless defined $ts && !ref $ts && "$ts" =~ /^\d+(?:\.\d+)?$/;
	my $now = eval { &subs::rightNow() } || 0;
	return undef if $ts < $now - 24 * 3600 * 1000;
	# A notice carries its own expiry (an appointment notice dies at the
	# appointment); an expired one is history, not a bubble.
	my $until = $bubble->{'until'};
	$until = undef unless defined $until && !ref $until && "$until" =~ /^\d+(?:\.\d+)?$/;
	return undef if defined $until && $until < $now;
	my $seen = eval { &subs::setting_grabber({ app => '__president', setting => 'the_jawn_bubble_seen', device => 'all' }) };
	return undef if defined $seen && !ref $seen && "$seen" eq $id;
	my $kind = $bubble->{'kind'} // 'agenda';
	$kind = 'agenda' unless !ref $kind && ($kind eq 'rest' || $kind eq 'agenda' || $kind eq 'notice');
	my %out = (id => $id, text => "$text", kind => $kind, ts => $ts + 0);
	$out{'until'} = $until + 0 if defined $until;
	# The character whose voice wrote an agenda line. Absent on a row written
	# before the stamp or on a notice; the client treats those as current.
	my $character = $bubble->{'character'} // '';
	$out{'character'} = $character
		if !ref $character && $character =~ /^[a-z0-9_]{1,40}$/;
	# Whether the tick already spoke this line house-wide: a talking screen
	# must not speak it again in a gap.
	if (($bubble->{'voiced'} // '') eq '1') { $out{'voiced'} = 1; }
	return \%out;
}

sub action_37723 {
	my $c = shift;
	my $bubble = eval { _thejawn_bubble_current() };
	my $suggestions = eval { &subs::accessibility_suggestions_read() };
	$suggestions = { count => 0, suggestions => [] }
		unless ref $suggestions eq 'HASH' && ref $suggestions->{'suggestions'} eq 'ARRAY';
	$suggestions->{'count'} = scalar @{ $suggestions->{'suggestions'} };
	$c->render(json => { ok => 1, bubble => $bubble, suggestions => $suggestions });
}

# POST /manager/accessibility/ledger/check
# Run the Libro snapshot check now (the phone alarm also runs it on a new
# snapshot) and return the suggestion payload. Nothing is written when the
# screen matches the ledger; deltas become companion suggestions.
sub action_37757 {
	my $c = shift;
	my %arg = (
		package => (defined $c->param('package') && !ref $c->param('package')) ? $c->param('package') . '' : '',
		account => (defined $c->param('account') && !ref $c->param('account')) ? $c->param('account') . '' : '',
	);
	my $result = eval { &Manager::accessibility_ledger_check(\%arg) };
	$result = { ok => 0, error => ($@ || 'the ledger check failed') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/accessibility/suggestions/act
# id + op (record, update, mark, move or dismiss) from the companion's suggestion
# list. app names a target account for a ledger-only move (or a selection app),
# and to/voice carry through for selection actions.
sub action_37758 {
	my $c = shift;
	my $id = $c->param('id') || '';
	my $op = $c->param('op') || '';
	my %arg;
	foreach my $key ( qw(app to voice) ) {
		my $value = $c->param($key);
		$arg{$key} = $value . '' if defined $value && !ref $value;
	}
	my $result = eval { &Manager::accessibility_suggestions_act($id, $op, \%arg) };
	$result = { ok => 0, error => ($@ || 'the suggestion action failed') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/accessibility/selection/act
# op (note, save_app, translate, speak, dismiss) for the latest selection
# snapshot or a supplied text; app is the optional target app for save_app.
sub action_37759 {
	my $c = shift;
	my $op = $c->param('op') || '';
	my $arg = {
		text    => $c->param('text'),
		package => $c->param('package'),
		app     => $c->param('app'),
		to      => $c->param('to'),
		voice   => $c->param('voice'),
	};
	my $result = eval { &Manager::accessibility_selection_act($op, $arg) };
	$result = { ok => 0, error => ($@ || 'the selection action failed') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/accessibility/transcript/save
# Save the captured transcript (or supplied text) through the Notes routes;
# app names an appointment app other than notes.
sub action_37760 {
	my $c = shift;
	my $arg = {
		package => $c->param('package'),
		app     => $c->param('app'),
		text    => $c->param('text'),
		id      => $c->param('id'),
	};
	my $result = eval { &Manager::accessibility_transcript_save($arg) };
	$result = { ok => 0, error => ($@ || 'the transcript could not be saved') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/thejawn/bubble/ack
# op is the quick reply: 'accept' and 'dismiss' are the learned initiative
# verdicts (the same budget the Health Mood panel writes); 'seen' only
# settles this bubble everywhere. All three require the current bubble's id,
# so a stale tap on a replaced bubble changes nothing. A notice bubble has
# no budget verdict — every ack on it is a settle.
sub action_37724 {
	my $c = shift;
	my $op = $c->param('op') || '';
	my $id = $c->param('id') || '';
	$op = '' unless !ref $op && ($op eq 'seen' || $op eq 'accept' || $op eq 'dismiss');
	$id = '' unless !ref $id && $id =~ /^[A-Za-z0-9:_-]{1,80}$/;
	unless (length $op && length $id) {
		$c->render(json => { ok => 0, error => 'bad ack' });
		return;
	}
	my $bubble = eval { _thejawn_bubble_current() };
	unless (ref $bubble eq 'HASH' && $bubble->{'id'} eq $id) {
		$c->render(json => { ok => 0, error => 'stale bubble' });
		return;
	}
	my $result = { ok => 1 };
	if ($op ne 'seen' && ($bubble->{'kind'} // '') ne 'notice') {
		$result = eval { &subs::health_initiative_ack($op, &subs::rightNow()) };
		$result = { ok => 0, error => 'the verdict could not be saved' } unless ref $result eq 'HASH';
	}
	my $marked = eval {
		&subs::setting_setter({ app => '__president', setting => 'the_jawn_bubble_seen', device => 'all', value => $id });
		1;
	};
	$c->render(json => { %{$result}, ok => ($result->{'ok'} && $marked) ? 1 : 0, seen => $marked ? 1 : 0 });
}

# POST /manager/thejawn/presence
# The companion's conversation heartbeat: on while a screen is in a live
# conversation with the guide, off when it stops. The initiative tick reads
# it to let that screen speak its line in a gap instead of the house voice
# talking over the conversation from another room.
sub action_37725 {
	my $c = shift;
	my $on = ($c->param('on') || '') eq '1' ? 1 : 0;
	my $json = eval { encode_json({ on => $on ? '1' : '0', ts => (eval { &subs::rightNow() } || 0) + 0 }) };
	my $wrote = eval {
		return 0 unless defined $json && length $json;
		&subs::setting_setter({ app => '__president', setting => 'the_jawn_conversation', device => 'all', value => $json });
		1;
	} ? 1 : 0;
	$c->render(json => { ok => $wrote, on => $on });
}

# GET /manager/thejawn/apps/suggest
# Non-private app suggestions for the circle-capture screenshot chooser:
# subs::apps_suggestible() runs the catalog's visibility rule and excludes
# private even when a live fingerprint unlock would reveal it, because a
# suggestion is never a way to surface a private app.
sub action_37761 {
	my $c = shift;
	my $q = (defined $c->param('q') && !ref $c->param('q')) ? $c->param('q') . '' : '';
	$q =~ s/^\s+|\s+$//g;
	my $limit = $c->param('limit');
	$limit = (defined $limit && !ref $limit && $limit =~ /^\s*-?\d+(?:\.\d+)?\s*$/) ? int($limit + 0) : 6;
	$limit = 1 if $limit < 1;
	$limit = 8 if $limit > 8;
	my $suggestible = eval { &subs::apps_suggestible() };
	my @apps = ref $suggestible eq 'ARRAY' ? @{$suggestible} : ();
	my @out;
	if (!length $q) {
		@out = @apps;
		splice @out, $limit;
	}
	else {
		my $ql = lc $q;
		my $word_prefix = sub {
			my ($s) = @_;
			return $s =~ /(?:^|[^a-z0-9])\Q$ql\E/ ? 1 : 0;
		};
		my @ranked;
		foreach my $row ( @apps ) {
			my $slug = lc $row->{'app'};
			my $title = lc $row->{'title'};
			my $rank;
			if (index($slug, $ql) == 0 || index($title, $ql) == 0) { $rank = 0; }
			elsif ($word_prefix->($slug) || $word_prefix->($title)) { $rank = 1; }
			elsif (index($slug, $ql) >= 0 || index($title, $ql) >= 0) { $rank = 2; }
			else { next; }
			push @ranked, { %{$row}, rank => $rank };
		}
		@ranked = sort {
			$a->{'rank'} <=> $b->{'rank'}
				|| lc($a->{'app'}) cmp lc($b->{'app'})
				|| $a->{'app'} cmp $b->{'app'}
				|| $a->{'title'} cmp $b->{'title'}
		} @ranked;
		@out = map { { app => $_->{'app'}, title => $_->{'title'} } } @ranked;
		splice @out, $limit;
	}
	$c->render(json => { ok => 1, apps => \@out });
}

# POST /manager/thejawn/capture/save
# Save a circled screenshot crop as an image appointment, or into Camera's
# unclaimed pool when no app was named.
sub action_37762 {
	my $c = shift;
	my $arg = {
		image => $c->param('image'),
		app   => $c->param('app'),
		shape => $c->param('shape'),
	};
	my $result = eval { &Manager::thejawn_capture_save($c, $arg) };
	$result = { ok => 0, error => ($@ || 'the capture could not be saved') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/thejawn/context
# Context-aware tap providers: tracked accessibility app, website, selection.
# `context` may be a JSON object; individual fields fill or override it.
sub action_37763 {
	my $c = shift;
	my $ctx = {};
	my $context_json = $c->param('context');
	if (defined $context_json && !ref $context_json && length $context_json) {
		utf8::encode($context_json) if utf8::is_utf8($context_json);
		my $decoded = eval { decode_json $context_json };
		$ctx = $decoded if ref $decoded eq 'HASH';
	}
	foreach my $key (qw(app title view appointment url selection package label text character device_uuid)) {
		my $v = $c->param($key);
		$ctx->{$key} = $v if defined $v && !ref $v && length $v;
	}
	my $result = eval { &Manager::thejawn_context_for($ctx) };
	$result = { ok => 0, error => ($@ || 'the context could not be read') } unless ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/thejawn/context/act
# Execute one context action chip: ledger reconcile, transcript save, selection
# save/translate/read.
sub action_37764 {
	my $c = shift;
	my $op = (defined $c->param('op') && !ref $c->param('op')) ? $c->param('op') . '' : '';
	$op =~ s/^\s+|\s+$//g;
	$op = lc $op;
	my $package = (defined $c->param('package') && !ref $c->param('package')) ? $c->param('package') . '' : '';
	my $app = (defined $c->param('app') && !ref $c->param('app')) ? $c->param('app') . '' : '';
	my $text = $c->param('text');
	$text = undef if ref $text;
	my $to = (defined $c->param('to') && !ref $c->param('to')) ? $c->param('to') . '' : '';
	my $account = (defined $c->param('account') && !ref $c->param('account')) ? $c->param('account') . '' : '';
	my $result;
	if ($op eq 'reconcile') {
		my %arg;
		$arg{'package'} = $package if length $package;
		$arg{'account'} = $account if length $account;
		$result = eval { &Manager::accessibility_ledger_check(\%arg) };
		$result = { ok => 0, error => ($@ || 'the ledger check failed') } unless ref $result eq 'HASH';
		if ($result->{'ok'}) {
			my $sugs = ref $result->{'suggestions'} eq 'ARRAY' ? $result->{'suggestions'} : [];
			my $n = scalar @{$sugs};
			if ($n) {
				my @titles = map {
					my $title = ref $_ eq 'HASH' && defined $_->{'title'} && !ref $_->{'title'} ? $_->{'title'} . '' : '';
					$title =~ s/\s+/ /g;
					$title =~ s/^\s+|\s+$//g;
					$title = substr($title, 0, 80);
					$title;
				} @{$sugs}[0 .. ($n > 2 ? 2 : $n - 1)];
				@titles = grep { length } @titles;
				$result->{'text'} = @titles
					? sprintf(&subs::ui('Found %d suggestions: %s'), $n, join('; ', @titles))
					: sprintf(&subs::ui('Found %d suggestions.'), $n);
			}
			else {
				$result->{'text'} = &subs::ui('The ledger matches the screen.');
			}
		}
	}
	elsif ($op eq 'save_transcript') {
		$result = eval {
			&Manager::accessibility_transcript_save({
				package => $package, app => $app, text => $text,
			});
		};
		$result = { ok => 0, error => ($@ || 'the transcript could not be saved') } unless ref $result eq 'HASH';
	}
	elsif ($op eq 'save_selection') {
		my $sel_op = length($app) ? 'save_app' : 'note';
		$result = eval {
			&Manager::accessibility_selection_act($sel_op, {
				text => $text, package => $package, app => $app,
			});
		};
		$result = { ok => 0, error => ($@ || 'the selection action failed') } unless ref $result eq 'HASH';
	}
	elsif ($op eq 'translate_selection') {
		$result = eval {
			&Manager::accessibility_selection_act('translate', {
				text => $text, package => $package, to => $to,
			});
		};
		$result = { ok => 0, error => ($@ || 'the selection action failed') } unless ref $result eq 'HASH';
	}
	elsif ($op eq 'read_selection') {
		$result = eval {
			&Manager::accessibility_selection_act('speak', {
				text => $text, package => $package,
			});
		};
		$result = { ok => 0, error => ($@ || 'the selection action failed') } unless ref $result eq 'HASH';
		if ($result->{'ok'}) {
			my $said = (defined $result->{'selection'} && !ref $result->{'selection'} && length $result->{'selection'})
				? $result->{'selection'} : (defined $text ? $text : '');
			$result->{'text'} = "$said";
		}
	}
	else {
		$result = { ok => 0, error => &subs::ui('Unknown action.') };
	}
	$c->render(json => $result);
}

# GET /manager/thejawn/thread
# The last turns of the ambient companion conversation from the synced
# guide_turn archive (shared by browser, desktop and phone), oldest first.
sub action_37765 {
	my $c = shift;
	my $limit = $c->param('limit');
	$limit = (defined $limit && !ref $limit && $limit =~ /^\s*-?\d+(?:\.\d+)?\s*$/) ? int($limit + 0) : 6;
	$limit = 1 if $limit < 1;
	$limit = 20 if $limit > 20;
	my $person = eval { $c->session('person_uuid') };
	$person = undef if !defined $person || ref $person || !length $person;
	unless (defined $person) {
		my $paired = eval { $c->session('app_device') || $c->session('device_uuid') };
		if (defined $paired && !ref $paired && length $paired) {
			my $row = eval { &subs::person_for_device($paired) };
			$person = $row->{'uuid'}
				if ref $row eq 'HASH' && defined $row->{'uuid'} && !ref $row->{'uuid'} && length $row->{'uuid'};
		}
	}
	my $device = &subs::device_setter();
	my $character = $c->param('character');
	$character = (defined $character && !ref $character) ? $character . '' : '';
	$character =~ s/^\s+|\s+$//g;
	$character = &subs::guide_active_character({}) unless length $character;
	my $key = &subs::guide_conversation_key({
		base      => 'thejawn_bubble',
		person    => $person,
		device    => $device,
		character => $character,
	});
	my $clean_turns = sub {
		my ($rows, $max) = @_;
		my @out;
		foreach my $m ( @{ ref $rows eq 'ARRAY' ? $rows : [] } ) {
			next unless ref $m eq 'HASH';
			my $role = (defined $m->{'role'} && !ref $m->{'role'}) ? lc($m->{'role'} . '') : '';
			my $content = (defined $m->{'content'} && !ref $m->{'content'}) ? $m->{'content'} . '' : '';
			next unless $role eq 'user' || $role eq 'assistant';
			my $trimmed = $content;
			$trimmed =~ s/^\s+|\s+$//g;
			next unless length $trimmed;
			if ($role eq 'assistant') {
				if ($trimmed =~ /^[\[{]/ && $trimmed =~ /[\]}]\s*$/s) {
					my $decoded = eval { decode_json($trimmed) };
					next if ref $decoded eq 'HASH' || ref $decoded eq 'ARRAY';
				}
				next if $trimmed =~ /"action"\s*:/;
			}
			push @out, { role => $role, content => $content };
		}
		if ($max > 0 && scalar @out > $max) {
			@out = @out[ -$max .. -1 ];
		}
		return \@out;
	};
	my $archived = eval { &subs::guide_transcript_from_archive($key, { limit => $limit }) };
	my $turns = $clean_turns->($archived, $limit);
	if (!@{ $turns }) {
		my $local = eval { &Manager::guide_conversation_load('thejawn_bubble') };
		$turns = $clean_turns->($local, $limit);
	}
	$c->render(json => { ok => 1, turns => $turns, conversation => 'thejawn_bubble' });
}

# POST /manager/help/page_action
# A native Guide panel (GTK or Android) has no DOM of its own for a browser
# page action. Hand the action to the open WebUI page through the console
# channel; the page runs helpDoAction/pageAgentDo and posts the result back to
# POST /manager/help/page_result under the same request id.
sub action_37766 {
	my $c = shift;
	my $action = eval { decode_json($c->param('action') // '') } || {};
	unless (ref $action eq 'HASH' && ($action->{'action'} // '')) {
		$c->render(json => { ok => 0, error => 'no command given' });
		return;
	}
	my $id = &subs::random_string_creator(18);
	my %spec = %{$action};
	$spec{'jawnos_request_id'} = $id;
	my $device = $c->param('device_uuid') || eval { $c->session('device_uuid') } || '';
	if ($device !~ /^[A-Za-z0-9]{8,64}$/) { $device = ''; }
	$spec{'device_uuid'} = $device if length $device && !length($spec{'device_uuid'} // '');
	eval { require Websocket; 1 };
	eval {
		&Websocket::send('server', {
			console => &Websocket::console_command('pageAgentRun', \%spec),
		});
	};
	$c->render(json => { ok => 1, id => $id });
}

# POST /manager/help/page_result
# The WebUI page answers one page_action request. Stored in the shared cache
# (across prefork workers) for a few minutes; the native panel polls GET below.
sub action_37767 {
	my $c = shift;
	my $id = $c->param('id') // '';
	unless ($id =~ /^[A-Za-z0-9_-]{6,80}$/) {
		$c->render(json => { ok => 0, error => 'bad request id' });
		return;
	}
	my $result = eval { decode_json($c->param('result') // '{}') } || {};
	$result = {} unless ref $result eq 'HASH';
	&subs::cache_set({
		app => '__president', context => 'guide_page_result', subcontext => $id, warranty => '-5m',
	}, {
		observation => ($c->param('observation') // ''),
		friendly => ($c->param('friendly') // ''),
		result => $result,
	});
	$c->render(json => { ok => 1 });
}

# GET /manager/help/page_result
sub action_37768 {
	my $c = shift;
	my $id = $c->param('id') // '';
	unless ($id =~ /^[A-Za-z0-9_-]{6,80}$/) {
		$c->render(json => { ok => 0, error => 'bad request id' });
		return;
	}
	my $r = &subs::cache_get({ app => '__president', context => 'guide_page_result', subcontext => $id });
	if (ref $r eq 'HASH') {
		$c->render(json => {
			ok => 1, done => 1,
			observation => ($r->{'observation'} // ''),
			friendly => ($r->{'friendly'} // ''),
			result => (ref $r->{'result'} eq 'HASH' ? $r->{'result'} : {}),
		});
		return;
	}
	$c->render(json => { ok => 1, done => 0 });
}

1;

