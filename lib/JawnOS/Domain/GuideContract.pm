package subs;

# GuideContract - the small, typed surface the Guide's model chooses from.
#
# The Guide grew a hundred verbs and nearly two hundred app actions. Most of
# the model's mistakes are routing mistakes: which action to take, and with
# which slots. This module is the narrow contract that replaces the top-level
# verb list on the typed Guide:
#
#   the six core verbs: answer, ask, search, read, act, plan
#   the six record verbs: create, update, delete, undo, promote, discard
#   the two house verbs: stop, generate
#   the two teaching verbs: alias, unalias
#
# The record, house and teaching verbs are top-level verbs, not act + do,
# because the do namespace already belongs to app actions: notes/delete is a
# real app action, so {"verb":"act","do":"delete"} would shadow it and "delete
# my note" would become an appointment delete. A verb cannot collide with an
# app action.
#
# The executor still accepts every legacy action, so the contract is a new
# front door rather than a rewrite. A contract object normalizes to the legacy
# action the executor already runs, and an old action passes through untouched.
#
# The candidate resolver is the other half: it asks the help/app-action index,
# the lexical scope, the learned router and (for a record-shaped question) the
# record-memory index for the few apps worth offering. The prompt gets those
# candidates and their app-action lines, not the whole catalogue.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;

our @GUIDE_CONTRACT_VERBS = qw(answer ask search read act plan create update delete undo promote discard stop generate alias unalias);
our $GUIDE_CONTRACT_CANDIDATE_MAX = 6;
our $GUIDE_CONTRACT_CACHE_MAX = 32;
# The evidence row's path. Every reader that builds a prompt, a lesson, an audit
# metric or a replay corpus skips this path; it is written for measurement only
# and is never the answer the person saw.
our $GUIDE_SEMANTIC_SHADOW_PATH = 'semantic_shadow';
our $GUIDE_SEMANTIC_SHADOW_SETTING = 'guide_semantic_shadow';

# The candidate sources count in different units: the lexical matcher is a
# word-overlap sum (tens), the semantic index a cosine (0-1), and the learned
# router a similarity sum over recent turns (unbounded). Comparing those in one
# sort compares units, and the lexical app always led even when the semantic
# action was the runnable one. Each source is mapped into this band before it
# shares the list. The ceiling leaves room for the lift below.
our $GUIDE_CONTRACT_SCORE_CEIL = 0.88;
my $GUIDE_CONTRACT_LEX_BASE = 0.30;
my $GUIDE_CONTRACT_LEX_UNIT = 90;      # a bare app-name match (~45) lands at 0.80
my $GUIDE_CONTRACT_LEARNED_UNIT = 4;   # the router's 0.75 floor lands at 0.17
my $GUIDE_CONTRACT_LIFT = 0.01;        # the action sits just above its app
my %GUIDE_CONTRACT_CACHE;
my @GUIDE_CONTRACT_CACHE_ORDER;

my %READ_RECORD_KIND = map { $_ => 1 } qw(appointment note person place measure evaluation);
my %READ_DATA_KEY = map { $_ => 1 } qw(table metric filters group range order limit columns where);
my %READ_RECORD_KEY = map { $_ => 1 } qw(kind app person place from to text aggregate sort limit);

# The legacy record and house verbs each read their own fields. A contract
# object carries only those fields, from the top level or from params, and
# normalizes to {"action" => the same word, ...} so the executor sees the shape
# it knows. stop acts at once and is not staged; generate makes media and is
# not staged either.
my %CONTRACT_VERB_FIELDS = (
	create   => [qw(app title when type duration app_uuid app_label)],
	update   => [qw(app title delay when duration notes)],
	delete   => [qw(app title when which)],
	undo     => [],
	promote  => [],
	discard  => [],
	stop     => [qw(app when title)],
	generate => [qw(kind prompt app)],
	# The controller's alias branch keys on the action name and these two
	# fields; the target is resolved like any other name, so the word keeps the
	# person's own spelling and case.
	alias    => [qw(alias target)],
	unalias  => [qw(alias)],
);

sub guide_contract_verbs {
	return [ @GUIDE_CONTRACT_VERBS ];
}

# The typed Guide, its window associate and the voice now use the contract by
# default (the 33-row voice replay scored it 31/33 against 19/33 for the old
# list, and 29/33 against 17/33 after the voice-only legacy block). The peer
# rail keeps its own list. `__president/guide_contract` may
# force it off (or on) for the whole house; the value is one short word.
sub guide_contract_enabled {
	my ($surface) = @_;
	$surface = '' unless defined $surface && !ref $surface;
	my $v = eval { &setting_grabber({ app => '__president', setting => 'guide_contract' }) };
	if (defined $v && !ref $v && length $v) {
		$v =~ s/^\s+|\s+$//g;
		return 0 if $v =~ /^(?:off|0|no|false|disabled)$/i;
		return 1 if $v =~ /^(?:on|1|yes|true|enabled)$/i;
	}
	return 0 unless $surface eq 'guide' || $surface eq 'associate' || $surface eq 'voice';
	return 1;
}

