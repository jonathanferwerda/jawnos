package subs;

# Wave 3, home life: notes, measures, money and the day's small answers. The
# fast path calls this after the existing resolvers; a question it cannot answer
# confidently returns undef and the Guide keeps the turn.
#
# This is a natural-language funnel, not a command parser: several phrasings
# reach each intent, and a note, a category, a budget or a birthday that does not
# resolve to exactly one answer is left to the Guide rather than guessed. The
# note rows are the same rows the Notes app lists; the measurements are the
# person's own readings; the money answers read the budget calculator and the
# payable schedules; free/busy and birthdays read the same appointments and
# people directory the screens do. A write - deleting a note, setting a
# repeating reminder - still runs through the app's declared action and its own
# route, and a voice turn stages it for the next "yes".
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json encode_json);
use POSIX ();
use Time::Local qw(timelocal);
use Time::Piece;

my %LIFE_WEEKDAY = (
	sunday => 0, sun => 0,
	monday => 1, mon => 1,
	tuesday => 2, tue => 2, tues => 2,
	wednesday => 3, wed => 3,
	thursday => 4, thu => 4, thur => 4, thurs => 4,
	friday => 5, fri => 5,
	saturday => 6, sat => 6,
);

my %LIFE_WEEKDAY_NAME = (
	0 => 'Sunday', 1 => 'Monday', 2 => 'Tuesday', 3 => 'Wednesday',
	4 => 'Thursday', 5 => 'Friday', 6 => 'Saturday',
);

# The appointment types that are events on the calendar, the same set the agenda
# reads. A measurement, a photo or a bill is a record of the day, not time the
# person is busy.
my %LIFE_EVENT_TYPE = map { $_ => 1 } qw(start stop record command);

my %LIFE_NUMBER_WORD = (
	one => 1, two => 2, three => 3, four => 4, five => 5, six => 6,
	seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11, twelve => 12,
);

# The spoken life resolver. Returns { handled => 1, kind => ... } for a question
# it can answer from the person's own records, undef for everything else. Its
# callers are voice_funnel_fast and the life routes.
sub voice_life_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	return undef unless length $low;

	my $answer = &_life_note_delete($low, $meta);
	return $answer if $answer;
	$answer = &_life_note_category_answer($low, $meta);
	return $answer if $answer;
	$answer = &_life_note_categories_answer($low);
	return $answer if $answer;
	$answer = &_life_reminder_answer($low, $meta);
	return $answer if $answer;
	$answer = &_life_measure_sleep_answer($low);
	return $answer if $answer;
	$answer = &_life_measure_goal_answer($low);
	return $answer if $answer;
	$answer = &_life_measure_last_answer($low);
	return $answer if $answer;
	$answer = &_life_measure_average_answer($low);
	return $answer if $answer;
	$answer = &_life_measure_extreme_answer($low);
	return $answer if $answer;
	$answer = &_life_measure_change_answer($low);
	return $answer if $answer;
	$answer = &_life_budget_answer($low);
	return $answer if $answer;
	$answer = &_life_rent_answer($low);
	return $answer if $answer;
	$answer = &_life_freebusy_answer($low);
	return $answer if $answer;
	$answer = &_life_birthday_answer($low);
	return $answer if $answer;
	return undef;
}

