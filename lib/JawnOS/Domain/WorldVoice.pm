package subs;

# Wave 3, the world beyond the house: phone callbacks, travel branches,
# translation, the Guide's held work and memory, automation, the local agents,
# and an incoming-message trigger.
#
# This is a natural-language funnel in front of the Guide, not a command parser:
# each intent accepts several phrasings, and a question that is ambiguous or has
# no rows behind it returns undef so the Guide keeps the turn. The fast path
# (voice_funnel_fast) calls this after the machine resolver; the Guide's own app
# actions perform the writes this resolver only proposes.
#
# Reuse over reimplementation: the phone rows are the Phone app's own
# appointments, the home plate is the setting the Travel app writes, the
# translation is subs::translate_engine, the held writes are the bridge's
# pending list, the weather rules are the Weather app's saved rules, the coding
# run is the Coding agent's own snapshot, and the Guide's thread is the registry
# the Assistant keeps.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use Mojo::JSON qw(decode_json encode_json);

# ---------------------------------------------------------------- the entry

# The spoken world resolver. Returns { handled => 1, kind => ..., mode => ...,
# speech => '...' } for a request it can answer or propose from the house's own
# records, and undef for everything else. Its caller is voice_funnel_fast.
sub voice_world_answer($text, $meta = {}) {
	$meta ||= {};
	my $clean = &_world_clean($text);
	return undef unless length $clean;
	my $low = lc $clean;
	my $device = $meta->{'chip_id'} // '';
	my $now = eval { &subs::rightNow() } || time() * 1000;

	my $callback = &_world_phone_callback($low, $clean, $now);
	return $callback if $callback;
	my $branches = &_world_branches($low, $clean, $now);
	return $branches if $branches;
	my $duty = &_world_leave_duty($low, $clean, $now);
	return $duty if $duty;
	my $page = &_world_translate_page($low, $clean);
	return $page if $page;
	my $define = &_world_define_word($low, $clean);
	return $define if $define;
	my $held = &_world_held($low, $device);
	return $held if $held;
	my $resume = &_world_resume($low);
	return $resume if $resume;
	my $rules = &_world_weather_rules($low);
	return $rules if $rules;
	my $coding = &_world_coding($low);
	return $coding if $coding;
	my $pen = &_world_pen($low, $clean);
	return $pen if $pen;
	my $sms = &_world_sms_rule($low, $clean);
	return $sms if $sms;
	return undef;
}