# The candidate list the prompt and action_apps_for share. A candidate is one
# of:
#   { kind => lexical|action|help|learned|record, app, do, score, why }
# A record candidate also carries uuid, title and when. The list is a hint,
# never an allow-list; the executor still gates what it runs.
sub guide_contract_candidates {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text && !ref $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, candidates => [], confidence => 0 } unless length $text;
	my $memory = exists $opts->{'memory'} ? ($opts->{'memory'} ? 1 : 0) : 1;
	my $limit = int($opts->{'limit'} // $GUIDE_CONTRACT_CANDIDATE_MAX);
	$limit = 1 if $limit < 1;
	$limit = 12 if $limit > 12;
	my $key = $text . "\x1f" . $memory . "\x1f" . $limit . "\x1f" . int(time / 60);
	return $GUIDE_CONTRACT_CACHE{$key} if exists $GUIDE_CONTRACT_CACHE{$key};

	my (@out, %seen);
	my $write_intent = eval { &_guide_write_intent($text) } ? 1 : 0;
	my $push = sub {
		my ($row) = @_;
		return unless ref $row eq 'HASH';
		my $kind = $row->{'kind'} // '';
		my $app = defined $row->{'app'} && !ref $row->{'app'} ? $row->{'app'} : '';
		my $do = defined $row->{'do'} && !ref $row->{'do'} ? $row->{'do'} : '';
		my $uuid = defined $row->{'uuid'} && !ref $row->{'uuid'} ? $row->{'uuid'} : '';
		my $id = join("\x1f", $kind, $app, $do, $uuid);
		return if $seen{$id}++;
		my $why = $row->{'why'} // $kind;
		my $score = 0 + ($row->{'score'} // 0);
		# One band before the sort. `match` is the lexical word-overlap sum;
		# a lexical candidate carrying a semantic why is already a cosine. The
		# learned score is a sum of per-row similarities, so it saturates rather
		# than dividing linearly.
		if ($why eq 'match') {
			$score = $GUIDE_CONTRACT_LEX_BASE + $score / $GUIDE_CONTRACT_LEX_UNIT;
			$score = $GUIDE_CONTRACT_SCORE_CEIL if $score > $GUIDE_CONTRACT_SCORE_CEIL;
		}
		elsif ($kind eq 'learned') {
			$score = 1 - exp(-$score / $GUIDE_CONTRACT_LEARNED_UNIT);
			$score = $GUIDE_CONTRACT_SCORE_CEIL if $score > $GUIDE_CONTRACT_SCORE_CEIL;
		}
		# The action document's own kind is the same read/write signal the
		# semantic scope uses. A write action on a write phrase, or a read action
		# on a read phrase, should lead a bare app topic with the same words.
		my $action_kind = $row->{'action_kind'} // '';
		if (length $do) {
			$score *= 1.25 if $write_intent && $action_kind eq 'write';
			$score *= 1.10 if !$write_intent && $action_kind eq 'read';
		}
		push @out, {
			kind => $kind,
			app => $app,
			do => $do,
			score => $score,
			why => $why,
			(length $action_kind ? (action_kind => $action_kind) : ()),
			(length $uuid ? (uuid => $uuid) : ()),
			(defined $row->{'title'} && !ref $row->{'title'} ? (title => $row->{'title'}) : ()),
			(defined $row->{'when'} && !ref $row->{'when'} ? (when => $row->{'when'}) : ()),
			(defined $row->{'source'} && !ref $row->{'source'} ? (source => $row->{'source'}) : ()),
			(defined $row->{'record_kind'} && !ref $row->{'record_kind'} ? (record_kind => $row->{'record_kind'}) : ()),
		};
	};

	# The lexical scope is the cheap, exact match. It is a candidate even when
	# the semantic index would rank something else: the person's own word is
	# evidence.
	my $lex = eval { &voice_funnel_scope($text) };
	if (ref $lex eq 'HASH' && $lex->{'ok'}) {
		$push->({
			kind => 'lexical',
			app => ($lex->{'app'} // ''),
			do => ($lex->{'action'} // ''),
			score => ($lex->{'score'} // ($lex->{'semantic'}{'score'} // 0)),
			why => ($lex->{'why'} // 'lexical'),
		});
	}

	# The help/app-action index. It already carries one document per declared
	# action, with the write/read kind, so the same query can name an app and a
	# do. A missing or stale index is silent.
	# Through the retrieval seam (jawnql slice 11): semantic_index_retrieve
	# wraps semantic_query; pointers carry app, action and action_kind.
	my $sem = eval { &subs::semantic_index_retrieve($text, limit => 8) };
	if (ref $sem eq 'HASH' && $sem->{'ok'} && ref $sem->{'pointers'} eq 'ARRAY') {
		foreach my $row ( @{ $sem->{'pointers'} } ) {
			next unless ref $row eq 'HASH';
			my $app = $row->{'app'} // '';
			my $do = $row->{'action'} // '';
			next unless length $app || length $do;
			$push->({
				kind => (length($do) ? 'action' : 'help'),
				app => $app,
				do => $do,
				action_kind => ($row->{'action_kind'} // ''),
				score => ($row->{'score'} // 0),
				why => (length($do) ? 'semantic-action' : 'semantic-help'),
			});
			last if @out >= 8;
		}
	}

	# The learned router names a verb that worked for similar words. It has no
	# app, but it is strong evidence for an answer/action shape.
	my $fast = eval { &guide_turn_action_fast({ question => $text }) };
	if (ref $fast eq 'HASH' && ($fast->{'action'} // '') ne '') {
		$push->({
			kind => 'learned',
			app => '',
			do => $fast->{'action'},
			score => ($fast->{'score'} // 0),
			why => 'learned',
		});
	}

	# A record-shaped question may be answered by a note or an appointment note
	# even when the app is not the subject. Only ask the record index when the
	# words look like a memory question; the help routing above is enough for a
	# command. The index re-reads the live row, so a hidden or deleted record is
	# never named.
	if ($memory && $text =~ /\b(?:when|last|first|remember|decided?|talked?|said|note|meeting|receipt|bought|paid|where|who)\b/i) {
		my $path = eval { &memory_index_path() };
		if (defined $path && length $path && -f $path) {
			my $mem = eval { &subs::memory_index_retrieve($text, limit => 3) };
			if (ref $mem eq 'HASH' && $mem->{'ok'} && ref $mem->{'pointers'} eq 'ARRAY') {
				foreach my $hit ( @{ $mem->{'pointers'} } ) {
					next unless ref $hit eq 'HASH';
					# The index names a note or an appointment; that source is the kind
					# the prompt should offer, so the model never has to infer it from
					# the question's words (a clinic in an appointment is still an
					# appointment, not a place).
					my $source = ($hit->{'source'} // '');
					$push->({
						kind => 'record',
						app => ($hit->{'app'} // ''),
						do => '',
						uuid => ($hit->{'uuid'} // ''),
						title => ($hit->{'title'} // ''),
						when => ($hit->{'when'} // ''),
						source => $source,
						record_kind => ($source eq 'appointment' ? 'appointment' : 'note'),
						score => ($hit->{'score'} // 0),
						why => 'memory',
					});
					last if @out >= 10;
				}
			}
		}
	}

	my $order = sub {
		($b->{'score'} // 0) <=> ($a->{'score'} // 0)
			|| ($a->{'kind'} // '') cmp ($b->{'kind'} // '')
			|| ($a->{'app'} // '') cmp ($b->{'app'} // '')
			|| ($a->{'do'} // '') cmp ($b->{'do'} // '')
	};
	@out = sort $order @out;

	# The top app and its action are one piece of evidence: the words named the
	# app, and its action is the runnable form. Lift that action just above the
	# bare app hint so the first of a three-line hint is something the executor
	# can run, not just a topic. The bare hint stays below, and this is still an
	# order, never a decision: the executor gates what it runs.
	my $top_app = '';
	foreach my $c (@out) {
		next if ($c->{'kind'} // '') eq 'record';
		next unless length($c->{'app'} // '');
		$top_app = $c->{'app'};
		last;
	}
	if (length $top_app) {
		my $top_score = 0;
		foreach my $c (@out) {
			next if ($c->{'kind'} // '') eq 'record';
			next unless ($c->{'app'} // '') eq $top_app;
			$top_score = 0 + ($c->{'score'} // 0);
			last;
		}
		my ($lift, $lift_score);
		foreach my $c (@out) {
			next unless ($c->{'kind'} // '') eq 'action';
			next unless ($c->{'app'} // '') eq $top_app;
			next unless length($c->{'do'} // '');
			if (!defined $lift_score || ($c->{'score'} // 0) > $lift_score) {
				$lift = $c;
				$lift_score = 0 + ($c->{'score'} // 0);
			}
		}
		if ($lift && $lift_score < $top_score) {
			$lift->{'score'} = $top_score + $GUIDE_CONTRACT_LIFT;
			@out = sort $order @out;
		}
	}

	@out = @out[0 .. $limit - 1] if @out > $limit;
	my $confidence = 0;
	if (@out) {
		# The lifted action is not a second opinion about its own app, so the
		# margin compares the best score of each subject (one per app, and one
		# per app-less kind), not the presentation order inside a subject.
		my (@subject, %seen_subject);
		foreach my $c (@out) {
			my $subject = length($c->{'app'} // '')
				? 'app:' . $c->{'app'}
				: 'kind:' . ($c->{'kind'} // '');
			next if $seen_subject{$subject}++;
			push @subject, 0 + ($c->{'score'} // 0);
		}
		my $top = $subject[0] // 0;
		my $second = $subject[1] // 0;
		$confidence = $top > 0 ? (($top - $second) / $top) : 0;
	}
	my $result = {
		ok => @out ? 1 : 0,
		candidates => \@out,
		confidence => 0 + sprintf('%.3f', $confidence),
	};
	$GUIDE_CONTRACT_CACHE{$key} = $result;
	push @GUIDE_CONTRACT_CACHE_ORDER, $key;
	while (@GUIDE_CONTRACT_CACHE_ORDER > $GUIDE_CONTRACT_CACHE_MAX) {
		my $old = shift @GUIDE_CONTRACT_CACHE_ORDER;
		delete $GUIDE_CONTRACT_CACHE{$old};
	}
	return $result;
}

# The top contract candidate that is a runnable read: an action document with an
# app and a do, a catalogue entry whose kind is read, and no required slot. This
# is the selector the shadow and the replay measure share; it never executes
# anything. A write-shaped question is not a read shape, so it returns nothing.
sub guide_semantic_shadow_candidate {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text && !ref $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, skipped => 'empty' } unless length $text;
	return { ok => 0, skipped => 'write_intent' } if eval { &_guide_write_intent($text) };
	return { ok => 0, skipped => 'no_catalogue' } unless defined &help::app_action_find;
	my $route = eval { &guide_contract_candidates($text, { memory => 0, limit => 3 }) };
	return { ok => 0, skipped => 'no_candidates' } unless ref $route eq 'HASH' && $route->{'ok'};
	foreach my $c ( @{ $route->{'candidates'} || [] } ) {
		next unless ref $c eq 'HASH';
		next unless ($c->{'kind'} // '') eq 'action';
		my $app = defined $c->{'app'} && !ref $c->{'app'} ? "$c->{'app'}" : '';
		my $do = defined $c->{'do'} && !ref $c->{'do'} ? "$c->{'do'}" : '';
		next unless length $app && length $do;
		# A write action is never a shadow, even when the semantic row called it
		# read; the catalogue is the executor's own vocabulary and wins.
		next if ($c->{'action_kind'} // '') eq 'write';
		my $entry = eval { &help::app_action_find(&subs::unformat_name($app), lc $do) };
		$entry = eval { &help::app_action_find($app, lc $do) } unless ref $entry eq 'HASH';
		next unless ref $entry eq 'HASH';
		next unless ($entry->{'kind'} // 'read') eq 'read';
		next if ref $entry->{'required'} eq 'HASH' && keys %{ $entry->{'required'} };
		return {
			ok => 1, app => $entry->{'app'}, do => $entry->{'do'},
			score => 0 + ($c->{'score'} // 0), entry => $entry,
		};
	}
	return { ok => 0, skipped => 'no_read_action' };
}

# The evidence-only read shadow. It runs after (or alongside) a Guide or voice
# turn, never changes the reply, and never runs a write: the candidate must be a
# read action with no required slot, the app must be visible here, and the
# executor is called without a confirmation or a resume. The would-be answer and
# the latency land in a separate guide_turn row whose path is semantic_shadow;
# every prompt/lesson/audit reader skips that path. Any failure is a silent miss.
#
# The semantic query behind the candidate may embed the question when the index
# has a model backend; that is retrieval, never a generative model call.
sub guide_semantic_shadow {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $surface = lc($opts->{'surface'} // '');
	return { ok => 0, skipped => 'surface' } unless $surface eq 'guide' || $surface eq 'voice';
	my $gate = eval { &setting_grabber({ app => '__president', setting => $GUIDE_SEMANTIC_SHADOW_SETTING }) };
	return { ok => 0, skipped => 'off' }
		if defined $gate && !ref $gate && $gate =~ /^(?:off|0|no|false|disabled)$/i;
	my $cand = &guide_semantic_shadow_candidate($text, { memory => 0 });
	return $cand unless $cand->{'ok'};
	my $entry = $cand->{'entry'};
	my $c = $opts->{'controller'};
	return { ok => 0, skipped => 'no_controller' } unless $c;
	return { ok => 0, skipped => 'no_executor' } unless defined &Manager::app_action_execute;
	my $device = $opts->{'device'};
	$device = eval { &Manager::media_unlock_device($c) } unless defined $device && length $device;
	$device = '' unless defined $device && !ref $device;
	# The app's padlock, privacy rule and lockdown are the same gate the executor
	# applies; asking here keeps a locked app out before any route is built.
	$device = eval { &Manager::media_unlock_device($c) } if !length $device;
	return { ok => 0, skipped => 'locked' }
		unless eval { &Manager::help_app_visible($entry->{'app'}, $device) };
	if (ref $entry->{'applies'} eq 'ARRAY' && @{ $entry->{'applies'} }) {
		my $here = eval { &subs::device_setter() } || '';
		return { ok => 0, skipped => 'not_applicable' }
			unless eval { &subs::target_device_applies($here, $entry->{'applies'}) };
	}
	my $started = &subs::rightNow();
	# No resume, no confirmation, no scope: the action has already been proved a
	# read with no required slot, and a read runs without either.
	my $r = eval { &Manager::app_action_execute($c, {
		action => 'app', app => $entry->{'app'}, do => $entry->{'do'}, params => {},
	}, {}) };
	my $latency = &subs::rightNow() - $started;
	my $success = 0;
	my $answer = '';
	my $error = '';
	if (ref $r eq 'HASH') {
		$success = 1 if $r->{'ok'} && !$r->{'confirm'} && !defined $r->{'staged'};
		$answer = defined $r->{'speech'} && !ref $r->{'speech'} ? "$r->{'speech'}" : '';
		$error = $r->{'error'} if defined $r->{'error'} && !ref $r->{'error'};
		$error = 'the shadow action tried to stage' if !$success && !length $error && ($r->{'confirm'} || defined $r->{'staged'});
	}
	else {
		$error = 'the shadow action did not return a result';
	}
	$error = "$r" if !ref $r && defined $r && length $r && !length $error;
	$error =~ s/\s+/ /g if length $error;
	# A separate row, inserted directly: the real turn's row keeps what the person
	# saw, and guide_turn_open's memory note and announce hooks never see this one.
	my $args = eval { &encode_json({
		app => $entry->{'app'}, do => $entry->{'do'},
		shadow => 'semantic', score => 0 + ($cand->{'score'} // 0),
		success => $success,
	}) };
	eval {
		&db_insert('guide_turn', {
			timestamp => &subs::rightNow(),
			device => $device,
			person => $opts->{'person'},
			conversation => $opts->{'conversation'},
			surface => ($surface eq 'voice' ? 'voice' : 'act'),
			path => $GUIDE_SEMANTIC_SHADOW_PATH,
			question => $text,
			answer => $answer,
			action => 'app',
			action_args => $args,
			action_ok => ($success ? 1 : 0),
			action_app => $entry->{'app'},
			latency_ms => $latency,
			error => (length $error ? $error : undef),
		});
	};
	return {
		ok => 1, ran => 1, success => $success,
		app => $entry->{'app'}, do => $entry->{'do'},
		score => 0 + ($cand->{'score'} // 0),
		answer => $answer, latency_ms => $latency,
		(length $error ? (error => $error) : ()),
	};
}

# The app names a turn may offer app actions for. Records are not apps and are
# skipped; a learned verb has no app.
sub guide_contract_candidate_apps {
	my ($candidates, $limit) = @_;
	$candidates = [] unless ref $candidates eq 'ARRAY';
	$limit = 3 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	my (@out, %seen);
	foreach my $c ( @{$candidates} ) {
		next unless ref $c eq 'HASH';
		my $app = $c->{'app'} // '';
		next unless length $app;
		next if ($c->{'kind'} // '') eq 'record';
		next if $seen{$app}++;
		push @out, $app;
		last if @out >= $limit;
	}
	return \@out;
}

# Turn a contract object into the legacy action the executor already runs. An
# object with no `verb` is returned untouched, so an old action keeps working.
sub guide_contract_normalize {
	my ($action) = @_;
	return $action unless ref $action eq 'HASH';
	my $verb = lc($action->{'verb'} // '');
	return $action unless length $verb;
	$verb =~ s/[^a-z_]+//g;
	my $text = (defined $action->{'text'} && !ref $action->{'text'}) ? $action->{'text'} : '';
	my $app = (defined $action->{'app'} && !ref $action->{'app'}) ? $action->{'app'} : '';
	my $do = (defined $action->{'do'} && !ref $action->{'do'}) ? lc($action->{'do'}) : '';
	my $params = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};

	if ($verb eq 'answer' || $verb eq 'done') {
		return { action => $verb eq 'done' ? 'done' : 'say', text => $text };
	}
	if ($verb eq 'ask') {
		return { action => 'ask', text => $text };
	}
	if ($verb eq 'search') {
		my $query = defined $action->{'query'} && !ref $action->{'query'} ? $action->{'query'} : $text;
		return { action => 'find', query => $query };
	}
	if ($verb eq 'act') {
		# The general shapes are not app actions, so they are allowed even when
		# the APP ACTIONS block does not list them: a window, named media, the
		# transport and a reminder are the house's own verbs. A reminder is the
		# purpose-built `remind` action, not a clock timer, alarm or repeat, and
		# it needs no app. Its `when` stays the person's words; the executor
		# resolves them, never the model's epoch.
		if ($do eq 'remind') {
			my $remind_text = (defined $action->{'text'} && !ref $action->{'text'}) ? "$action->{'text'}" : '';
			$remind_text = "$params->{'text'}"
				if !length $remind_text && defined $params->{'text'} && !ref $params->{'text'};
			$remind_text = $text unless length $remind_text;
			my $when = (defined $action->{'when'} && !ref $action->{'when'}) ? "$action->{'when'}" : '';
			$when = "$params->{'when'}"
				if !length $when && defined $params->{'when'} && !ref $params->{'when'};
			# One missing value asks for that one value; for a reminder the
			# time is the value the executor cannot resolve on its own.
			return { action => 'ask', text => 'When should I remind you?' }
				unless length $when;
			my %remind = (action => 'remind', text => $remind_text, when => $when);
			my $remind_app = (defined $action->{'app'} && !ref $action->{'app'} && length $action->{'app'})
				? "$action->{'app'}"
				: (defined $params->{'app'} && !ref $params->{'app'} && length $params->{'app'})
					? "$params->{'app'}" : '';
			$remind{'app'} = $remind_app if length $remind_app;
			foreach my $k (qw(silent kind machines chime speak until)) {
				my $v = exists $action->{$k} ? $action->{$k} : $params->{$k};
				$remind{$k} = $v if defined $v && !ref $v;
			}
			return \%remind;
		}
		if ($do eq 'open_url' || $do eq 'url') {
			my $url = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(url address link href text)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v;
					$v = "$v";
					$v =~ s/^\s+|\s+$//g;
					if (length $v) { $url = $v; last; }
				}
				last if length $url;
			}
			my $browser = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				my $v = $bag->{'browser'};
				next if !defined $v || ref $v || !length "$v";
				$browser = "$v"; last;
			}
			if (!length $browser && length $app && $app !~ /^(?:default|system|browser|internet|web)$/i) {
				$browser = $app;
			}
			$browser =~ s/^\s+|\s+$//g;
			return { action => 'ask', text => 'Which address should I open?' }
				unless length $url || length $browser;
			my %open = (action => 'open_url');
			$open{'url'} = $url if length $url;
			$open{'browser'} = $browser if length $browser;
			$open{'confirmed'} = $action->{'confirmed'} if defined $action->{'confirmed'};
			return \%open;
		}
		if ($do eq 'screen' || $do eq 'read_screen') {
			my $sub = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(action do op)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$sub = lc "$v"; last;
				}
				last if length $sub;
			}
			$sub = 'read' if !length $sub && $do eq 'read_screen';
			$sub =~ s/^\s+|\s+$//g;
			$sub =~ s/[-\s]+/_/g;
			return { action => 'ask', text => 'What should I do on the screen?' }
				unless length $sub;
			if ($sub =~ /^(?:read|context|look|read_screen)$/) {
				my %read = (action => 'screen_context');
				my $package = (defined $action->{'package'} && !ref $action->{'package'}) ? "$action->{'package'}"
					: (defined $params->{'package'} && !ref $params->{'package'}) ? "$params->{'package'}" : '';
				$package =~ s/^\s+|\s+$//g;
				$read{'package'} = $package if length $package;
				return \%read;
			}
			my $direction = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				my $v = $bag->{'direction'};
				next if !defined $v || ref $v || !length "$v";
				$direction = lc "$v"; last;
			}
			$direction =~ s/^\s+|\s+$//g;
			if ($sub =~ /^(?:scroll|down|scroll_down|scroll_up|up)$/) {
				if ($sub eq 'scroll_up' || $sub eq 'up' || $direction =~ /^(?:up|backward|back)$/) { $sub = 'scroll_backward'; }
				else { $sub = 'scroll_forward'; }
			}
			$sub = 'minimize' if $sub =~ /^(?:minimise|minimize_window|hide_window)$/;
			$sub = 'maximize' if $sub =~ /^(?:maximise|maximize_window|max)$/;
			$sub = 'unmaximize' if $sub =~ /^(?:unmaximise|unmaximize_window|demaximize)$/;
			$sub = 'restore' if $sub =~ /^(?:unminimize|restore_window|unhide)$/;
			$sub = 'activate' if $sub =~ /^(?:focus|bring_to_front|raise|front)$/;
			$sub = 'close_window' if $sub =~ /^(?:close|closewindow)$/;
			my %ok = map { $_ => 1 } qw(click set_text scroll_forward scroll_backward back home recents minimize maximize unmaximize restore activate close_window);
			return { action => 'ask', text => 'I do not know that screen action. Say read, scroll down, scroll up, click, type, maximize or minimize a window.' }
				unless $ok{$sub};
			my %screen = (action => 'accessibility_action', do => $sub);
			my $target = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(target resource_id node element id)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$target = "$v"; last;
				}
				last if length $target;
			}
			$target =~ s/^\s+|\s+$//g;
			my $type_text;
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(text value)) {
					my $v = $bag->{$k};
					next unless defined $v && !ref $v;
					$type_text = "$v"; last;
				}
				last if defined $type_text;
			}
			my %window_act = map { $_ => 1 } qw(minimize maximize unmaximize restore activate close_window);
			if ($window_act{$sub} && !length $target && defined $type_text) {
				$target = $type_text;
				$target =~ s/^\s+|\s+$//g;
				undef $type_text;
			}
			return { action => 'ask', text => 'Which screen item should I click?' }
				if $sub eq 'click' && !length $target;
			return { action => 'ask', text => 'What should I type?' }
				if $sub eq 'set_text' && !defined $type_text;
			$screen{'resource_id'} = $target if length $target;
			$screen{'text'} = $type_text if defined $type_text && !$window_act{$sub};
			my $amount;
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(amount percent count steps)) {
					my $v = $bag->{$k};
					next unless defined $v && !ref $v && length "$v";
					$amount = "$v";
					$amount .= '%' if $k eq 'percent' && $amount =~ /^\d{1,3}$/;
					last;
				}
				last if defined $amount;
			}
			if (defined $amount) {
				$amount =~ s/^\s+|\s+$//g;
				$screen{'amount'} = $amount if length $amount && $sub =~ /^scroll_/;
			}
			$screen{'confirmed'} = $action->{'confirmed'} if defined $action->{'confirmed'};
			return \%screen;
		}
		if ($do eq 'browser' || $do eq 'browse') {
			my $sub = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(action op sub)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$sub = lc "$v"; last;
				}
				last if length $sub;
			}
			$sub =~ s/^\s+|\s+$//g;
			$sub =~ s/[-\s]+/_/g;
			return { action => 'ask', text => 'What should I do in the browser?' }
				unless length $sub;
			my %alias = (
				snapshot => 'read', get => 'read', describe => 'read',
				press => 'click', tap => 'click',
				set => 'fill', enter => 'fill',
				navigate => 'open', goto => 'open', go => 'open', visit => 'open', url => 'open',
				query => 'search',
				refresh => 'reload', backward => 'back', raise => 'focus', site_map => 'sitemap',
				wait => 'wait_for',
				list_tabs => 'tabs', show_tabs => 'tabs',
				focus_tab => 'switch_tab', goto_tab => 'switch_tab', activate_tab => 'switch_tab',
				open_tab => 'new_tab', create_tab => 'new_tab',
				find_in_page => 'find', find_text => 'find', find_next => 'find',
				play_media => 'media', media_control => 'media',
				play => 'media', pause => 'media', toggle => 'media',
				mute => 'media', unmute => 'media', fullscreen => 'media',
			);
			my $sub_raw = $sub;
			$sub = $alias{$sub} if defined $alias{$sub};
			return { action => 'ask', text => 'I do not know that browser action. Say read, open, search, click, hover, fill, type, select, key, scroll, back, forward, reload, focus, sitemap, tabs, switch_tab, new_tab, close_tab, wait_for, find, media or download.' }
				unless $sub =~ /^(?:read|open|search|click|hover|fill|type|select|key|scroll|back|forward|reload|focus|sitemap|tabs|switch_tab|new_tab|close_tab|wait_for|find|media|download)$/;
			my %browse = (action => 'browser', do => $sub);
			my $target = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(target key control element id)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$target = "$v"; last;
				}
				last if length $target;
			}
			$target =~ s/^\s+|\s+$//g;
			if ($sub eq 'click' || $sub eq 'hover' || $sub eq 'fill' || $sub eq 'type' || $sub eq 'select') {
				my $asking = $sub eq 'click' ? 'Which browser control should I click?'
					: $sub eq 'hover' ? 'Which browser control should I hover?'
					: $sub eq 'select' ? 'Which browser list should I choose from?'
					: ('Which browser field should I ' . $sub . '?');
				return { action => 'ask', text => $asking }
					unless length $target;
				$browse{'target'} = substr($target, 0, 120);
			}
			if ($sub eq 'fill' || $sub eq 'type') {
				my $text_value;
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(text value)) {
						my $v = $bag->{$k};
						next unless defined $v && !ref $v;
						$text_value = "$v"; last;
					}
					last if defined $text_value;
				}
				return { action => 'ask', text => 'What should I type?' }
					unless defined $text_value && length $text_value;
				$browse{'text'} = substr($text_value, 0, 2000);
			}
			if ($sub eq 'select') {
				my $option;
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(text value option label)) {
						my $v = $bag->{$k};
						next unless defined $v && !ref $v && length "$v";
						$option = "$v"; last;
					}
					last if defined $option;
				}
				return { action => 'ask', text => 'Which option should I choose?' }
					unless defined $option && length $option;
				$browse{'text'} = substr($option, 0, 200);
			}
			if ($sub eq 'key') {
				my $key_name = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(key keyname key_name name)) {
						my $v = $bag->{$k};
						next unless defined $v && !ref $v && length "$v";
						$key_name = "$v"; last;
					}
					last if length $key_name;
				}
				$key_name =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'Which key should I press?' } unless length $key_name;
				$browse{'key'} = lc($key_name);
				my $mods;
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					my $v = $bag->{'mods'} // $bag->{'modifiers'};
					next unless defined $v;
					if (ref $v eq 'ARRAY') {
						$mods = join(' ', grep { defined && !ref } @{$v});
					}
					elsif (!ref $v) {
						$mods = "$v";
					}
					last if defined $mods && length $mods;
				}
				if (defined $mods && length $mods) {
					$mods =~ s/^\s+|\s+$//g;
					$browse{'mods'} = substr($mods, 0, 60) if length $mods;
				}
			}
			if ($sub eq 'sitemap') {
				my $site = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(site domain host website site_url url)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$site = "$v"; last;
					}
					last if length $site;
				}
				$site =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'Which site should I check the sitemap on?' }
					unless length $site;
				my $query = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(query q title words text search)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$query = "$v"; last;
					}
					last if length $query;
				}
				$query =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'What should I find in the sitemap?' }
					unless length $query;
				$browse{'site'} = substr($site, 0, 300);
				$browse{'query'} = substr($query, 0, 300);
				# The episode to choose once the title page opens, and whether
				# to press play there. GuideDevice also reads them from the
				# title words when the model leaves them out.
				foreach my $pair (['season', 'season'], ['series', 'season'],
					['episode', 'episode'], ['ep', 'episode']) {
					my ($from, $to) = @{$pair};
					next if exists $browse{$to};
					foreach my $bag ($action, $params) {
						next unless ref $bag eq 'HASH';
						my $v = $bag->{$from};
						next if !defined $v || ref $v;
						if ("$v" =~ /^\d{1,3}$/) { $browse{$to} = 0 + "$v"; last; }
					}
				}
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					my $v = $bag->{'play'} // $bag->{'autoplay'};
					next unless defined $v;
					if (ref $v eq 'JSON::PP::Boolean') { $browse{'play'} = $v ? 1 : 0; last; }
					next if ref $v;
					$browse{'play'} = ("$v" =~ /^(?:1|true|yes)$/i) ? 1 : 0;
					last;
				}
			}
			if ($sub eq 'open') {
				my $url = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(url address link href)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$url = "$v"; last;
					}
					last if length $url;
				}
				$url =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'Which address should I open?' } unless length $url;
				$browse{'url'} = substr($url, 0, 1800);
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH' && exists $bag->{'new_tab'};
					my $v = $bag->{'new_tab'};
					if (ref $v eq 'JSON::PP::Boolean') {
						$browse{'new_tab'} = $v ? 1 : 0;
						last;
					}
					next if ref $v;
					$browse{'new_tab'} = ($v =~ /^(?:1|true|yes)$/i) ? 1 : 0;
					last;
				}
			}
			if ($sub eq 'search') {
				my $query = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(query q search words text)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$query = "$v"; last;
					}
					last if length $query;
				}
				$query =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'What should I search for?' } unless length $query;
				$browse{'query'} = substr($query, 0, 300);
			}
			if ($sub eq 'scroll') {
				my $direction = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					my $v = $bag->{'direction'};
					next if !defined $v || ref $v || !length "$v";
					$direction = lc "$v"; last;
				}
				$direction =~ s/^\s+|\s+$//g;
				$direction = 'up' if $direction =~ /^(?:up|backward|back)$/;
				$direction = 'down' unless $direction eq 'up';
				my $amount;
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					my $v = $bag->{'amount'};
					next unless defined $v && !ref $v && "$v" =~ /^\d+$/;
					$amount = int($v); last;
				}
				$browse{'direction'} = $direction;
				$browse{'amount'} = $amount if defined $amount;
			}
			if ($sub eq 'switch_tab' || $sub eq 'close_tab') {
				my $target = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(target tab index title id)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$target = "$v"; last;
					}
					last if length $target;
				}
				$target =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'Which tab should I switch to?' }
					if $sub eq 'switch_tab' && !length $target;
				$browse{'target'} = substr($target, 0, 120) if length $target;
			}
			if ($sub eq 'new_tab') {
				my $url = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(url address link href)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$url = "$v"; last;
					}
					last if length $url;
				}
				$url =~ s/^\s+|\s+$//g;
				$browse{'url'} = substr($url, 0, 1800) if length $url;
			}
			if ($sub eq 'wait_for') {
				my %want_fields = (
					text_contains => [qw(text_contains text query contains)],
					url_contains => [qw(url_contains url)],
					title_contains => [qw(title_contains title)],
					label => [qw(label target control)],
				);
				my $got_want = 0;
				foreach my $name (sort keys %want_fields) {
					foreach my $bag ($action, $params) {
						next unless ref $bag eq 'HASH';
						foreach my $k (@{ $want_fields{$name} }) {
							my $v = $bag->{$k};
							next if !defined $v || ref $v || !length "$v";
							$browse{$name} = substr("$v", 0, $name eq 'label' ? 120 : 300);
							$got_want = 1;
							last;
						}
						last if $got_want && exists $browse{$name};
					}
				}
				return { action => 'ask', text => 'What should I wait for on the page?' }
					unless $got_want;
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					my $v = $bag->{'timeout'};
					next unless defined $v && !ref $v && "$v" =~ /^\d+$/;
					my $t = int("$v");
					$t = 1 if $t < 1;
					$t = 60 if $t > 60;
					$browse{'timeout'} = $t;
					last;
				}
			}
			if ($sub eq 'find') {
				my $query = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(query q text search)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$query = "$v"; last;
					}
					last if length $query;
				}
				$query =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'What should I find on the page?' }
					unless length $query;
				$browse{'query'} = substr($query, 0, 300);
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH' && exists $bag->{'next'};
					my $v = $bag->{'next'};
					$browse{'next'} = (ref $v eq 'JSON::PP::Boolean' ? ($v ? 1 : 0)
						: (!ref $v && "$v" =~ /^(?:1|true|yes)$/i ? 1 : 0));
					last;
				}
			}
			if ($sub eq 'media') {
				my $media_action = '';
				if ($sub_raw =~ /^(?:play|pause|toggle|mute|unmute|fullscreen)$/) {
					$media_action = $sub_raw;
				} else {
					foreach my $bag ($action, $params) {
						next unless ref $bag eq 'HASH';
						foreach my $k (qw(media_action media mode value)) {
							my $v = $bag->{$k};
							next if !defined $v || ref $v || !length "$v";
							$media_action = lc "$v"; last;
						}
						last if length $media_action;
					}
				}
				$media_action =~ s/^\s+|\s+$//g;
				$media_action =~ s/[-\s]+/_/g;
				my %media_alias = (play_pause => 'toggle', playpause => 'toggle',
					resume => 'play', stop => 'pause', full_screen => 'fullscreen');
				$media_action = $media_alias{$media_action} if defined $media_alias{$media_action};
				return { action => 'ask', text => 'Which media action should I use: play, pause, toggle, mute, unmute, fullscreen, exit fullscreen or seek?' }
					unless $media_action =~ /^(?:play|pause|toggle|mute|unmute|fullscreen|exit_fullscreen|seek)$/;
				$browse{'media_action'} = $media_action;
				if ($media_action eq 'seek') {
					foreach my $pair (['position', 'position'], ['seconds', 'position'],
						['percent', 'percent'], ['percentage', 'percent']) {
						my ($from, $to) = @{$pair};
						next if exists $browse{$to};
						foreach my $bag ($action, $params) {
							next unless ref $bag eq 'HASH';
							my $v = $bag->{$from};
							next unless defined $v && !ref $v && "$v" =~ /^\d+(?:\.\d+)?$/;
							$browse{$to} = 0 + "$v";
							last;
						}
					}
					return { action => 'ask', text => 'Seek to where: a position in seconds or a percent?' }
						unless exists $browse{'position'} || exists $browse{'percent'};
				}
			}
			if ($sub eq 'download') {
				my $url = '';
				my $target = '';
				my $filename = '';
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(url address link href)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$url = "$v"; last;
					}
					foreach my $k (qw(target control key)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$target = "$v"; last;
					}
					foreach my $k (qw(filename name)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$filename = "$v"; last;
					}
					last if length $url || length $target;
				}
				$url =~ s/^\s+|\s+$//g;
				$target =~ s/^\s+|\s+$//g;
				$filename =~ s/^\s+|\s+$//g;
				return { action => 'ask', text => 'What should I download: an address or the download control?' }
					unless length $url || length $target;
				$browse{'url'} = substr($url, 0, 1800) if length $url;
				$browse{'target'} = substr($target, 0, 120) if length $target;
				$browse{'filename'} = substr($filename, 0, 120) if length $filename;
			}
			if (defined $action->{'new_tab'}) {
				$browse{'new_tab'} = $action->{'new_tab'} ? 1 : 0;
			} elsif (defined $params->{'new_tab'}) {
				$browse{'new_tab'} = $params->{'new_tab'} ? 1 : 0;
			}
			my $expect = $action->{'expect'};
			$expect = $params->{'expect'} if !defined $expect;
			if (ref $expect eq 'HASH') {
				my %clean;
				foreach my $k (qw(url_contains title_contains text_contains)) {
					my $v = $expect->{$k};
					next unless defined $v && !ref $v && length "$v";
					$clean{$k} = substr("$v", 0, 200);
				}
				$browse{'expect'} = \%clean if %clean;
			}
			elsif (defined $expect && !ref $expect && length "$expect") {
				$browse{'expect'} = substr("$expect", 0, 500);
			}
			return \%browse;
		}
		if ($do eq 'window') {
			my $sub = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(action move where position op)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$sub = lc "$v"; last;
				}
				last if length $sub;
			}
			$sub =~ s/^\s+|\s+$//g;
			$sub =~ s/[-\s]+/_/g;
			my %alias = (
				maximise => 'maximize', max => 'maximize', maximize_window => 'maximize',
				minimise => 'minimize', minimize_window => 'minimize',
				unmaximize => 'restore', unmaximise => 'restore', demaximize => 'restore',
				restore_window => 'restore', unminimize => 'restore',
				full_screen => 'fullscreen', fullscreen_window => 'fullscreen',
				exit_full_screen => 'exit_fullscreen', leave_fullscreen => 'exit_fullscreen',
				leave_full_screen => 'exit_fullscreen', unfullscreen => 'exit_fullscreen',
				left_half => 'left', right_half => 'right',
				snap_left => 'left', snap_right => 'right', tile_left => 'left', tile_right => 'right',
			);
			$sub = $alias{$sub} if defined $alias{$sub};
			return { action => 'ask', text => 'Which window move: left, right, maximize, restore, minimize, full screen, exit full screen or activate?' }
				unless $sub =~ /^(?:left|right|maximize|restore|minimize|fullscreen|exit_fullscreen|activate)$/;
			my %win = (action => 'window', do => $sub);
			my $wapp = $app;
			if (!length $wapp) {
				foreach my $bag ($action, $params) {
					next unless ref $bag eq 'HASH';
					foreach my $k (qw(app application window target)) {
						my $v = $bag->{$k};
						next if !defined $v || ref $v || !length "$v";
						$wapp = "$v"; last;
					}
					last if length $wapp;
				}
			}
			$wapp =~ s/^\s+|\s+$//g if defined $wapp;
			$win{'app'} = $wapp if defined $wapp && length $wapp;
			return \%win;
		}
		if ($do eq 'video' || $do eq 'video_fullscreen') {
			my $sub = '';
			foreach my $bag ($action, $params) {
				next unless ref $bag eq 'HASH';
				foreach my $k (qw(action media_action move)) {
					my $v = $bag->{$k};
					next if !defined $v || ref $v || !length "$v";
					$sub = lc "$v"; last;
				}
				last if length $sub;
			}
			$sub =~ s/^\s+|\s+$//g;
			$sub =~ s/[-\s]+/_/g;
			$sub = 'fullscreen' unless length $sub;
			$sub = 'exit_fullscreen' if $sub =~ /^(?:exit|leave|off|out|unfullscreen)$/;
			$sub = 'fullscreen' if $sub =~ /^(?:on|show|enter|full_screen)$/;
			return { action => 'ask', text => 'Should I put the video full screen or leave full screen?' }
				unless $sub =~ /^(?:fullscreen|exit_fullscreen)$/;
			return { action => 'video', do => $sub };
		}
		if (length $app && $do eq 'open') {
			return { action => 'open_app', app => $app };
		}
		if (length $app && $do eq 'close') {
			return { action => 'close_app', app => $app };
		}
		if ($do eq 'play_music') {
			my %pm = (action => 'play_music');
			foreach my $k (qw(query shuffle add machine)) {
				$pm{$k} = $params->{$k} if exists $params->{$k};
			}
			$pm{'query'} = $text if !exists $pm{'query'} && length $text;
			return \%pm;
		}
		return { action => 'ask', text => 'Which action should I use?' }
			unless length $app && length $do;
		my %out = (action => 'app', app => $app, do => $do, params => { %{$params} });
		$out{'confirmed'} = $action->{'confirmed'} if defined $action->{'confirmed'};
		return \%out;
	}
	if ($verb eq 'plan') {
		my $steps = ref $action->{'steps'} eq 'ARRAY' ? $action->{'steps'} : [];
		my @normalized;
		foreach my $step ( @{$steps} ) {
			next unless ref $step eq 'HASH';
			my $one = &guide_contract_normalize($step);
			push @normalized, $one if ref $one eq 'HASH';
		}
		return { action => 'program', steps => \@normalized };
	}
	if ($verb eq 'read') {
		# The general data read stays one verb; its table, metric and bounds are
		# the typed engine's own vocabulary.
		my %data;
		foreach my $k ( sort keys %READ_DATA_KEY ) {
			$data{$k} = $action->{$k} if exists $action->{$k};
		}
		return { action => 'data', %data }
			if exists $data{'table'} || exists $data{'metric'};
		# A records read (one appointment, note, person, place, measure or the
		# Evaluation headline).
		my $kind = lc($action->{'kind'} // '');
		if (length $kind && $READ_RECORD_KIND{$kind}) {
			my %rec = (action => 'records', kind => $kind);
			foreach my $k ( sort keys %READ_RECORD_KEY ) {
				next if $k eq 'kind';
				$rec{$k} = $action->{$k} if exists $action->{$k};
			}
			return \%rec;
		}
		# A known app read action.
		if (length $app && length $do) {
			return { action => 'app', app => $app, do => $do, params => { %{$params} } };
		}
		# A name or word without a kind is a find.
		my $query = defined $action->{'query'} && !ref $action->{'query'} ? $action->{'query'} : $text;
		return { action => 'find', query => $query } if length $query;
		return { action => 'ask', text => 'What should I read?' };
	}
	if (exists $CONTRACT_VERB_FIELDS{$verb}) {
		my %out = (action => $verb);
		foreach my $k ( @{ $CONTRACT_VERB_FIELDS{$verb} } ) {
			my $v;
			if (exists $action->{$k} && defined $action->{$k} && !ref $action->{$k}) {
				$v = $action->{$k};
			}
			elsif (exists $params->{$k} && defined $params->{$k} && !ref $params->{$k}) {
				$v = $params->{$k};
			}
			$out{$k} = $v if defined $v && length "$v";
		}
		# The executor and guide_resolve_target already ask about an ambiguous
		# name and accept a brand-new app name; only a missing app is a question
		# the contract can answer without guessing.
		if (($verb eq 'create' || $verb eq 'update' || $verb eq 'delete')
			&& !length($out{'app'} // '')) {
			return { action => 'ask', text => 'Which appointment?' };
		}
		# stop names the app whose running appointment ends; without it there is
		# nothing to stop, and the one short question is the whole gap.
		if ($verb eq 'stop' && !length($out{'app'} // '')) {
			return { action => 'ask', text => 'Which app?' };
		}
		# generate needs a kind and words to make. Ask only when the value is
		# truly absent: the executor defaults a missing kind to an image, but a
		# person who did not say usually meant to, so the contract asks instead.
		if ($verb eq 'generate') {
			my $kind = lc($out{'kind'} // '');
			$kind =~ s/^\s+|\s+$//g;
			return { action => 'ask', text => 'Should I make an image, a sound or a video?' }
				unless length $kind;
			$out{'kind'} = $kind;
			return { action => 'ask', text => 'What should I make?' }
				unless length($out{'prompt'} // '');
		}
		# Teaching a word is a normal sentence, so the contract carries the two
		# verbs the controller's alias branch already runs. A missing word or a
		# missing target is one short question; the contract never invents the
		# target, and an ambiguous one is asked about downstream by the resolver.
		if ($verb eq 'alias') {
			return { action => 'ask', text => 'What should I call it?' }
				unless length($out{'alias'} // '');
			return { action => 'ask', text => 'What does "' . $out{'alias'} . '" mean?' }
				unless length($out{'target'} // '');
		}
		if ($verb eq 'unalias' && !length($out{'alias'} // '')) {
			return { action => 'ask', text => 'Which word should I forget?' };
		}
		return \%out;
	}
	return $action;
}

1;