# ---- shared shape -----------------------------------------------------------
# Lowercase, straight apostrophes, collapsed spaces. Punctuation other than the
# apostrophe and a colon (a clock time) is a separator.
sub _life_flat($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/\x{2018}|\x{2019}/'/g;
	$s =~ s/[^\p{L}\p{N}':\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# "A, B and C" - the house voice, never a comma before the last pair.
sub _life_list(@items) {
	my @keep = grep { defined $_ && length } @items;
	return '' unless @keep;
	return $keep[0] if @keep == 1;
	return $keep[0] . ' and ' . $keep[1] if @keep == 2;
	my $last = pop @keep;
	return join(', ', @keep) . ' and ' . $last;
}

# A sentence a person can hear, cut at a word boundary. The whole note is on its
# own screen; the voice reads the opening.
sub _life_cut($text, $max = 160) {
	$text = '' unless defined $text;
	$text =~ s/<[^>]*>/ /g;
	$text =~ s/&nbsp;/ /g;
	$text =~ s/&amp;/&/g;
	$text =~ s/&lt;/</g;
	$text =~ s/&gt;/>/g;
	$text =~ s/&quot;/"/g;
	$text =~ s/&#39;/'/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return '' unless length $text;
	return $text if length($text) <= $max;
	my (@kept, $chars);
	foreach my $word ( split / /, $text ) {
		my $add = @kept ? 1 + length($word) : length($word);
		last if ($chars // 0) + $add > $max;
		push @kept, $word;
		$chars = ($chars // 0) + $add;
	}
	return join ' ', @kept;
}

# A measure value the way a person reads it: thousands commas, no trailing
# zeroes. The same formatter the measure resolver uses.
sub _life_number($value) {
	return '' unless defined $value;
	my $number = eval { &_voice_funnel_measure_number($value) };
	return (defined $number && length $number) ? $number : "$value";
}

# The person's own app, the same lookup help_measure uses.
sub _life_person_app() {
	my $app = eval { &self_app() } || '';
	unless (length $app) {
		my $name = eval { &setting_grabber({ app => 'me', setting => 'my_name' }) } || '';
		$app = eval { &unformat_name($name) } if length $name;
	}
	$app = eval { &voice_funnel_self_app() } unless length $app;
	return defined $app ? $app : '';
}

# Run one declared app action through the same bridge the Guide uses. A voice
# turn is marked so a write is held for the next utterance; a read runs now.
sub _life_app_action($app, $do, $params, $meta) {
	my $c = eval { &controller_builder() };
	return undef unless $c;
	my $r = eval {
		&Manager::app_action_execute($c, {
			action => 'app',
			app    => $app,
			do     => $do,
			params => (ref $params eq 'HASH' ? $params : {}),
		}, {
			voice   => 1,
			chip_id => (defined $meta && ref $meta eq 'HASH' ? ($meta->{'chip_id'} // '') : ''),
		});
	};
	return ref $r eq 'HASH' ? $r : undef;
}

# A handled read or a staged write is worth speaking; an error with no confirm
# step is not, so the Guide keeps the turn.
sub _life_spoken($r, $kind, $extra = {}) {
	return undef unless ref $r eq 'HASH';
	my $speech = $r->{'speech'} // '';
	return undef unless length $speech;
	if ($r->{'ok'} || $r->{'confirm'}) {
		return {
			%{ ref $extra eq 'HASH' ? $extra : {} },
			handled => 1, kind => $kind, speech => $speech,
			($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
		};
	}
	return undef;
}

# A word reduced to what it names: "groceries" and "grocery" are the same word,
# and punctuation does not matter.
sub _life_word_key($word) {
	my $w = lc(defined $word ? $word : '');
	$w =~ s/\x{2018}|\x{2019}/'/g;
	$w =~ s/[^\p{L}\p{N}]+/ /g;
	$w =~ s/\s+/ /g;
	$w =~ s/^\s+|\s+$//g;
	return '' unless length $w;
	$w =~ s/ies\b/y/g;
	$w =~ s/es\b//g;
	$w =~ s/s\b//g;
	$w =~ s/\s+/ /g;
	$w =~ s/^\s+|\s+$//g;
	return $w;
}

# ---- notes ------------------------------------------------------------------
# "Delete that note", "throw away that note", "remove my last note", "delete the
# note about the roof". The row is found first, then the Notes app's own delete
# action stages it for the next "yes"; an empty list or two notes that fit the
# topic is a decline, never a guess.
sub _life_note_delete($low, $meta) {
	my ($topic, $last);
	if ($low =~ /\b(?:delete|remove|throw\s+(?:away|out)|get\s+rid\s+of)\s+(?:the|that|this|my|our)\s+note\s+about\s+(.+?)\s*$/) {
		$topic = $1;
	}
	elsif ($low =~ /\b(?:delete|remove|throw\s+(?:away|out)|get\s+rid\s+of)\s+(?:the|that|this|my|our|last|latest|newest)\s+(?:(?:last|latest|newest)\s+)?note\b/) {
		$last = 1;
	}
	else {
		return undef;
	}
	$topic =~ s/\s+$//g if defined $topic;
	my $device = $meta->{'chip_id'};
	my $rows = eval { &notes_category_rows() } || [];
	my @visible = grep {
		my $row_app = ($_->{'app'} // '') ne '' ? $_->{'app'} : 'notes';
		!$device || eval { &Manager::help_app_visible($row_app, $device) };
	} @{ $rows };
	return undef unless @visible;
	my ($target);
	if (defined $topic && length $topic) {
		my @token = grep { length($_) > 1 && $_ ne 'the' && $_ ne 'a' && $_ ne 'an' && $_ ne 'my' && $_ ne 'our' }
			split / /, &_life_flat($topic);
		return undef unless @token;
		my @match = grep {
			my $text = lc($_->{'text'} // '');
			my $ok = 1;
			foreach my $word ( @token ) {
				my $re = quotemeta($word);
				unless ($text =~ /(?<![\p{L}\p{N}])$re(?![\p{L}\p{N}])/) { $ok = 0; last; }
			}
			$ok;
		} @visible;
		return undef unless scalar @match == 1;
		$target = $match[0];
	}
	else {
		$target = $visible[0];
	}
	return undef unless ref $target eq 'HASH' && length($target->{'uuid'} // '');
	my $said = &_life_cut($target->{'text'} // '', 90);
	my $r = &_life_app_action('notes', 'delete', {
		uuids => encode_json([ $target->{'uuid'} ]),
	}, $meta);
	my $answer = &_life_spoken($r, 'note_delete', {
		uuid => $target->{'uuid'}, text => $said,
	});
	return $answer;
}

# "What notes are in errands", "show my errands notes", "what did I file under
# errands", "read my errands notes". The category must resolve to exactly one,
# and it must hold at least one note; an unknown or empty category is a decline.
sub _life_note_category_answer($low, $meta) {
	my $word;
	if ($low =~ /\bwhat\s+notes\s+(?:are|do\s+i\s+have)\s+(?:in|under|for)\s+(.+?)\s*$/) { $word = $1; }
	elsif ($low =~ /\b(?:show|read|list|get)\s+(?:me\s+)?(?:my|our|the)\s+(.+?)\s+notes?\b/) { $word = $1; }
	elsif ($low =~ /\bwhat\s+did\s+i\s+(?:file|save|put)\s+(?:under|in|into)\s+(.+?)\s*$/) { $word = $1; }
	elsif ($low =~ /\bwhat(?:'s| is)\s+in\s+(?:my|our)\s+(.+?)\s+notes?\b/) { $word = $1; }
	else { return undef; }
	$word =~ s/^\s*(?:the|my|our)\s+//;
	$word =~ s/\s+(?:notes?|category|folder)\s*$//;
	$word =~ s/\s+$//g;
	return undef unless length $word;
	my $r = &life_notes_category($word, $meta);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return {
		handled => 1, kind => 'note_category', category => $r->{'code'},
		count => $r->{'count'}, speech => $r->{'text'},
	};
}

# "Show my note categories", "what note categories do I have", "list my note
# categories", "what are my note folders called".
sub _life_note_categories_answer($low) {
	return undef unless $low =~ /\bnote\b|\bnotes\b/
		&& $low =~ /\b(?:categories|category|folders?)\b/
		&& $low =~ /\b(?:show|list|what|which|tell|read|name|names|called)\b/;
	my $r = &life_note_categories();
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'note_categories', speech => $r->{'text'}, categories => $r->{'categories'} };
}

# The category list, for the route and the resolver. Labels are the house's own
# names, so a renamed category answers to its new name and not its old code.
sub life_note_categories() {
	my $list = eval { &notes_category_list() } || [];
	my @labels = map { $_->{'label'} } grep { ref $_ eq 'HASH' && length($_->{'label'} // '') } @{$list};
	return { ok => 1, categories => $list, count => scalar @labels, text => '' } unless @labels;
	return {
		ok => 1, categories => $list, count => scalar @labels,
		text => 'Your note categories are ' . &_life_list(@labels) . '.',
	};
}

# One named category and the notes filed under it. The name is matched against
# the configured code and label (singular or plural); two matches are ambiguous.
sub life_notes_category($word, $meta = {}) {
	$word = '' unless defined $word;
	my $want = &_life_word_key($word);
	return { ok => 0, error => 'I did not catch which category.' } unless length $want;
	my $list = eval { &notes_category_list() } || [];
	my @match;
	foreach my $entry ( @{$list} ) {
		next unless ref $entry eq 'HASH';
		my $code  = $entry->{'code'} // '';
		my $label = $entry->{'label'} // '';
		my $code_key  = &_life_word_key($code);
		my $label_key = &_life_word_key($label);
		my $hit = ($want eq $code_key || $want eq $label_key);
		if (!$hit && length $want && length $label_key) {
			$hit = 1 if $label_key =~ /(?<![\p{L}\p{N}])$want(?![\p{L}\p{N}])/
				|| $want =~ /(?<![\p{L}\p{N}])$label_key(?![\p{L}\p{N}])/;
		}
		push @match, $entry if $hit;
	}
	return { ok => 0, error => 'I do not know a note category called ' . $word . '.' } unless @match;
	return { ok => 0, error => 'More than one note category answers to ' . $word . '.', ambiguous => 1 }
		if scalar @match > 1;
	my $entry = $match[0];
	my $code = $entry->{'code'};
	my $label = $entry->{'label'} // $code;
	my $device = (ref $meta eq 'HASH' ? $meta->{'chip_id'} : undef);
	my $rows = eval { &notes_category_rows() } || [];
	my @notes = grep {
		($_->{'category'} // '') eq $code
			&& (!defined $device
				|| eval { &Manager::help_app_visible((($_->{'app'} // '') ne '' ? $_->{'app'} : 'notes'), $device) })
	} @{ $rows };
	return { ok => 0, error => 'There are no ' . $label . ' notes.' } unless @notes;
	my $newest = $notes[0];
	my $open = scalar grep { ($_->{'status'} // 'open') eq 'open' } @notes;
	my $said = &_life_cut($newest->{'text'} // '', 120);
	my $count = scalar @notes;
	my $text = $count == 1
		? ('Your ' . $label . ' note says: ' . $said)
		: ('You have ' . $count . ' ' . $label . ' notes' . ($open ? ' (' . $open . ' open)' : '')
			. '. The newest says: ' . $said);
	$text .= '.' unless $text =~ /[.!?]\s*$/;
	return {
		ok => 1, code => $code, label => $label, count => $count, open => $open,
		notes => [ map {
			{
				uuid => $_->{'uuid'}, text => &_life_cut($_->{'text'} // '', 240),
				category => $_->{'category'}, status => $_->{'status'},
				timestamp => $_->{'timestamp'},
			}
		} @notes ],
		text => $text,
	};
}

# ---- repeating reminder -----------------------------------------------------
# "Remind me every Sunday to water the plants", "remind me to take out the
# garbage every Tuesday at 7pm", "remind me to do a thing every week for the
# next 2 months", "remind me to say happy birthday to my mom on each of her
# birthdays at 10am for the next 20 years", "remind me silently ...", "chime it
# but don't say it", "say it but don't chime". The recurrence and horizon are
# passed through as words; only the first occurrence (start) is computed here,
# at the requested local time. One-off reminders ("remind me in 20 minutes")
# have no recurrence and belong to the Guide's remind tool. A turn this cannot
# read confidently returns undef so the Guide keeps it.
sub _life_reminder_answer($low, $meta) {
	return undef unless $low =~ /\bremind(?:er|ers)?\b/;

	my $DAYW = qr/(?:sunday|monday|tuesday|wednesday|thursday|friday|saturday|mon|tues|tue|wed|thurs|thur|thu|sun|fri|sat)/;
	my $DAY = qr/${DAYW}s?/;
	my $DAYLIST = qr/$DAY(?:\s*(?:,|and)?\s*$DAY)*/;
	my $DAYPLURAL = qr/(?:sundays|mondays|tuesdays|wednesdays|thursdays|fridays|saturdays)/;
	my $PLURALLIST = qr/$DAYPLURAL(?:\s*(?:,|and)?\s*$DAYPLURAL)*/;
	my $NUM = qr/(?:\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty)/;
	my $NAME = qr/[a-z][a-z\-]*(?:\s+[a-z][a-z\-]*)?/;
	my %NUMWORD = (a => 1, an => 1, %LIFE_NUMBER_WORD,
		thirteen => 13, fourteen => 14, fifteen => 15, sixteen => 16,
		seventeen => 17, eighteen => 18, nineteen => 19,
		twenty => 20, thirty => 30, forty => 40, fifty => 50);

	my ($recur, $sched_match, $kind, @wdays);
	my ($nth, $nth_wday);
	my ($interval_unit);
	my $anniversary = 0;
	my $birthday_person = '';

	# birthdays and anniversaries are recurrences of a saved date
	if ($low =~ /\b(?:on\s+)?each\s+of\s+(?:her|his|their|my|our)\s+birthdays?\b/
		|| $low =~ /\b(?:on\s+)?(?:my|her|his|their|our)\s+(${NAME})'s\s+(?:next\s+)?(?:\d+\s+)?birthdays?\b/
		|| $low =~ /\b(?:on\s+)?(?:every|each)\s+birthdays?\b/
		|| $low =~ /\b(?:on\s+)?next\s+\d+\s+birthdays?\b/) {
		$sched_match = $&;
		$recur = $sched_match;
		$recur =~ s/^on\s+//;
		$kind = 'birthday';
	}
	elsif ($low =~ /\b(?:on\s+)?(?:each\s+of\s+)?(?:her|his|their|my|our)\s+anniversar(?:y|ies)\b/
		|| $low =~ /\b(?:on\s+)?(?:every|each)\s+anniversar(?:y|ies)\b/) {
		$sched_match = $&;
		$recur = $sched_match;
		$recur =~ s/^on\s+//;
		$kind = 'birthday';
		$anniversary = 1;
	}
	elsif ($low =~ /\bevery\s+(first|second|third|fourth|fifth|last|1st|2nd|3rd|4th|5th)\s+($DAYW)\b/) {
		$sched_match = $&;
		$recur = $sched_match;
		$nth = $1;
		$nth_wday = $LIFE_WEEKDAY{$2};
		if (!defined $nth_wday) { my $d = $2; $d =~ s/s$//; $nth_wday = $LIFE_WEEKDAY{$d}; }
		$kind = 'nth';
	}
	elsif ($low =~ /\bevery\s+other\s+(day|week|month)\b/) {
		$sched_match = $&;
		$recur = $sched_match;
		$interval_unit = $1;
		$kind = 'interval';
	}
	elsif ($low =~ /\bevery\s+($NUM)\s+(days?|weeks?|months?|years?)\b/) {
		$sched_match = $&;
		$recur = $sched_match;
		$interval_unit = $2;
		$interval_unit =~ s/s$//;
		$kind = 'interval';
	}
	elsif ($low =~ /\bevery\s+(?:single\s+)?(day|week|month)\b/) {
		$sched_match = $&;
		$recur = 'every ' . $1;
		$kind = $1;
	}
	elsif ($low =~ /\b(?:every|each)\s+($DAYLIST)\b/) {
		$sched_match = $&;
		my $list = $1;
		my %seen;
		foreach my $t ( $list =~ /($DAYW)s?/g ) {
			my $w = $LIFE_WEEKDAY{$t};
			if (!defined $w) { my $d = $t; $d =~ s/s$//; $w = $LIFE_WEEKDAY{$d}; }
			push @wdays, $w if defined $w && !$seen{$w}++;
		}
		return undef unless @wdays;
		$recur = 'every ' . join(' and ', map { lc $LIFE_WEEKDAY_NAME{$_} } @wdays);
		$kind = 'weekday';
	}
	elsif ($low =~ /\b(?:on\s+)?($PLURALLIST)\b/) {
		$sched_match = $&;
		my $list = $1;
		my %seen;
		foreach my $t ( $list =~ /($DAYW)s?/g ) {
			my $w = $LIFE_WEEKDAY{$t};
			if (!defined $w) { my $d = $t; $d =~ s/s$//; $w = $LIFE_WEEKDAY{$d}; }
			push @wdays, $w if defined $w && !$seen{$w}++;
		}
		return undef unless @wdays;
		$recur = 'every ' . join(' and ', map { lc $LIFE_WEEKDAY_NAME{$_} } @wdays);
		$kind = 'weekday';
	}
	elsif ($low =~ /\b(?:set\s+(?:a|an)?\s*)?(daily|weekly|monthly)\s+reminder\b/
		|| $low =~ /\bremind\s+me\s+(daily|weekly|monthly)\b/
		|| $low =~ /\b(daily|weekly|monthly)\s*[.!?]*\s*$/) {
		my $word = $1;
		$sched_match = $word;
		$kind = $word eq 'daily' ? 'day' : $word eq 'weekly' ? 'week' : 'month';
		$recur = 'every ' . { day => 'day', week => 'week', month => 'month' }->{$kind};
	}
	else {
		return undef;
	}

	# horizon: "for the next 2 months", "for 20 years", "until ..."
	my $horizon_match;
	if ($low =~ /\b(for\s+(?:the\s+)?next\s+($NUM)\s+(days?|weeks?|months?|years?))\b/) {
		$horizon_match = $1;
	}
	elsif ($low =~ /\b(for\s+($NUM)\s+(days?|weeks?|months?|years?))\b/) {
		$horizon_match = $1;
	}
	elsif ($low =~ /\b(until\s+[^,;]+)$/) {
		my $until = $1;
		my $at = index($low, 'until');
		my $sched_at = defined $sched_match ? index($low, $sched_match) : -1;
		$horizon_match = $until if $sched_at >= 0 && $at > $sched_at;
	}
	my $schedule = $recur;
	$schedule .= ' ' . $horizon_match if defined $horizon_match;

	# the time of day, default nine in the morning
	my ($hour, $minute) = &_life_parse_time($low);
	$hour = 9 unless defined $hour;
	$minute = 0 unless defined $minute;

	# the time phrase, so it can come out of the activity text too
	my $time_match;
	if ($low =~ /(\b(?:at|around|about|by)\s+\d{1,2}(?::\d{2})?\s*(?:am|pm)?\b)/) { $time_match = $1; }
	elsif ($low =~ /(\b\d{1,2}(?::\d{2})?\s*(?:am|pm)\b)/) { $time_match = $1; }
	elsif ($low =~ /(\b(?:at|around|about|by)\s+(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?:\s+o'?clock)?\s*(?:am|pm)?\b)/) { $time_match = $1; }

	# delivery: silent, a chime with no voice, or words with no chime
	my ($silent, $chime, $speak, $machines);
	if ($low =~ /\b(?:silent(?:ly)?|quietly|in\s+silence)\b/) { $silent = 1; }
	if (!$silent && $low =~ /\b(?:chime(?:\s+it)?\s+but\s+(?:don'?t|do\s+not|no)\s+(?:say|speak)(?:\s+it)?|chime\s+only|just\s+(?:a\s+)?chime|no\s+voice|chime\s+but\s+no\s+voice)\b/) {
		$chime = 1;
		$speak = 0;
	}
	elsif (!$silent && $low =~ /\b(?:(?:say|speak)(?:\s+it)?\s+but\s+(?:don'?t|do\s+not|no)\s+chime|voice\s+only|no\s+chime|don'?t\s+chime|speak\s+only)\b/) {
		$chime = 0;
		$speak = 1;
	}
	if ($low =~ /\b(?:on\s+)?(?:all|every)\s+(?:the\s+)?machines?\b/ || $low =~ /\beverywhere\b/) {
		$machines = 'all';
	}

	# the activity: the clause after "remind me"/"reminder", with the
	# schedule, time, horizon, delivery words and connectors taken out
	my $text;
	if ($low =~ /\bremind\s+me\s+(?:to|about|that)\s+(.+)$/) { $text = $1; }
	elsif ($low =~ /\bremind\s+me\s+(.+)$/) { $text = $1; }
	elsif ($low =~ /\breminder\s+(?:to\s+|about\s+)?(.+)$/) { $text = $1; }
	else { return undef; }

	$text =~ s/^\s*(?:to|about|that)\s+//;
	$text =~ s/\Q$sched_match\E// if defined $sched_match && length $sched_match;
	$text =~ s/\Q$horizon_match\E// if defined $horizon_match && length $horizon_match;
	$text =~ s/\Q$time_match\E// if defined $time_match && length $time_match;
	$text =~ s/\b(?:silently|silent|quietly|in\s+silence)\b//g;
	$text =~ s/\b(?:chime(?:\s+it)?\s+but\s+(?:don'?t|do\s+not|no)\s+(?:say|speak)(?:\s+it)?|chime\s+only|just\s+(?:a\s+)?chime|no\s+voice|chime\s+but\s+no\s+voice)\b//g;
	$text =~ s/\b(?:(?:say|speak)(?:\s+it)?\s+but\s+(?:don'?t|do\s+not|no)\s+chime|voice\s+only|no\s+chime|don'?t\s+chime|speak\s+only)\b//g;
	$text =~ s/\b(?:on\s+)?(?:all|every)\s+(?:the\s+)?machines?\b//g;
	$text =~ s/\beverywhere\b//g;
	$text =~ s/\bplease\b//g;
	$text =~ s/^\s*(?:to|about|that|and)\s+//;
	$text =~ s/\s+(?:to|about|that|and)\s*$//;
	$text =~ s/[,;:]+/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/[.!?]+$//;
	return undef unless length $text;

	my $now = &rightNow();

	# the first occurrence at the requested local time
	my $start;
	if ($kind eq 'birthday') {
		my $who = '';
		if ($low =~ /\b(?:my|her|his|their|our)\s+(${NAME})'s\s+(?:next\s+)?(?:\d+\s+)?birthdays?\b/) { $who = $1; }
		elsif ($text =~ /\b(?:to|for)\s+my\s+([a-z][a-z' ]+)$/) { $who = $1; }
		elsif ($text =~ /\bmy\s+([a-z][a-z' ]+)$/) { $who = $1; }
		$who =~ s/\s+$//g if defined $who;
		$birthday_person = $who if defined $who && length $who;
		my $first_day;
		if (defined $who && length $who) {
			my $birth_ms = eval { &saved_birthday_ms($who, $now) };
			if (defined $birth_ms && $birth_ms > 0) {
				my $date_text = localtime(int($birth_ms / 1000))->strftime('%B %d %Y');
				$first_day = &_life_next_birthday($date_text, &_life_day_start($now), $now);
			}
		}
		if (!defined $first_day && !$anniversary) {
			my $r = eval { &life_birthdays(366) };
			if (ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'rows'} eq 'ARRAY' && @{ $r->{'rows'} }) {
				$first_day = $r->{'rows'}[0]->{'when'};
			}
		}
		return undef unless defined $first_day;
		my @d = localtime(int($first_day / 1000));
		my $ts = eval { POSIX::mktime(0, $minute, $hour, $d[3], $d[4], $d[5]) };
		return undef unless defined $ts && $ts > 0;
		$start = $ts * 1000;
		if ($start <= $now) {
			my $next = eval { POSIX::mktime(0, $minute, $hour, $d[3], $d[4], $d[5] + 1) };
			$start = $next * 1000 if defined $next && $next > 0;
		}
	}
	elsif ($kind eq 'nth' && defined $nth_wday) {
		my %NTH = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5,
			'1st' => 1, '2nd' => 2, '3rd' => 3, '4th' => 4, '5th' => 5);
		my $want_last = $nth eq 'last';
		my $n = $want_last ? 0 : ($NTH{$nth} // 1);
		my @lt = localtime(int($now / 1000));
		for my $add (0 .. 13) {
			my $m = $lt[4] + $add;
			my $y = $lt[5] + int($m / 12);
			my $mo = $m % 12;
			my $first = eval { POSIX::mktime(0, 0, 0, 1, $mo, $y) };
			next unless defined $first;
			my @f = localtime($first);
			my $day;
			if ($want_last) {
				my $next_first = eval { POSIX::mktime(0, 0, 0, 1, $mo + 1, $y) };
				next unless defined $next_first;
				my @nl = localtime($next_first - 86400);
				my $back = ($nl[6] - $nth_wday + 7) % 7;
				$day = $nl[3] - $back;
			}
			else {
				my $offset = ($nth_wday - $f[6] + 7) % 7;
				$day = 1 + $offset + 7 * ($n - 1);
			}
			my $ts = eval { POSIX::mktime(0, $minute, $hour, $day, $mo, $y) };
			next unless defined $ts && $ts > 0;
			my @c = localtime($ts);
			next unless $c[4] == $mo;
			my $ms = $ts * 1000;
			if ($ms > $now) { $start = $ms; last; }
		}
		return undef unless defined $start;
	}
	elsif ($kind eq 'weekday' && @wdays) {
		my @cand = grep { defined $_ } map { &_life_next_weekday_ms($_, $hour, $minute, $now) } @wdays;
		return undef unless @cand;
		$start = (sort { $a <=> $b } @cand)[0];
	}
	elsif ($kind eq 'day') {
		$start = &_life_next_clock_ms($hour, $minute, $now, 1);
	}
	elsif ($kind eq 'week') {
		$start = &_life_next_clock_ms($hour, $minute, $now, 7);
	}
	elsif ($kind eq 'month') {
		$start = &_life_next_month_ms($hour, $minute, $now);
	}
	elsif ($kind eq 'interval') {
		if (defined $interval_unit && $interval_unit eq 'week') {
			$start = &_life_next_clock_ms($hour, $minute, $now, 7);
		}
		elsif (defined $interval_unit && $interval_unit eq 'month') {
			$start = &_life_next_month_ms($hour, $minute, $now);
		}
		elsif (defined $interval_unit && $interval_unit eq 'year') {
			my @lt = localtime(int($now / 1000));
			my $ts = eval { POSIX::mktime(0, $minute, $hour, $lt[3], $lt[4], $lt[5] + 1) };
			$start = $ts * 1000 if defined $ts && $ts > 0;
		}
		else {
			$start = &_life_next_clock_ms($hour, $minute, $now, 1);
		}
	}
	return undef unless defined $start;

	# The server's planner needs the person in the words, not a pronoun: the
	# reminder text ("say happy birthday to my mom") names them, so carry that
	# name into the schedule instead of leaving the model to guess "her".
	if ($kind eq 'birthday' && length $birthday_person && $schedule !~ /\b\Q$birthday_person\E\b/i) {
		my $h = defined $horizon_match ? ' ' . $horizon_match : '';
		$schedule = 'my ' . $birthday_person . "'s birthdays" . $h;
	}

	my %params = (
		text => $text, schedule => $schedule, start => $start, app => 'reminders',
	);
	$params{'silent'} = 1 if $silent;
	$params{'chime'} = $chime if defined $chime;
	$params{'speak'} = $speak if defined $speak;
	$params{'machines'} = $machines if defined $machines;

	my $r = &_life_app_action('clock', 'repeat', \%params, $meta);
	return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});

	my $clock = &_life_clock($hour, $minute);
	my $day_word;
	if ($kind eq 'weekday') {
		$day_word = 'every ' . join(' and ', map { $LIFE_WEEKDAY_NAME{$_} } @wdays);
	}
	elsif ($kind eq 'birthday') {
		$day_word = 'on ' . $recur;
	}
	else {
		$day_word = $recur;
	}
	my $horizon_speech = defined $horizon_match ? ' ' . $horizon_match : '';
	my $speech = 'I can remind you ' . $day_word . ' at ' . $clock . $horizon_speech . ' to ' . $text . '.';
	if ($silent) { $speech .= ' It will be silent.'; }
	elsif (defined $chime && defined $speak && $chime && !$speak) { $speech .= ' It will chime without speaking.'; }
	elsif (defined $chime && defined $speak && !$chime && $speak) { $speech .= ' It will speak without chiming.'; }
	$speech .= ' Say yes to confirm.' if $r->{'confirm'};
	return {
		handled => 1, kind => 'reminder', schedule => $schedule, text => $text,
		start => $start, speech => $speech,
		(defined $chime ? (chime => $chime) : ()),
		(defined $speak ? (speak => $speak) : ()),
		($silent ? (silent => 1) : ()),
		(defined $machines ? (machines => $machines) : ()),
		($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
	};
}

# ---- measures ---------------------------------------------------------------
# "How's my sleep been this week", "how have I been sleeping this week", "what's
# my sleep trend", "how much sleep did I get this week". The week's readings are
# summed and averaged; no reading is a decline, never an invented zero.
sub _life_measure_sleep_answer($low) {
	return undef unless $low =~ /\bsleep|sleeping|slept\b/;
	return undef unless $low =~ /\b(?:this\s+week|week|trend|how\s+(?:have|am|did)|how's|how\s+is)\b/;
	my $period = $low =~ /\bmonth\b/ ? 'month' : 'week';
	my $r = &life_measure_answer('period', 'sleep', $period);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'measure', measure => 'sleep', period => $period, speech => $r->{'text'}, %$r };
}

# "Did I hit my step goal yesterday", "did I reach my step goal yesterday", "was
# I on target for steps yesterday", "how did my steps do yesterday". The budget's
# own window is read at the named day, so yesterday is yesterday.
sub _life_measure_goal_answer($low) {
	return undef unless $low =~ /\bsteps?\b/ && ($low =~ /\b(?:goal|target|budget)\b/ || $low =~ /\bhow\s+did\b/);
	return undef unless $low =~ /\b(?:hit|reach|reached|meet|met|on\s+track|on\s+target|achieve|achieve[d]?|how\s+did|how\s+am\s+i\s+doing)\b/;
	my ($date, $label);
	if ($low =~ /\byesterday\b/) { ($date, $label) = (&_life_day_start(&rightNow()) - 86400000, 'yesterday'); }
	elsif ($low =~ /\btoday\b/) { ($date, $label) = (&_life_day_start(&rightNow()), 'today'); }
	else { return undef; }
	my $r = &life_step_goal($date + 12 * 3600000, $label);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'measure', measure => 'steps', when => 'goal', day => $label, speech => $r->{'text'}, %$r };
}

# "When did I last take my blood pressure", "when was my last blood pressure
# reading", "how long ago did I check my blood pressure". The newest reading of
# the named measure and the day it was taken.
sub _life_measure_last_answer($low) {
	return undef unless $low =~ /\b(?:when|how\s+long\s+ago|what\s+(?:day|date))\b/;
	return undef unless $low =~ /\b(?:last|latest|most\s+recent|check|checked|take|took|record|recorded|log|logged)\b/;
	my $name;
	if ($low =~ /\b(?:blood\s+pressure|pulse|heart\s+rate|temperature|weight|steps|sleep|glucose|oxygen|blood\s+sugar)\b/) {
		$name = $&;
	}
	else {
		if ($low =~ /\b(?:last|latest|most\s+recent(?:ly)?)\s+(?:take|took|check|checked|record|recorded|log|logged)\s+(?:my|our)\s+(.+?)\s*[?.!]*$/) { $name = $1; }
		elsif ($low =~ /\bwhen\s+did\s+i\s+(?:last|most\s+recently)\s+(?:take|check|record|log)\s+(?:my|our)\s+(.+?)\s*[?.!]*$/) { $name = $1; }
	}
	return undef unless defined $name && length $name;
	my $r = &life_measure_answer('reading', $name);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $text = $r->{'text'};
	if ($low =~ /\bhow\s+long\s+ago\b/ && defined $r->{'timestamp'}) {
		my $days = int((&rightNow() - $r->{'timestamp'}) / 86400000);
		my $ago = $days <= 0 ? 'earlier today'
			: $days == 1 ? 'yesterday'
			: $days . ' days ago';
		$text =~ s/\.\s*$//;
		$text .= '; that was ' . $ago . '.';
	}
	return { handled => 1, kind => 'measure', measure => $r->{'key'}, speech => $text, %$r };
}

# "how many steps on average do I take a day", "what's my average step count
# this month". The per-day mean over the days that carry a reading.
sub _life_measure_average_answer($low) {
	return undef unless $low =~ /\bsteps?\b/;
	return undef unless $low =~ /\b(?:avg|average|mean|per\s+day|a\s+day|daily)\b/;
	my $period = $low =~ /\b(?:this|last)\s+week\b|\bweek\b/ ? 'week'
		: $low =~ /\b(?:this|last)\s+year\b|\byear\b/ ? 'year'
		: $low =~ /\b(?:this|last)\s+month\b|\bmonth\b/ ? 'month' : 'month';
	my $r = &life_measure_answer('average', 'steps', $period);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'measure', measure => 'steps', when => 'average', speech => $r->{'text'}, %$r };
}

# "what is the least I've ever weighed", "the most I have ever weighed". The
# all-time extreme, named with the day it was recorded.
sub _life_measure_extreme_answer($low) {
	return undef unless $low =~ /\bweigh(?:t|ts|ed|ing)?\b/;
	my $mode;
	if ($low =~ /\b(?:least|lowest|lightest|minimum|min)\b/) { $mode = 'low'; }
	elsif ($low =~ /\b(?:highest|heaviest|maximum|max)\b/ || $low =~ /\bmost\b(?!\s+recent)/) { $mode = 'high'; }
	return undef unless $mode;
	return undef unless $low =~ /\b(?:ever|all\s+time|recorded|weighed|weigh\s+in)\b/;
	my $r = &life_measure_answer($mode, 'weight');
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'measure', measure => 'weight', when => $mode, speech => $r->{'text'}, %$r };
}

# "how much weight have I gained in the last 6 months", "how much have I lost
# this year". A named span turns the trend question into a change over it.
sub _life_measure_change_answer($low) {
	return undef unless $low =~ /\bweigh(?:t|ts|ed|ing)?\b/;
	return undef unless $low =~ /\b(?:gain(?:ed|ing)?|lost|losing|loss|lose)\b/;
	my $span;
	if ($low =~ /\b(\d+)\s+(day|week|month|year)s?\b/) {
		$span = $1 . ' ' . $2 . ($1 == 1 ? '' : 's');
	}
	elsif ($low =~ /\b(?:this|last)\s+(week|month|year)\b/) { $span = $1; }
	return undef unless defined $span;
	my $r = &life_measure_answer('change', 'weight', $span);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'measure', measure => 'weight', when => 'change', speech => $r->{'text'}, %$r };
}

# One measure question reduced to data, shared by the resolver and the
# /manager/measures/answer route. mode is reading, period, average, change, low,
# high or goal.
sub life_measure_answer($mode, $measure, $period = 'week', $date = undef) {
	$mode = lc(defined $mode ? $mode : '');
	$measure = '' unless defined $measure;
	return { ok => 0, error => 'I did not catch which measure.' } unless length $measure;
	my $app = &_life_person_app();
	return { ok => 0, error => 'I do not know whose measurements to read.' } unless length $app;
	my $key = eval { &_voice_funnel_measure_key($app, $measure) } || '';
	if (!length $key) {
		$key = &_life_flat($measure);
		$key =~ s/[^a-z0-9]+/_/g;
		$key =~ s/^_|_$//g;
	}
	return { ok => 0, error => 'I have no readings for ' . $measure . '.' } unless length $key;
	my $unit = eval { &_voice_funnel_measure_unit($app, $key) } || '';
	$unit = '' if lc($unit) eq $key;
	my $label = eval { &format_name($key) } || ucfirst $key;

	if ($mode eq 'reading') {
		my $entries = eval { &_voice_funnel_measure_entries($app) } || [];
		my ($last);
		foreach my $e ( @{$entries} ) {
			next unless ($e->{'key'} // '') eq $key;
			$last = $e if !$last || ($e->{'ts'} // 0) >= ($last->{'ts'} // 0);
		}
		return { ok => 0, error => 'I have no readings for ' . $label . '.' } unless $last;
		my $at = localtime(int(($last->{'ts'} // 0) / 1000))->strftime('%A, %B %d, %Y');
		my $value = &_life_number($last->{'value'});
		return {
			ok => 1, mode => 'reading', key => $key, label => $label,
			value => $last->{'value'}, timestamp => $last->{'ts'}, unit => $unit,
			text => 'Your last ' . lc($label) . ' reading was ' . $value
				. (length $unit ? ' ' . $unit : '') . ' on ' . $at . '.',
		};
	}

	if ($mode eq 'period') {
		my $now = &rightNow();
		my $unit_span = $period =~ /^(day|week|month|year)$/ ? $period : 'week';
		my $anchor = $now;
		if (defined $date && length "$date") {
			my $ms = &_life_date_ms($date, $now);
			$anchor = $ms if defined $ms;
		}
		my ($from, $to) = &period_bounds($unit_span, $anchor);
		return { ok => 0, error => 'I could not read that period.' } unless defined $from && defined $to;
		my $entries = eval { &_voice_funnel_measure_entries($app, $from, $to) } || [];
		my ($sum, $count) = (0, 0);
		my %day;
		foreach my $e ( @{$entries} ) {
			next unless ($e->{'key'} // '') eq $key;
			next unless ($e->{'value'} // '') =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
			$sum += $e->{'value'};
			$count++;
			my $d = localtime(int(($e->{'ts'} // 0) / 1000))->strftime('%Y-%m-%d');
			$day{$d} = 1;
		}
		return { ok => 0, error => 'I have no ' . lc($label) . ' readings ' . &_life_period_words($unit_span) . '.' }
			unless $count;
		my $nights = scalar keys %day;
		my $total = &_life_number($sum);
		my $nights_text = $nights == 1 ? 'one day' : $nights . ' days';
		my $text;
		if ($key =~ /sleep/) {
			my $average = $nights ? &_life_number($sum / $nights) : '';
			$text = 'You slept ' . $total . (length $unit ? ' ' . $unit : '')
				. ' ' . &_life_period_words($unit_span)
				. ', about ' . $average . (length $unit ? ' ' . $unit : '') . ' a night over ' . $nights_text . '.';
		}
		elsif ($key =~ /steps?/) {
			$text = 'You took ' . $total . ' steps ' . &_life_period_words($unit_span) . '.';
		}
		else {
			my $average = $count ? &_life_number($sum / $count) : '';
			$text = 'Your ' . lc($label) . ' averaged ' . $average . (length $unit ? ' ' . $unit : '')
				. ' ' . &_life_period_words($unit_span) . ' over ' . ($count == 1 ? 'one reading' : $count . ' readings') . '.';
		}
		return {
			ok => 1, mode => 'period', key => $key, label => $label,
			period => $unit_span, count => $count, nights => $nights,
			value => $sum, unit => $unit, text => $text,
		};
	}

	# The numeric readings of this measure, oldest first. A non-numeric reading
	# (blood pressure "118/76") is not a value to average or compare.
	my $entries = eval { &_voice_funnel_measure_entries($app) } || [];
	my $all = [ grep {
		($_->{'key'} // '') eq $key
		&& ($_->{'value'} // '') =~ /^-?[0-9]+(?:\.[0-9]+)?$/
	} @{$entries} ];

	# the all-time lightest or heaviest reading
	if ($mode eq 'low' || $mode eq 'high') {
		my $high = $mode eq 'high';
		return { ok => 0, error => 'I have no ' . lc($label) . ' readings.' } unless scalar @{$all};
		my ($pick);
		foreach my $e ( @{$all} ) {
			$pick = $e if !$pick || ($high ? $e->{'value'} > $pick->{'value'} : $e->{'value'} < $pick->{'value'});
		}
		my $at = localtime(int(($pick->{'ts'} // 0) / 1000))->strftime('%A, %B %d, %Y');
		my $value = &_life_number($pick->{'value'});
		my $text = $high
			? 'Your highest recorded ' . lc($label) . ' was ' . $value . (length $unit ? ' ' . $unit : '') . ', on ' . $at . '.'
			: 'Your lowest recorded ' . lc($label) . ' was ' . $value . (length $unit ? ' ' . $unit : '') . ', on ' . $at . '.';
		return { ok => 1, mode => $mode, key => $key, label => $label,
			value => $pick->{'value'}, timestamp => $pick->{'ts'}, unit => $unit, text => $text };
	}

	# the change between the reading at the start of the span and the latest
	if ($mode eq 'change') {
		my $now = &rightNow();
		my ($from, $to, $span_label) = &period_span($period, $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $from && defined $to;
		my ($base) = grep { $_->{'ts'} <= $from } reverse @{$all};
		my @in = grep { $_->{'ts'} >= $from && (!defined $to || $_->{'ts'} <= $to) } @{$all};
		$base = $in[0] if !$base && @in;
		my $latest = @in ? $in[-1] : (@{$all} ? $all->[-1] : undef);
		return { ok => 0, error => 'I have no ' . lc($label) . ' readings ' . $span_label . '.' }
			unless $base && $latest && $base->{'ts'} != $latest->{'ts'};
		my $delta = $latest->{'value'} - $base->{'value'};
		my $from_value = &_life_number($base->{'value'});
		my $to_value = &_life_number($latest->{'value'});
		my $from_at = localtime(int($base->{'ts'} / 1000))->strftime('%B %d, %Y');
		my $to_at = localtime(int($latest->{'ts'} / 1000))->strftime('%B %d, %Y');
		my $shown = length $unit ? ' ' . $unit : '';
		my $text;
		if (abs($delta) < 0.05) {
			$text = 'Your ' . lc($label) . ' is about the same ' . $span_label . ', at ' . $to_value . $shown . '.';
		}
		else {
			my $dir = $delta > 0 ? 'gained' : 'lost';
			$text = 'You have ' . $dir . ' ' . &_life_number(abs($delta)) . $shown
				. ' ' . $span_label . ', from ' . $from_value . $shown . ' on ' . $from_at
				. ' to ' . $to_value . $shown . ' on ' . $to_at . '.';
		}
		return { ok => 1, mode => 'change', key => $key, label => $label, delta => $delta,
			value => $latest->{'value'}, from => $base->{'value'}, from_ts => $base->{'ts'},
			timestamp => $latest->{'ts'}, unit => $unit, text => $text };
	}

	# the average over the span: steps per day with a reading, another measure
	# per reading
	if ($mode eq 'average') {
		my $now = &rightNow();
		my ($from, $to, $span_label) = &period_span($period, $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $from && defined $to;
		my @in = grep { $_->{'ts'} >= $from && (!defined $to || $_->{'ts'} < $to) } @{$all};
		return { ok => 0, error => 'I have no ' . lc($label) . ' readings ' . $span_label . '.' } unless @in;
		if ($key =~ /steps?/) {
			my (%day, %seen);
			foreach my $e ( @in ) {
				my $d = localtime(int($e->{'ts'} / 1000))->strftime('%Y-%m-%d');
				$day{$d} += $e->{'value'};
				$seen{$d} = 1;
			}
			my $days = scalar keys %seen;
			my $total = 0;
			$total += $_ for values %day;
			my $mean = $days ? $total / $days : 0;
			my $text = 'You averaged ' . &_life_number($mean) . ' steps a day ' . $span_label
				. ', across ' . ($days == 1 ? 'one day' : $days . ' days') . ' with readings.';
			return { ok => 1, mode => 'average', key => $key, label => $label, period => $period,
				days => $days, value => $mean, total => $total, unit => $unit, text => $text };
		}
		my $sum = 0;
		$sum += $_->{'value'} for @in;
		my $mean = $sum / scalar @in;
		my $text = 'Your ' . lc($label) . ' averaged ' . &_life_number($mean) . (length $unit ? ' ' . $unit : '')
			. ' ' . $span_label . ' over ' . (scalar(@in) == 1 ? 'one reading' : scalar(@in) . ' readings') . '.';
		return { ok => 1, mode => 'average', key => $key, label => $label, period => $period,
			count => scalar @in, value => $mean, unit => $unit, text => $text };
	}

	if ($mode eq 'goal') {
		my $now = &rightNow();
		my $when = &_life_date_ms(defined $date && length "$date" ? $date : 'today', $now);
		$when = $now unless defined $when;
		my $day_label = &_life_day_label($when, $now);
		return &life_step_goal($when, $day_label);
	}

	return { ok => 0, error => 'I can only read, total or compare a measure.' };
}

# "Did I hit my step goal on <day>". The same budget the app shows, read at the
# named day's own window; a day with no readings is no data, not zero.
sub life_step_goal($date = undef, $label = undef) {
	my $now = &rightNow();
	my $when = defined $date && "$date" =~ /^\d+$/ ? 0 + $date : (&_life_date_ms($date, $now) // $now);
	$label = &_life_day_label($when, $now) unless defined $label && length $label;
	my $app = &_life_person_app();
	return { ok => 0, error => 'I do not know whose step goal to read.' } unless length $app;
	my $budget = eval { &setting_grabber({ app => $app, setting => 'budget' }) } || '';
	return { ok => 0, error => 'You have no step goal set.' } unless $budget =~ /steps?/i;
	my $b = eval { &budget_calculator({
		app => $app, circumstance => 'steps', ts => 'this', timestamp => $when, budget => $budget,
	}) } || {};
	return { ok => 0, error => 'I have no step readings for ' . $label . '.' }
		if !$b->{'budgeted'} || $b->{'no_data'} || !$b->{'measure_readings'};
	my $target = &_life_number($b->{'budgeted'});
	my $value = &_life_number($b->{'value'});
	my $on = ($b->{'on_track'} || '') eq 'yes';
	my $text;
	if ($on) {
		$text = 'Yes. You took ' . $value . ' steps ' . $label . ' against a goal of ' . $target . ', so you hit it.';
	}
	else {
		my $short = (($b->{'budgeted'} // 0) + 0) - (($b->{'value'} // 0) + 0);
		$text = 'No. You took ' . $value . ' steps ' . $label . ' against a goal of ' . $target
			. ($short > 0 ? ', so you were ' . &_life_number($short) . ' short.' : '.');
	}
	return {
		ok => 1, mode => 'goal', key => 'steps', day => $label, timestamp => $when,
		target => $b->{'budgeted'}, value => $b->{'value'},
		on_track => ($b->{'on_track'} // ''), text => $text,
	};
}

sub _life_period_words($unit) {
	return $unit eq 'day' ? 'today' : 'this ' . $unit;
}

# ---- money ------------------------------------------------------------------
# "How much is left in my grocery budget", "am I over my grocery budget",
# "what's left of my grocery budget". The app's own budget entry is read through
# the budget calculator, and the answer is the target less what it says is spent.
sub _life_budget_answer($low) {
	return undef unless $low =~ /\bbudget\b/;
	return undef unless $low =~ /\b(?:left|remain(?:ing|s)?|over|under|much|how\s+much|what's|what\s+is|spent|spend)\b/;
	my $word;
	if ($low =~ /\b(?:in|of|for|on)\s+(?:my|our|the)\s+(.+?)\s+budget\b/) { $word = $1; }
	elsif ($low =~ /\bhow\s+much\s+(.+?)\s+budget\b/) { $word = $1; }
	elsif ($low =~ /\b(?:my|our|the)\s+(.+?)\s+budget\b/) { $word = $1; }
	elsif ($low =~ /\bbudget\s+(?:for|on)\s+(.+?)\s*[?.!]*$/) { $word = $1; }
	return undef unless defined $word;
	$word =~ s/^\s*(?:the|my|our)\s+//;
	$word =~ s/\s+$//g;
	my $r = &life_budget_remaining($word);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return {
		handled => 1, kind => 'budget', app => $r->{'app'},
		budgeted => $r->{'budgeted'}, value => $r->{'value'},
		remaining => $r->{'remaining'}, speech => $r->{'text'},
	};
}

# The remaining amount for one named budget. The word is matched against the
# apps that carry a budget setting; two apps answering to it is ambiguous.
sub life_budget_remaining($word, $meta = {}) {
	$word = '' unless defined $word;
	my $app = &_life_budget_app($word);
	return { ok => 0, error => 'I do not know a budget called ' . $word . '.' } unless length $app;
	my $label = eval { &format_name($app) } || ucfirst $app;
	my $raw = eval { &setting_grabber({ app => $app, setting => 'budget' }) } || '';
	return { ok => 0, error => 'There is no budget set for ' . $label . '.' } unless $raw =~ /\S/;
	my ($entry, $circumstance) = &_life_budget_entry($raw);
	return { ok => 0, error => 'I could not read the ' . $label . ' budget.' } unless defined $entry;
	my $now = &rightNow();
	my $b = eval { &budget_calculator({
		app => $app, circumstance => $circumstance, budget => $entry,
		ts => 'this', timestamp => $now,
	}) } || {};
	return { ok => 0, error => 'I have no reading for the ' . $label . ' budget yet.' }
		if !defined $b->{'budgeted'} || $b->{'no_data'};
	my $budgeted = (($b->{'budgeted'} // 0) + 0);
	my $value = (($b->{'value'} // 0) + 0);
	my $remaining = $budgeted - $value;
	my $money = sub {
		my $n = shift;
		my $formatted = eval { &price_formatter($n) };
		return (defined $formatted && length $formatted) ? $formatted : sprintf('%.2f', $n);
	};
	my $scope = $b->{'scope_name'} // '';
	my $period = $scope =~ /^(?:hour|day|week|month|year)$/ ? 'this ' . $scope : '';
	my $text;
	if ($remaining >= 0) {
		$text = 'You have ' . $money->($remaining) . ' left in your ' . lc($label) . ' budget' . (length $period ? ' ' . $period : '') . '.';
	}
	else {
		$text = 'You are ' . $money->(abs $remaining) . ' over your ' . lc($label) . ' budget' . (length $period ? ' ' . $period : '') . '.';
	}
	return {
		ok => 1, app => $app, label => $label, budgeted => $budgeted,
		value => $value, remaining => $remaining, scope => $scope,
		circumstance => $circumstance, text => $text,
	};
}

# The app whose budget answers to a spoken word. An exact slug or label wins; a
# word that only part of the name is accepted when it names one app alone.
sub _life_budget_app($word) {
	my $want = &_life_word_key($word);
	return '' unless length $want;
	my $rows = eval { &db_query("select distinct app from settings where setting = 'budget' and coalesce(value, '') != ''")->hashes } || [];
	my (@exact, @part);
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless length $app;
		my $label = eval { &format_name($app) } || $app;
		my $app_key = &_life_word_key($app);
		my $label_key = &_life_word_key($label);
		if ($want eq $app_key || $want eq $label_key) {
			push @exact, $app;
			next;
		}
		if ($app_key =~ /(?<![\p{L}\p{N}])$want(?![\p{L}\p{N}])/
			|| $label_key =~ /(?<![\p{L}\p{N}])$want(?![\p{L}\p{N}])/)
		{
			push @part, $app;
		}
	}
	my @match = @exact ? @exact : @part;
	return '' unless scalar @match == 1;
	return $match[0];
}

# The budget entry to read and the circumstance it names. Money (`$`) is a
# total; a measure's own word is that measure; a bare number is occurrences.
sub _life_budget_entry($raw) {
	my @entries = grep { /\S/ } split ',', ($raw // '');
	return () unless @entries;
	my $chosen;
	foreach my $entry ( @entries ) {
		my $e = $entry;
		$e =~ s/^<=|^>=//;
		if ($e =~ /^\$/) { $chosen = $entry; last; }
	}
	$chosen = $entries[0] unless defined $chosen;
	my $e = $chosen;
	$e =~ s/^<=|^>=//;
	if ($e =~ /^\$/) { return ($chosen, 'total'); }
	if ($e =~ /^[0-9.\-]+([a-zA-Z_]+)(?:\/|$)/ && length $1) { return ($chosen, lc $1); }
	return ($chosen, 'occurences');
}

# "When is rent due", "when does rent come out", "how long until rent is due",
# "what's my next rent bill". A due date comes from the payable schedules, which
# carry the next occurrence the bill run computed.
sub _life_rent_answer($low) {
	return undef unless $low =~ /\brent\b|\blease\b/;
	return undef unless $low =~ /\b(?:due|when|come\s+out|next|how\s+long|bill|payment|pay)\b/;
	return undef if $low =~ /\b(?:budget|spent|spend|left|remaining)\b/;
	my $r = &life_rent_due();
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return {
		handled => 1, kind => 'rent_due', due => $r->{'due'},
		days => $r->{'days'}, speech => $r->{'text'},
	};
}

# The next due date of the rent schedule, and how far away it is.
sub life_rent_due() {
	my $now = &rightNow();
	my $list = eval { &Manager::payable_schedules() } || [];
	my @match;
	foreach my $s ( @{$list} ) {
		next unless ref $s eq 'HASH';
		my $hay = lc(($s->{'vendor'} // '') . ' ' . ($s->{'item'} // ''));
		push @match, $s if $hay =~ /\b(?:rent|lease|landlord)\b/;
	}
	return { ok => 0, error => 'I do not have a rent schedule.' } unless @match;
	return { ok => 0, error => 'More than one schedule is called rent.', ambiguous => 1 }
		if scalar @match > 1;
	my $s = $match[0];
	return { ok => 0, error => 'The rent schedule has ended.' } if (($s->{'active'} // 'on') eq 'off' && !($s->{'next'} // 0));
	my $due = ($s->{'next'} // 0) + 0;
	if (!$due && ref $s->{'dates'} eq 'ARRAY') {
		my ($first) = sort { $a <=> $b } grep { defined $_ && $_ > $now } @{ $s->{'dates'} };
		$due = $first // 0;
	}
	if (!$due) {
		my $every = $s->{'every'} // 'monthly';
		my $anchor = (localtime(int($now / 1000)))[3];
		$due = eval { &Manager::payable_next_date($now, $every, $anchor) } || 0;
	}
	return { ok => 0, error => 'I could not read when the rent is due.' } unless $due;
	my $days = int(($due - $now) / 86400000);
	$days = 0 if $days < 0;
	my $at = localtime(int($due / 1000))->strftime('%A, %B %d, %Y');
	my $when = $days == 0 ? 'today' : $days == 1 ? 'tomorrow' : 'in ' . $days . ' days';
	my $vendor = $s->{'vendor'} // '';
	my $text = 'Rent is due on ' . $at . ', ' . $when . '.';
	$text = ucfirst(lc($vendor)) . ' rent is due on ' . $at . ', ' . $when . '.'
		if length $vendor && lc($vendor) ne 'rent';
	return {
		ok => 1, due => $due, days => $days, vendor => $vendor,
		every => ($s->{'every'} // ''), amount => ($s->{'amount'} // 0),
		text => $text,
	};
}

# ---- free and busy ----------------------------------------------------------
# "Am I free at three on Thursday", "do I have anything at three on Thursday",
# "is my Thursday at three open", "do I have a conflict at three". The day and
# the hour must both be said; a calendar event overlapping the hour is busy.
sub _life_freebusy_answer($low) {
	return undef unless $low =~ /\b(?:free|busy|open|available|conflict|anything|something)\b/;
	return undef unless $low =~ /\b(?:at|around|by)\s+(?:\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\b/;
	my ($start, $day_label) = &_life_freebusy_start($low);
	return undef unless defined $start;
	my $end = $start + 3600000;
	my $r = &life_free_busy($start, $end);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my @s = localtime(int($start / 1000));
	my $clock = &_life_clock($s[2], $s[1]);
	my $text;
	if ($r->{'busy'}) {
		my $hit = $r->{'rows'}->[0] // {};
		my $label = $hit->{'label'} // 'something';
		my @e = localtime(int(($hit->{'end'} // $end) / 1000));
		my $until = &_life_clock($e[2], $e[1]);
		$text = 'You are not free at ' . $clock . ' on ' . $day_label . '; you have '
			. $label . ' until ' . $until . '.';
	}
	else {
		$text = 'You are free at ' . $clock . ' on ' . $day_label . '.';
	}
	return {
		handled => 1, kind => 'freebusy', busy => ($r->{'busy'} ? 1 : 0),
		start => $start, end => $end, count => $r->{'count'},
		speech => $text,
	};
}

# The day and hour a free/busy question names, in the local calendar. Both are
# required: "am I free at three" is not a question about a particular day.
sub _life_freebusy_start($low) {
	my ($hour, $minute) = &_life_parse_time($low);
	return () unless defined $hour;
	my $now = &rightNow();
	my $day_start;
	my $label;
	if ($low =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tues|tue|wed|thu|thur|thurs|fri|sat)\b/) {
		my $word = $1;
		my $wday = $LIFE_WEEKDAY{$word};
		return () unless defined $wday;
		$day_start = &_life_next_weekday_ms($wday, $hour, $minute, $now);
		$label = $LIFE_WEEKDAY_NAME{$wday};
	}
	elsif ($low =~ /\btomorrow\b/) {
		$day_start = &_life_day_start($now) + 86400000 + $hour * 3600000 + $minute * 60000;
		$label = 'tomorrow';
	}
	elsif ($low =~ /\btoday\b/) {
		$day_start = &_life_day_start($now) + $hour * 3600000 + $minute * 60000;
		$label = 'today';
	}
	else {
		return ();
	}
	return ($day_start, $label);
}

# Is any calendar event overlapping [start, end)? Only the event types the agenda
# reads, and only apps this device may show.
sub life_free_busy($start, $end, $meta = {}) {
	return { ok => 0, error => 'I need a start and an end.' }
		unless defined $start && defined $end && "$start" =~ /^\d+$/ && "$end" =~ /^\d+$/ && $end > $start;
	$start += 0;
	$end += 0;
	return { ok => 0, error => 'That window is too long to check.' } if $end - $start > 86400000;
	my $now = &rightNow();
	my $device = (ref $meta eq 'HASH' ? $meta->{'chip_id'} : undef);
	my $lower = $start - 7 * 86400000;
	my $rows = eval {
		&db_query(
			'select uuid, app, type, timestamp, duration, notes from appointments where cast(timestamp as integer) < ? and cast(timestamp as integer) >= ? order by cast(timestamp as integer) asc',
			$end, $lower
		)->hashes
	} || [];
	my @busy;
	foreach my $row ( @{$rows} ) {
		my $type = $row->{'type'} // '';
		next unless $LIFE_EVENT_TYPE{$type};
		my $app = $row->{'app'} // '';
		next unless length $app;
		next if defined $device && !eval { &Manager::help_app_visible($app, $device) };
		my $from = ($row->{'timestamp'} // 0) + 0;
		my $dur = abs(($row->{'duration'} // 0) + 0);
		my $to = $dur ? $from + $dur
			: ($type eq 'start' || $type eq 'record') ? ($now > $from ? $now : $from + 3600000)
			: $from;
		next unless $to > $from;
		my $lo = $from > $start ? $from : $start;
		my $hi = $to < $end ? $to : $end;
		next unless $hi > $lo;
		my $label = &_life_cut($row->{'notes'} // '', 80);
		$label = eval { &format_name($app) } || $app unless length $label;
		push @busy, {
			uuid => $row->{'uuid'}, app => $app, label => $label,
			start => $from, end => $to, type => $type,
		};
	}
	my $count = scalar @busy;
	return {
		ok => 1, busy => ($count ? 1 : 0), count => $count,
		rows => \@busy, start => $start, end => $end,
		text => $count
			? 'You have ' . $busy[0]->{'label'} . ' then.'
			: 'You are free then.',
	};
}

# ---- birthdays --------------------------------------------------------------
# "Whose birthday is coming up", "who has a birthday soon", "any birthdays this
# month", "whose birthday is next". The saved directory and each person's own
# Birthday setting are read, and only the anniversaries inside the window count.
sub _life_birthday_answer($low) {
	return undef unless $low =~ /\bbirthdays?\b/;
	return undef unless $low =~ /\b(?:whose|who|who's|any|coming|upcoming|soon|next|when|this\s+month|this\s+week)\b/;
	my $days = $low =~ /\bnext\b/ && $low !~ /\bthis\s+(?:week|month)\b/ ? 366 : 60;
	if ($low =~ /\bthis\s+week\b/) { $days = 7; }
	elsif ($low =~ /\bthis\s+month\b/) {
		my $now = &rightNow();
		my @lt = localtime(int($now / 1000));
		my $end = POSIX::mktime(0, 0, 0, 1, $lt[4] + 1, $lt[5]) * 1000;
		$days = int(($end - $now) / 86400000) + 1;
	}
	my $r = &life_birthdays($days);
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'birthday', count => $r->{'count'}, window => $days, speech => $r->{'text'} };
}

# The birthdays inside the next $days days, soonest first.
sub life_birthdays($days = 30, $now = undef) {
	$now = &rightNow() unless defined $now;
	$days = 30 unless defined $days && "$days" =~ /^\d+$/;
	$days = 366 if $days > 366;
	$days = 1 if $days < 1;
	my $dir = eval { &birthday_directory() } || {};
	return { ok => 0, error => 'I do not have any birthdays saved.' } unless ref $dir eq 'HASH' && scalar keys %{$dir};
	my $today = &_life_day_start($now);
	my $limit = $today + $days * 86400000;
	my @rows;
	foreach my $name ( keys %{$dir} ) {
		my $when = &_life_next_birthday($dir->{$name}, $today, $now);
		next unless defined $when;
		my $at = &_life_day_start($when);
		next if $at < $today || $at >= $limit;
		my $label = eval { &format_name($name) } || join(' ', map { ucfirst } split / /, $name);
		push @rows, {
			name => $label, when => $at,
			days => int(($at - $today) / 86400000),
			date => localtime(int($at / 1000))->strftime('%A, %B %d'),
		};
	}
	return { ok => 0, error => 'No birthdays are coming up.' } unless @rows;
	@rows = sort { $a->{'when'} <=> $b->{'when'} || $a->{'name'} cmp $b->{'name'} } @rows;
	my @said = map {
		$_->{'name'} . ' on ' . $_->{'date'}
			. ($_->{'days'} == 0 ? ' (today)' : $_->{'days'} == 1 ? ' (tomorrow)' : ' (in ' . $_->{'days'} . ' days)')
	} @rows;
	my $text = @rows == 1
		? ($rows[0]->{'name'} . "'s birthday is on " . $rows[0]->{'date'}
			. ($rows[0]->{'days'} == 0 ? ', today.' : $rows[0]->{'days'} == 1 ? ', tomorrow.' : ', in ' . $rows[0]->{'days'} . ' days.'))
		: ('Upcoming birthdays: ' . &_life_list(@said) . '.');
	return { ok => 1, count => scalar @rows, rows => \@rows, text => $text };
}

# The next anniversary of a saved "Name = date" line, starting today.
sub _life_next_birthday($date_text, $today, $now) {
	$date_text = '' unless defined $date_text;
	my $parsed = eval { &resolve_when($date_text, $now) };
	if (!defined $parsed) {
		my @lt = localtime(int($today / 1000));
		my $guess = eval { timelocal(0, 0, 0, 1, 0, $lt[5]) };
		return undef unless defined $guess;
		$parsed = $guess * 1000;
	}
	my @b = localtime(int($parsed / 1000));
	my @t = localtime(int($today / 1000));
	my $candidate = eval { POSIX::mktime(0, 0, 0, $b[3], $b[4], $t[5]) };
	return undef unless defined $candidate;
	$candidate *= 1000;
	if ($candidate < $today) {
		$candidate = eval { POSIX::mktime(0, 0, 0, $b[3], $b[4], $t[5] + 1) };
		return undef unless defined $candidate;
		$candidate *= 1000;
	}
	return $candidate;
}

# ---- clock and day arithmetic ----------------------------------------------
sub _life_day_start($ms) {
	# The day starts on the person's clock, not the box's UTC (see period_bounds).
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my @lt = localtime(int(($ms // &rightNow()) / 1000));
	my $start = eval { timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) };
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return defined $start ? $start * 1000 : int(($ms // &rightNow()) / 86400000) * 86400000;
}

# A spoken day or moment as milliseconds: a number passes through, the day words
# are the local day at noon, and a weekday is the coming one.
sub _life_date_ms($date, $now) {
	$now = &rightNow() unless defined $now;
	return 0 + $date if defined $date && "$date" =~ /^\d{9,}$/;
	my $low = &_life_flat($date);
	return undef unless length $low;
	if ($low =~ /\byesterday\b/) { return &_life_day_start($now) - 86400000 + 12 * 3600000; }
	if ($low =~ /\btoday\b/) { return &_life_day_start($now) + 12 * 3600000; }
	if ($low =~ /\btomorrow\b/) { return &_life_day_start($now) + 86400000 + 12 * 3600000; }
	if ($low =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tues|tue|wed|thu|thur|thurs|fri|sat)\b/) {
		my $wday = $LIFE_WEEKDAY{$1};
		return undef unless defined $wday;
		my @lt = localtime(int($now / 1000));
		my $delta = ($wday - $lt[6] + 7) % 7;
		$delta = 7 if $delta == 0;
		return &_life_day_start($now) + $delta * 86400000 + 12 * 3600000;
	}
	return undef;
}

# The coming weekday at a clock time; today counts when the time is still ahead.
sub _life_next_weekday_ms($wday, $hour, $minute, $now) {
	my @lt = localtime(int($now / 1000));
	my $delta = ($wday - $lt[6] + 7) % 7;
	my $candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3] + $delta, $lt[4], $lt[5]) };
	return undef unless defined $candidate;
	$candidate *= 1000;
	if ($delta == 0 && $candidate <= $now) {
		$candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3] + 7, $lt[4], $lt[5]) };
		return undef unless defined $candidate;
		$candidate *= 1000;
	}
	return $candidate;
}

# The next clock time today or up to $step days ahead.
sub _life_next_clock_ms($hour, $minute, $now, $step) {
	$step = 1 unless $step;
	my @lt = localtime(int($now / 1000));
	my $candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3], $lt[4], $lt[5]) };
	return undef unless defined $candidate;
	$candidate *= 1000;
	$candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3] + $step, $lt[4], $lt[5]) } * 1000
		if $candidate <= $now;
	return $candidate;
}

# The next occurrence of a day-of-month at a clock time.
sub _life_next_month_ms($hour, $minute, $now) {
	my @lt = localtime(int($now / 1000));
	my $candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3], $lt[4], $lt[5]) };
	return undef unless defined $candidate;
	$candidate *= 1000;
	$candidate = eval { POSIX::mktime(0, $minute, $hour, $lt[3], $lt[4] + 1, $lt[5]) } * 1000
		if $candidate <= $now;
	return $candidate;
}

# A clock hour and minute as a person says them: 9am, 3:30pm.
sub _life_clock($hour, $minute) {
	$hour = 0 unless defined $hour;
	$minute = 0 unless defined $minute;
	my $suffix = $hour >= 12 ? 'pm' : 'am';
	my $h = $hour % 12;
	$h = 12 unless $h;
	return $h . ':' . sprintf('%02d', $minute) . $suffix if $minute;
	return $h . $suffix;
}

# A clock time in the words. A bare hour reads as the afternoon from one to six,
# as the morning from seven to eleven, and noon at twelve.
sub _life_parse_time($low) {
	my $hour;
	my $minute = 0;
	my $ap = '';
	if ($low =~ /\b(?:at|around|about|by)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\b/) {
		($hour, $minute, $ap) = ($1 + 0, ($2 // 0) + 0, ($3 // ''));
	}
	elsif ($low =~ /\b(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b/) {
		($hour, $minute, $ap) = ($1 + 0, ($2 // 0) + 0, $3);
	}
	elsif ($low =~ /\b(?:at|around|about|by)\s+(one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?:\s+o'?clock)?\s*(am|pm)?\b/) {
		($hour, $ap) = ($LIFE_NUMBER_WORD{$1}, ($2 // ''));
	}
	else {
		return ();
	}
	return () unless defined $hour;
	if (lc($ap) eq 'pm' && $hour < 12) { $hour += 12; }
	elsif (lc($ap) eq 'am' && $hour == 12) { $hour = 0; }
	elsif (!length $ap && $hour >= 1 && $hour <= 6) { $hour += 12; }
	$hour = 12 if !length $ap && $hour == 12;
	return () if $hour < 0 || $hour > 23;
	return ($hour, $minute);
}

# A moment said the way the answer uses it: today, yesterday, tomorrow, or the
# weekday and date.
sub _life_day_label($ms, $now) {
	$now = &rightNow() unless defined $now;
	my $day = &_life_day_start($ms);
	my $today = &_life_day_start($now);
	return 'today' if $day == $today;
	return 'yesterday' if $day == $today - 86400000;
	return 'tomorrow' if $day == $today + 86400000;
	return localtime(int($day / 1000))->strftime('%A, %B %d, %Y');
}

1;