# Fold the curly quotes and the spacing a transcript brings, so every intent
# below reads one shape. The original case is kept for names and brands.
sub _world_clean($text) {
	my $s = defined $text ? "$text" : '';
	$s =~ s/[\x{2018}\x{2019}\x{02BC}]/'/g;
	$s =~ s/[\x{201C}\x{201D}]/"/g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# The house's "YYYY-MM-DD at h:mm am" reading, from the funnel when it is
# loaded and a small fallback otherwise, so a fast answer is still timed.
sub _world_when($ms) {
	return '' unless defined $ms && "$ms" =~ /^\d{10,}$/;
	my $said = eval { &subs::_voice_funnel_when($ms) } || '';
	return $said if length $said;
	my @lt = localtime(int($ms / 1000));
	return sprintf('%d-%02d-%02d at %d:%02d %s',
		$lt[5] + 1900, $lt[4] + 1, $lt[3],
		($lt[2] % 12) || 12, $lt[1], $lt[2] >= 12 ? 'pm' : 'am');
}

# ---------------------------------------------------------------- 202 callback

# "Call back the last missed call" / "ring back the missed caller" / "return the
# last missed call": the newest call nobody answered, read from the same phone
# appointments the Recent pane shows. No missed call is no answer.
sub _world_phone_callback($low, $clean, $now) {
	return undef unless $low =~ /\bmissed\b/ && $low =~ /\bcall(?:s|er)?\b/;
	return undef unless $low =~ /\bback\b/ || $low =~ /\breturn\b/;
	return undef if $low =~ /\bwhen\b|\bwho\b|\bhow many\b/;
	my $row = &_world_recent_missed();
	return undef unless $row;
	my $name = ($row->{'app'} // '') ne '' && ($row->{'app'} // '') ne 'phone'
		? &subs::format_name($row->{'app'})
		: '';
	my $number = $row->{'account'} // '';
	$name = $number if !length $name;
	$name = 'someone' unless length $name;
	my $when = &_world_when($row->{'timestamp'});
	my $speech = 'Your last missed call was from ' . $name;
	$speech .= ' at ' . $when if length $when;
	$speech .= '. I can call them back.';
	return {
		handled => 1, kind => 'phone', mode => 'callback',
		person => $name, number => $number,
		timestamp => 0 + ($row->{'timestamp'} || 0), speech => $speech,
	};
}

# The newest cancelled phone appointment. The same query the Recent route reads,
# narrowed to the calls nobody answered.
sub _world_recent_missed() {
	my $rows = eval {
		&subs::db_query(
			'select app,uuid,timestamp,type,duration,account from appointments where subtype=? order by timestamp desc limit 60',
			'phone')->hashes;
	} || [];
	foreach my $row ( @{$rows} ) {
		return $row if ($row->{'type'} // '') eq 'cancel';
	}
	return undef;
}

# ---------------------------------------------------------------- 214 branches

# "Find the nearest Walmart" / "where's the closest Walmart" / "walmart near
# me": a named chain around the person's current fix. The branch lookup itself
# is the Travel app's own slow Overpass call (POST /manager/travel/branches), so
# this resolver only names the brand and the ground it would search, and the
# Guide's action runs it after confirmation. No current fix and no brand is no
# answer.
sub _world_branches($low, $clean, $now) {
	return undef unless $low =~ /\b(?:nearest|closest|nearby|near)\b/;
	return undef if $low =~ /\b(?:how\s+far|distance)\b/;
	# "find my phone" is a device question, not a chain around here.
	return undef if $low =~ /\b(?:find|locate|where'?s?)\s+my\b/;
	my $brand = &_world_branch_brand($clean, $low);
	return undef unless length $brand;
	my $here = &_world_here($now);
	return undef unless $here;
	return {
		handled => 1, kind => 'travel', mode => 'branches',
		brand => $brand, lat => $here->{'lat'}, lon => $here->{'lon'},
		place => ($here->{'place'} // ''),
		speech => 'I can look up the nearest ' . $brand
			. (length($here->{'place'} // '') ? ' around ' . $here->{'place'} : ' from here')
			. '. Confirm it and I will.',
	};
}

# The chain a "nearest ..." question names. A generic noun ("place", "store",
# "gas station") belongs to the place resolver, not to a brand lookup, so it is
# refused rather than searched.
my %WORLD_GENERIC_PLACE = map { $_ => 1 } qw(
	place places store stores shop shops branch branches one thing
	gas station restaurant cafe coffee pharmacy bank atm hotel
	location locations spot phone phones watch keys wallet
);

sub _world_branch_brand($clean, $low) {
	my $brand = '';
	if ($clean =~ /\b(?:nearest|closest)\s+(?:the\s+|a\s+|an\s+)?([A-Za-z][\w'&.\-]*(?:\s+[A-Za-z][\w'&.\-]*){0,3})/i) {
		$brand = $1;
	}
	elsif ($clean =~ /\b([A-Za-z][\w'&.\-]*(?:\s+[A-Za-z][\w'&.\-]*){0,3})\s+(?:near|nearby|around)\b/i) {
		$brand = $1;
	}
	$brand = '' unless defined $brand;
	$brand =~ s/\s+(?:near|nearby|around|to|from|in|here|me|please)\b.*$//i;
	# Strip the verb and articles a "find ..." phrase leaves in front.
	$brand =~ s/^(?:find|get|look\s+for)\s+//i;
	while ($brand =~ s/^(?:me|the|a|an|my|our)\s+//i) { }
	$brand =~ s/^\s+|\s+$//g;
	return '' unless length $brand;
	my @words = grep { length } split /\s+/, $brand;
	return '' unless @words && @words <= 3;
	# Every word generic means it is the place resolver's question, not a chain.
	my $generic = 1;
	foreach my $word ( @words ) {
		$generic = 0 unless $WORLD_GENERIC_PLACE{ lc $word };
	}
	return '' if $generic;
	return $brand;
}

# Where the person is now: the same reader "where am I" uses, then the house's
# home plate when the machine has reported no fix.
sub _world_here($now) {
	my $r = eval { &Manager::help_where($now) } || {};
	if (ref $r eq 'HASH' && $r->{'found'}
		&& defined $r->{'latitude'} && defined $r->{'longitude'}
		&& "$r->{'latitude'}" =~ /^-?\d/ && "$r->{'longitude'}" =~ /^-?\d/) {
		return {
			lat => 0 + $r->{'latitude'}, lon => 0 + $r->{'longitude'},
			place => ($r->{'place'} // ''),
		};
	}
	my $plate = &_world_home_plate();
	my $anchor = $plate ? eval { &subs::plate_anchor($plate) } : undef;
	if ($anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'}) {
		return { lat => 0 + $anchor->{'lat'}, lon => 0 + $anchor->{'lon'}, place => 'Home' };
	}
	return undef;
}

# ---------------------------------------------------------------- 215 leave duty

# "When I leave the house, stop the music" / "stop the music when I leave home"
# / "after I leave the house turn the music off": a plate duty on leaving the
# house. The action names the app and what it should do; the ground is the
# house's own plate. No home plate and no readable action is no answer.
sub _world_leave_duty($low, $clean, $now) {
	return undef unless $low =~ /\b(?:leav(?:e|es|ing)|exit(?:s|ing)?|go(?:es|ing)?\s+out|head(?:s|ing)?\s+out)\b/;
	return undef unless $low =~ /\b(?:house|home)\b/;
	my ($app, $action) = &_world_duty_app_action($low);
	return undef unless length $app && length $action;
	my $plate = &_world_home_plate();
	return undef unless $plate;
	my $anchor = eval { &subs::plate_anchor($plate) } || {};
	return undef unless defined $anchor->{'lat'} && defined $anchor->{'lon'};
	my $name = &subs::format_name($app);
	my %verb = (stop => 'stop', start => 'start', record => 'record');
	my $speech = 'When you leave home, I will ' . $verb{$action} . ' ' . lc($name) . '.'
		. ' Confirm it and I will set the rule.';
	return {
		handled => 1, kind => 'travel', mode => 'duty',
		app => $app, action => $action, placement => 'outside',
		latitude => 0 + $anchor->{'lat'}, longitude => 0 + $anchor->{'lon'},
		radius => 200, speech => $speech,
	};
}

# The app and verb a duty phrase names: "stop the music", "turn the music off",
# "start the lights", "record the drive". The app is the noun after the verb.
sub _world_duty_app_action($low) {
	my ($action, $noun) = ('', '');
	if ($low =~ /\b(?:turn|switch)\s+(?:the\s+)?(.+?)\s+(off|on)\b/) {
		$noun = $1;
		$action = ($2 eq 'on') ? 'start' : 'stop';
	}
	elsif ($low =~ /\bstop\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('stop', $1);
	}
	elsif ($low =~ /\b(?:start|play)\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('start', $1);
	}
	elsif ($low =~ /\brecord\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('record', $1);
	}
	$noun = '' unless defined $noun;
	$noun =~ s/\b(?:music|player)\b/music/gi;
	$noun =~ s/^\s+|\s+$//g;
	return () unless length $noun && length $action;
	my $app = eval { &subs::unformat_name($noun) } || '';
	$app =~ s/\s+/_/g;
	return () unless length $app;
	return ($app, $action);
}

# The house's own plate, the same row the Travel app writes.
sub _world_home_plate() {
	my $row = eval {
		&subs::db_query(
			"select app, value from settings where setting = 'home_plate' and app in ('home','house','me') and value is not null and value != '' order by case app when 'home' then 0 when 'me' then 1 else 2 end, cast(server_time as integer) desc limit 1"
		)->hashes->[0];
	};
	return undef unless $row && defined $row->{'value'} && length $row->{'value'};
	my $plate = eval { decode_json($row->{'value'}) };
	return (ref $plate eq 'HASH' && %{$plate}) ? $plate : undef;
}

# ---------------------------------------------------------------- 216 page

# "Translate this page into French" / "translate the window to Japanese" /
# "translate this screen into Spanish": the visible interface, on demand. A
# target language is required; without one the request is ambiguous.
sub _world_translate_page($low, $clean) {
	return undef unless $low =~ /\btranslate\b/;
	return undef unless $low =~ /\b(?:page|window|screen|interface)\b/;
	my $to = &_world_language_after($clean);
	return undef unless length $to;
	return {
		handled => 1, kind => 'translation', mode => 'page', to => $to,
		speech => 'I can translate this window into ' . $to . '.',
	};
}

# The named language after "into", "to" or "in", trimmed to a short phrase.
sub _world_language_after($clean) {
	my $to = '';
	if ($clean =~ /\b(?:into|to|in)\s+(?:the\s+)?([A-Za-z][A-Za-z\-\x{80}-\x{10FFFF}]*(?:\s+[A-Za-z][A-Za-z\-\x{80}-\x{10FFFF}]*)?)(?:\s*[?.!]|$)/i) {
		$to = $1;
	}
	$to = '' unless defined $to;
	$to =~ s/\s+(?:please|now|for\s+me)\b.*$//i;
	$to =~ s/^\s+|\s+$//g;
	return '' unless length $to;
	my %not_language = map { $_ => 1 } qw(this that it me the a an my page window screen interface text words);
	return '' if $not_language{ lc $to };
	return $to;
}

# ---------------------------------------------------------------- 217 define

# "What does 'cerrado' mean?" / "what does cerrado mean" / "what is the meaning
# of cerrado": one word through the translation engine into English. A phrase
# or a question with no single word stays with the Guide.
sub _world_define_word($low, $clean) {
	my $word = '';
	if ($clean =~ /["']([^"']{1,40})["']/) {
		$word = $1;
	}
	elsif ($low =~ /\bwhat\s+does\s+(?:the\s+)?(?:word\s+)?([\p{L}\-]{1,40})\s+mean\b/) {
		$word = $1;
	}
	elsif ($low =~ /\bwhat\s+is\s+the\s+meaning\s+of\s+([\p{L}\-]{1,40})\b/) {
		$word = $1;
	}
	else {
		return undef;
	}
	$word =~ s/^\s+|\s+$//g;
	return undef unless length $word;
	# One word is a vocabulary question; a sentence is not.
	return undef if $word =~ /\s/;
	my $res = eval { &subs::translate_engine({ to => 'en', text => $word }) } || {};
	return undef unless ref $res eq 'HASH' && $res->{'ok'};
	my $said = $res->{'translation'} // '';
	$said = $res->{'translations'}->{$word} // ''
		unless length $said;
	return undef unless defined $said && length $said;
	return {
		handled => 1, kind => 'translation', mode => 'text',
		word => $word, translation => $said,
		speech => ucfirst($word) . ' means ' . $said . '.',
	};
}

# ---------------------------------------------------------------- 221 held

# "What are you holding?" / "what's pending" / "what are you waiting on": the
# writes the Guide has proposed and is holding for a yes. Nothing held is no
# answer, so the Guide keeps the turn.
sub _world_held($low, $device) {
	return undef unless $low =~ /\b(?:holding|hold|held|pending|waiting)\b/;
	return undef unless $low =~ /\b(?:you|what|anything)\b/;
	return undef if $low =~ /\b(?:my|me)\b.*\b(?:hand|bag|glass)\b/;
	my $c = eval { &subs::controller_builder() };
	my $list = eval { &Manager::app_action_pending_list($c, $device) } || [];
	return undef unless ref $list eq 'ARRAY' && @{$list};
	my @labels = map { ($_->{'label'} // $_->{'desc'} // 'a change') } grep { ref $_ eq 'HASH' } @{$list};
	return undef unless @labels;
	my $n = scalar @labels;
	my $speech;
	if ($n == 1) {
		$speech = 'I am holding one change: ' . $labels[0] . '.';
	}
	else {
		my @shown = $n > 4 ? @labels[0 .. 3] : @labels;
		$speech = 'I am holding ' . $n . ' changes: ' . join('; ', @shown) . ($n > 4 ? '; and more' : '') . '.';
	}
	return { handled => 1, kind => 'help', mode => 'held', count => $n, speech => $speech };
}

# ---------------------------------------------------------------- 223 resume

# "Pick up where we left off" / "resume our conversation" / "where were we":
# the newest Guide thread, named by its title and its last two turns.
sub _world_resume($low) {
	return undef unless $low =~ /\b(?:pick\s+up|resume|continue|carry\s+on)\b/
		|| $low =~ /\bwhere\s+(?:were|did)\s+we\b/;
	return undef unless $low =~ /\b(?:where\s+we\s+left|left\s+off|conversation|thread|chat|we\s+were|were\s+we)\b/;
	my $rows = eval { &Manager::agent_registry() } || [];
	my @guide = grep { ref $_ eq 'HASH' && ($_->{'kind'} // '') ne 'coding' } @{$rows};
	return undef unless @guide;
	my ($row) = sort { ($b->{'updated'} || 0) <=> ($a->{'updated'} || 0) } @guide;
	return undef unless $row;
	my $name = $row->{'name'} // '';
	return undef unless length $name;
	my $turns = eval { &Manager::guide_conversation_load($name) } || [];
	my ($last_user, $last_assistant);
	foreach my $t ( reverse @{$turns} ) {
		next unless ref $t eq 'HASH';
		my $role = $t->{'role'} // '';
		my $content = $t->{'content'} // '';
		$content =~ s/\s+/ /g;
		$content =~ s/^\s+|\s+$//g;
		if ($role eq 'assistant' && !defined $last_assistant && length $content) {
			$last_assistant = $content;
		}
		elsif ($role eq 'user' && !defined $last_user && length $content) {
			$last_user = $content;
		}
	}
	my $title = $row->{'title'} // '';
	$title = $name unless length $title;
	my $speech = 'Where we left off: ' . $title . '.';
	$speech .= ' You said: ' . substr($last_user, 0, 160) . '.' if defined $last_user;
	$speech .= ' I said: ' . substr($last_assistant, 0, 160) . '.' if defined $last_assistant;
	return {
		handled => 1, kind => 'guide', mode => 'resume',
		name => $name, title => $title, speech => $speech,
	};
}

# ---------------------------------------------------------------- 225 rules

# "What weather rules do I have?" / "what are my weather automations" / "show
# my weather rules": the rules the Weather app holds. No rules is no answer.
sub _world_weather_rules($low) {
	return undef unless $low =~ /\bweather\b/;
	return undef unless $low =~ /\b(?:rules?|automations?)\b/;
	return undef if $low =~ /\b(?:set|add|make|create|new|delete|remove|stop|save)\b/;
	my $state = eval { &subs::weather_automation_state({}) } || {};
	return undef unless ref $state eq 'HASH';
	my $measure = ref $state->{'measure_rules'} eq 'ARRAY' ? $state->{'measure_rules'} : [];
	my $apps = ref $state->{'rules'} eq 'ARRAY' ? $state->{'rules'} : [];
	return undef unless @{$measure} || @{$apps};
	my @said;
	foreach my $rule ( @{$measure} ) {
		next unless ref $rule eq 'HASH';
		push @said, &_world_rule_sentence($rule);
	}
	foreach my $rule ( @{$apps} ) {
		next unless ref $rule eq 'HASH';
		my $match = $rule->{'match'} // $rule->{'condition'} // '';
		my $app = $rule->{'app_label'} // &subs::format_name($rule->{'app'} // '');
		my $act = $rule->{'action'} // 'change';
		push @said, (&subs::format_name($match) . ' ' . ($act eq 'stop' ? 'stops' : 'starts') . ' ' . $app);
	}
	@said = grep { length } @said;
	return undef unless @said;
	my $n = scalar @said;
	my $speech = 'You have ' . $n . ' weather rule' . ($n == 1 ? '' : 's') . ': ' . join('; ', @said) . '.';
	return { handled => 1, kind => 'weather', mode => 'rules', count => $n, speech => $speech };
}

# A measurement rule as one spoken clause: "when the wind is above 20, start X".
sub _world_rule_sentence($rule) {
	my @when;
	foreach my $c ( ref $rule->{'when'} eq 'ARRAY' ? @{ $rule->{'when'} } : () ) {
		next unless ref $c eq 'HASH';
		my $measure = &subs::format_name($c->{'measure'} // '');
		my $op = $c->{'op'} // '';
		my $value = $c->{'value'} // '';
		my %word = (gt => 'above', gte => 'at least', lt => 'below', lte => 'at most', eq => 'equal to');
		push @when, $measure . ' is ' . ($word{$op} // $op) . ' ' . $value;
	}
	return '' unless @when;
	my $what = '';
	my $action = $rule->{'action'} // '';
	if ($action eq 'run') {
		$what = 'run ' . ($rule->{'command'} // 'a command');
	}
	else {
		my $name = $rule->{'app_label'} // &subs::format_name($rule->{'app'} // '');
		$what = ($action eq 'stop' ? 'stop ' : 'start ') . $name;
	}
	my $name = $rule->{'name'} // '';
	return (length $name ? $name . ': ' : '') . 'when ' . join(' and ', @when) . ', ' . $what;
}

# ---------------------------------------------------------------- 229 coding

# "What's the coding agent working on?" / "what is coding doing" / "is the
# coding agent busy": the Coding agent's own run snapshot. Nothing queued or
# run is no answer.
sub _world_coding($low) {
	return undef unless $low =~ /\bcoding(?:\s+agent)?\b/;
	return undef unless $low =~ /\b(?:working|doing|busy|status|up\s+to|running|finished)\b/
		|| $low =~ /\bwhat(?:'s| is)?\s+the\s+coding\s+agent\b/;
	my $run = eval { &subs::coding_run_current('coding') } || {};
	my $state = $run->{'state'} // 'none';
	return undef if $state eq 'none';
	my $task = $run->{'task'} // '';
	$task = 'a task' unless length $task;
	my $speech;
	if ($state eq 'queued') {
		$speech = 'The coding agent is queued to work on ' . $task . '.';
	}
	elsif ($state eq 'active') {
		my $steps = ref $run->{'steps'} eq 'ARRAY' ? scalar @{ $run->{'steps'} } : 0;
		my $current = ref $run->{'current'} eq 'HASH' ? ($run->{'current'}->{'step'} // $run->{'current'}->{'text'} // '') : '';
		$speech = 'The coding agent is working on ' . $task . '.';
		$speech .= ' It is on step ' . $steps . '.' if $steps;
		$speech .= ' ' . $current if defined $current && length $current;
	}
	elsif ($state eq 'awaiting_approval') {
		$speech = 'The coding agent finished ' . $task . ' and is waiting for you to approve its commit.';
	}
	elsif ($state eq 'done' || $state eq 'finished' || $state eq 'complete') {
		$speech = 'The coding agent finished ' . $task . '.';
	}
	elsif ($state eq 'failed' || $state eq 'error' || $state eq 'stale') {
		$speech = 'The coding agent could not finish ' . $task . '.';
		my $err = $run->{'error'} // '';
		$speech .= ' ' . $err if length $err;
	}
	elsif ($state eq 'cancelled' || $state eq 'canceled') {
		$speech = 'The coding agent stopped working on ' . $task . '.';
	}
	else {
		$speech = 'The coding agent is ' . $state . ' on ' . $task . '.';
	}
	return {
		handled => 1, kind => 'coding', mode => 'status',
		run => 0 + ($run->{'run'} || 0), state => $state, task => $task, speech => $speech,
	};
}

# ---------------------------------------------------------------- 232 Pen

# "Ask Pen to write a poem about the rain" / "have Pen write a poem" / "get Pen
# to ...": a request for the house's general chat. The model call is the Guide's
# own action (POST /manager/pen/ask); this resolver names the request.
sub _world_pen($low, $clean) {
	return undef unless $low =~ /\bpen\b/;
	my $prompt = '';
	if ($clean =~ /\b(?:ask|have|get|tell)\s+pen\s+(?:to\s+)?(.+?)\s*[?.!]*$/i) {
		$prompt = $1;
	}
	elsif ($clean =~ /^\s*pen[,:]\s*(.+?)\s*[?.!]*$/i) {
		$prompt = $1;
	}
	else {
		return undef;
	}
	$prompt =~ s/^\s+|\s+$//g;
	return undef unless length $prompt;
	return {
		handled => 1, kind => 'pen', mode => 'ask', prompt => $prompt,
		speech => 'I can ask Pen to ' . $prompt . '. Confirm it and I will.',
	};
}

# ---------------------------------------------------------------- 228 SMS rule

# "If Brian texts me, read it out loud" / "read Brian's texts aloud" / "when
# Brian texts me read them to me": a rule that reads a named person's incoming
# texts. The person must resolve; an unknown or ambiguous name is no answer.
sub _world_sms_rule($low, $clean) {
	return undef unless $low =~ /\b(?:texts?|messages?|sms)\b/;
	return undef unless $low =~ /\b(?:read|speak|aloud|out\s+loud|say)\b/;
	my $name = '';
	if ($low =~ /\b(?:if|when)\s+([\p{L}][\p{L}'\- ]{1,40}?)\s+(?:texts?|messages?|sends?)\b/) {
		$name = $1;
	}
	elsif ($low =~ /\b(?:from|by)\s+([\p{L}][\p{L}'\- ]{1,40}?)(?:\s+when|\s+texts?|\s+aloud|\s+out|\s*[,.?!]|$)/) {
		$name = $1;
	}
	elsif ($clean =~ /\bread\s+([\p{L}][\p{L}'\- ]{1,40}?)'s\s+(?:texts?|messages?)\b/i) {
		$name = $1;
	}
	else {
		return undef;
	}
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/^(?:the|a|an|my)\s+//i;
	return undef unless length $name;
	my $res = eval { &subs::guide_resolve_target($name, kind => 'person') } || {};
	return undef unless ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'target'} eq 'HASH';
	my $app = $res->{'target'}->{'app'} // '';
	return undef unless length $app;
	my $shown = $res->{'target'}->{'name'} // $name;
	return {
		handled => 1, kind => 'sms', mode => 'read_aloud',
		person => $app, name => $shown,
		speech => 'I can read ' . $shown . '\'s texts out loud when they arrive. Confirm it and I will set that up.',
	};
}

# ---------------------------------------------------------------- the import check

# Called by the SMS import (subs::sms_list_check) for each delivered text. When
# the saved rule names the sender, the message is spoken on this machine. A
# private or hidden app is never read aloud, an empty body is nothing to say,
# and the body is spoken as the plain words the phone delivered, never a sealed
# note. Returns 1 when it spoke, 0 otherwise, so the import can ignore it.
sub voice_sms_read_aloud($meta = {}) {
	$meta ||= {};
	my $app = $meta->{'app'} // '';
	my $body = $meta->{'body'} // '';
	return 0 unless length $app && length $body;
	my $want = eval {
		&subs::setting_grabber({ app => '__president', setting => 'sms_read_aloud', device => 'all' });
	} || '';
	return 0 unless defined $want && length $want;
	my %want = map { $_ => 1 } grep { length } split /[\s,]+/, lc $want;
	return 0 unless $want{ lc $app };
	# Never read a private or hidden sender's words aloud.
	return 0 if eval { &subs::app_private_now($app) };
	return 0 if eval { &subs::app_hidden_now($app) };
	my $text = $body;
	$text =~ s/<[^>]*>//g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return 0 unless length $text;
	$text = substr($text, 0, 400);
	my $name = eval { &subs::format_name($app) } || $app;
	eval { &subs::say_it('Text from ' . $name . ': ' . $text) };
	return 1;
}

1;
