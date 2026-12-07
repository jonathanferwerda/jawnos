package subs;

# A per-show subtitle glossary: the canonical spelling of the names whisper is
# likely to mishear (Worf, not Wolf; Riker, not Rieker), kept in a small visible
# text file beside the episodes so the engine can rewrite a transcript's cue
# text as it is produced. The file is the cache: the first call for a folder
# asks the model once and writes it, and every later episode in that season
# reads the same file.
#
# What the model is allowed to see, and the only thing it ever sees: the show's
# folder name, the names of its episode files, and an optional short sample of
# subtitle text that is already on disk (for capitalised names). Audio and
# video are never read, encoded or sent. With no_ai the module makes no network
# call at all and writes a useful prompt-only glossary instead.
#
# The file format is deliberately plain, so a person can correct a mapping:
#
#   # JawnOS subtitle glossary
#   prompt: Star Trek: The Next Generation. Captain Jean-Luc Picard, ...
#   Wolf => Worf
#   Rieker => Riker
#
# `prompt:` is the one-line context handed to the transcription model. Every
# other non-comment line is a case-sensitive, whole-word replacement applied to
# cue text only: headers, cue timestamps, cue identifiers, NOTES and styling
# blocks are left exactly as they are.

use strict;
use warnings;
use feature 'signatures';
use feature 'unicode_strings';

use Encode qw(decode encode);
use File::Basename qw(basename dirname);
use JSON::PP ();

# The files a show folder may hold. Only these names seed the model; the
# glossary itself and the sidecars are deliberately not episodes.
our %subtitle_glossary_video_ext = map { $_ => 1 } qw(
	mp4 mkv webm m4v avi mov mpg mpeg ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob
);

# A conservative stoplist: only words that are never a character's name in a
# show glossary. "wolf" is deliberately absent - a show may have a Wolf - so
# this blocks grammar, not vocabulary. It is consulted only for a generated
# glossary; a person may map anything by hand.
our %subtitle_glossary_stopword = map { $_ => 1 } qw(
	a an and are as at be been but by can could did do does for from had has
	have he her his i if in into is it its may might must my no not of on or
	our shall she should so than that the their them then there these they
	this those to us very was we were what when where which who will with
	would you your
);

# <folder>/subtitles.glossary. The folder is used as a path component, so it
# stays exactly as the caller gave it (spaces and all); no shell is involved.
sub subtitle_glossary_path($folder) {
	return '' unless defined $folder && !ref $folder && length $folder;
	my $dir = $folder;
	$dir =~ s{/+\z}{} if length $dir > 1 && $dir ne '/';
	$dir = '.' if $dir eq '';
	return $dir . '/subtitles.glossary';
}

# One field of the file as a single clean line: no newlines, no runs of space,
# no surrounding whitespace. Values are capped by the caller where it matters.
sub _subtitle_glossary_text($value) {
	return '' unless defined $value && !ref $value;
	my $text = "$value";
	$text =~ s/[\r\n\t]+/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

# Read the file format. Comments and blank lines are ignored, `prompt:` may
# appear once (or a few times, joined), and every `wrong => right` pair becomes
# a replacement. Empty keys/values and identity mappings are dropped, so a
# half-edited file is still safe. Returns a plain hash.
sub subtitle_glossary_parse($text) {
	my $prompt = '';
	my %replacements;
	$text = '' unless defined $text && !ref $text;
	$text =~ s/\A\x{feff}//;
	for my $line (split /\n/, $text, -1) {
		my $bare = $line;
		$bare =~ s/\r\z//;
		next if $bare =~ /^\s*(?:#|$)/;
		if ($bare =~ /^\s*prompt\s*:\s*(.*)$/i) {
			my $part = _subtitle_glossary_text($1);
			next unless length $part;
			$prompt = length $prompt ? "$prompt $part" : $part;
			next;
		}
		next unless $bare =~ /=>/;
		my ($key, $value) = split /\s*=>\s*/, $bare, 2;
		$key   = _subtitle_glossary_text($key);
		$value = _subtitle_glossary_text($value);
		next unless length $key && length $value;
		next if $key eq $value;
		$replacements{$key} = $value;
	}
	$prompt = substr($prompt, 0, 1200) if length $prompt > 1200;
	return { prompt => $prompt, replacements => \%replacements };
}

# The canonical file text for a glossary hash. Sorted keys make the file stable
# across a rewrite; the header still invites a person to edit it.
sub subtitle_glossary_file_text($glossary) {
	my $clean = _subtitle_glossary_normalize($glossary, 0);
	my $out = "# JawnOS subtitle glossary\n";
	$out .= "# One \"wrong => right\" per line. Lines starting with # are comments.\n";
	$out .= 'prompt: ' . $clean->{'prompt'} . "\n";
	my @keys = sort keys %{ $clean->{'replacements'} };
	if (@keys) {
		$out .= "\n";
		$out .= $_ . ' => ' . $clean->{'replacements'}->{$_} . "\n" for @keys;
	}
	return $out;
}

# Coerce anything shaped like a glossary into the two fields the caller relies
# on. `strict` is the generated path: it applies the stoplist and the 40-pair
# cap. The by-hand path is lenient beyond dropping empty/identity pairs.
sub _subtitle_glossary_normalize($glossary, $strict) {
	my $source = (defined $glossary && ref $glossary eq 'HASH') ? $glossary : {};
	my $prompt = _subtitle_glossary_text($source->{'prompt'});
	$prompt = substr($prompt, 0, 1200) if length $prompt > 1200;

	my $raw = (ref $source->{'replacements'} eq 'HASH') ? $source->{'replacements'} : {};
	my %replacements;
	for my $key (sort keys %{$raw}) {
		next unless defined $key && !ref $key;
		my $from = _subtitle_glossary_text($key);
		my $to   = _subtitle_glossary_text($raw->{$key});
		next unless length $from && length $to;
		next if $from eq $to;
		# A key containing the file's own separator would break the round trip.
		$from =~ s/\s*=>\s*/ /g;
		$from = _subtitle_glossary_text($from);
		next unless length $from;
		$from = substr($from, 0, 80);
		$to   = substr($to, 0, 80);
		next if $strict && $subtitle_glossary_stopword{lc $from};
		$replacements{$from} = $to;
	}
	if ($strict) {
		my @keys = sort keys %replacements;
		@keys = @keys[0 .. 39] if @keys > 40;
		%replacements = map { $_ => $replacements{$_} } @keys;
	}
	return { prompt => $prompt, replacements => \%replacements };
}

# Read a folder's glossary without ever creating one. A missing file is a
# normal `none` answer, not an error; an unreadable file reports the sentence
# the caller can show. Never touches the network.
sub subtitle_glossary_read($folder) {
	my $path = subtitle_glossary_path($folder);
	my $none = {
		prompt => '', replacements => {}, path => $path,
		source => 'none', error => '',
	};
	return { %{$none}, error => 'no folder given' } unless length $path;
	return $none unless -e $path;

	my $bytes;
	my $fh;
	unless (open($fh, '<:raw', $path)) {
		my $error = $!;
		return { %{$none}, error => 'the glossary could not be read: ' . $error };
	}
	{
		local $/;
		$bytes = <$fh>;
	}
	close($fh);
	$bytes = '' unless defined $bytes;

	my $text = eval { decode('UTF-8', $bytes) };
	return { %{$none}, error => 'the glossary is not valid UTF-8' }
		if !defined $text || $@;

	my $parsed = subtitle_glossary_parse($text);
	return {
		prompt       => $parsed->{'prompt'},
		replacements => $parsed->{'replacements'},
		path         => $path,
		source       => 'file',
		error        => '',
	};
}

# Write the glossary atomically: a temp file in the show folder is renamed over
# the target, so an interrupted write cannot leave a torn file for the next
# episode. Returns (1, '') or (0, sentence).
sub _subtitle_glossary_write($path, $glossary) {
	return (0, 'no glossary path') unless defined $path && length $path;
	my $dir = dirname($path);
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
		return (0, 'the show folder does not exist') unless -d $dir;
	}

	my $bytes = encode('UTF-8', subtitle_glossary_file_text($glossary));
	my $tmp = $path . '.tmp.' . $$ . '.' . int(rand(1_000_000));
	my $wrote = eval {
		open(my $fh, '>:raw', $tmp) or die "open: $!";
		print {$fh} $bytes or die "write: $!";
		close($fh) or die "close: $!";
		rename($tmp, $path) or die "rename: $!";
		1;
	};
	unless ($wrote) {
		my $error = $@ || 'unknown error';
		$error =~ s/\s+\z//;
		unlink($tmp);
		return (0, 'the glossary could not be written: ' . $error);
	}
	return (1, '');
}

# A model reply as a JSON object. It strips a markdown fence and, defensively,
# falls back to the first braced object when a model wrapped JSON in prose.
sub _subtitle_glossary_decode_json($reply) {
	return undef unless defined $reply && !ref $reply && length $reply;
	my $text = $reply;
	$text =~ s/\A\s*```(?:json)?\s*//i;
	$text =~ s/\s*```\s*\z//;
	$text =~ s/^\s+|\s+$//g;
	my $parsed = eval { JSON::PP->new->decode($text) };
	return $parsed if ref $parsed eq 'HASH';
	if ($text =~ /(\{.*\})/s) {
		$parsed = eval { JSON::PP->new->decode($1) };
		return $parsed if ref $parsed eq 'HASH';
	}
	return undef;
}

# The title a show folder implies. A season folder ("Season 1", "S02") borrows
# its parent's name; a folder that carries the season/episode token in its own
# name loses that token. Dots and underscores are read as spaces so a release
# name is still a readable show title.
sub _subtitle_glossary_show_title($name, $parent) {
	my $clean = sub {
		my $text = defined $_[0] ? $_[0] : '';
		$text =~ s/[._]+/ /g;
		$text =~ s/[\[\{][^\]\}]*[\]\}]//g;
		$text =~ s/\((?:19|20)\d\d\)//g;
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		return $text;
	};
	my $folder = $clean->($name);
	my $up     = $clean->($parent);
	my $title  = $folder;
	if ($folder =~ /^(?:season|series|s)\s*\d+\b/i) {
		$title = $up if length $up;
	}
	$title = $up if !length $title;
	$title =~ s/\s+\bS\d{1,2}(?:E\d{1,3})?\b.*\z//i;
	$title =~ s/\s+\b(?:Season|Series)\s*\d+\b.*\z//i;
	$title =~ s/\s+-\s*\z//;
	$title =~ s/^\s+|\s+$//g;
	return length $title ? $title : 'subtitles';
}

# The direct episode files of the show folder, as readable labels. A show is a
# folder of episodes; a subfolder is not walked, so a season never samples a
# whole library.
sub _subtitle_glossary_episode_names($folder) {
	return () unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return ();
	my @labels;
	while (defined(my $name = readdir($dh))) {
		next if $name eq '.' || $name eq '..' || $name =~ /\A\./;
		my ($ext) = $name =~ /\.([^.]+)\z/;
		next unless defined $ext && $subtitle_glossary_video_ext{lc $ext};
		my $path = $folder . '/' . $name;
		next unless -f $path;
		my $label = $name;
		$label =~ s/\.[^.]+$//;
		$label =~ s/[._]+/ /g;
		$label =~ s/\s+/ /g;
		$label =~ s/^\s+|\s+$//g;
		push @labels, $label if length $label;
	}
	closedir($dh);
	@labels = sort @labels;
	@labels = @labels[0 .. 39] if @labels > 40;
	return @labels;
}

# Capitalised runs in the subtitle text already on disk, for the model to use
# as evidence. Only a short sample is read (8 KB across the first sidecars),
# and only the names are kept. This is the one optional text sample mentioned
# in the privacy note; audio and video are never opened.
sub _subtitle_glossary_sample_names($folder) {
	return () unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return ();
	my @samples = sort grep { /\.(?:vtt|srt)\z/i } readdir($dh);
	closedir($dh);

	my %seen;
	my $budget = 8000;
	for my $name (@samples) {
		last if $budget <= 0;
		my $path = $folder . '/' . $name;
		next unless -f $path;
		open(my $fh, '<:raw', $path) or next;
		my $bytes = '';
		read($fh, $bytes, 4000);
		close($fh);
		next unless length $bytes;
		$budget -= length $bytes;
		my $text = eval { decode('UTF-8', $bytes) };
		next unless defined $text && length $text;
		$text =~ s/\A\x{feff}//;
		for my $line (split /\n/, $text) {
			next if $line =~ /^\s*(?:WEBVTT|NOTE|STYLE|REGION)\b/i;
			next if $line =~ /-->/;
			while ($line =~ /\b(\p{Lu}\p{Ll}+(?:\s+\p{Lu}\p{Ll}+){0,2})\b/g) {
				my $name = $1;
				next if $name =~ /^(?:WEBVTT|NOTE|STYLE|REGION)$/;
				$seen{$name} = 1;
			}
		}
	}
	my @names = sort keys %seen;
	@names = @names[0 .. 29] if @names > 30;
	return @names;
}

# Everything the model is told, and nothing else.
sub _subtitle_glossary_seed($folder) {
	my $name   = basename($folder);
	my $parent = dirname($folder);
	$parent = '' if $parent eq '.' || $parent eq $folder;
	my $title = _subtitle_glossary_show_title($name, $parent);
	my @episodes = _subtitle_glossary_episode_names($folder);
	my @names    = _subtitle_glossary_sample_names($folder);
	return {
		title    => $title,
		folder   => $name,
		parent   => $parent,
		episodes => \@episodes,
		names    => \@names,
	};
}

# Build (or read) a folder's glossary. With no file, the model is asked once to
# answer strict JSON `{"prompt":"...","replacements":{"wrong":"right"}}`; that
# answer is validated and written. If the model is unavailable or fails, a
# prompt-only glossary is still written, so the next run has a file to read and
# a person has something to edit. `no_ai` skips the model entirely (no network).
#
# Returns { ok, prompt, replacements, path, source, error } plus ai/fallback
# flags. A fallback from an attempted-and-failed model is ok => 0 with the
# error; a deliberate no_ai fallback is ok => 1.
sub subtitle_glossary_generate($folder, $opts) {
	$opts = {} unless defined $opts && ref $opts eq 'HASH';
	my $path = subtitle_glossary_path($folder);
	unless (length $path) {
		return {
			ok => 0, source => 'none', path => '',
			prompt => '', replacements => {}, error => 'no folder given',
		};
	}

	if (!$opts->{'force'} && -e $path) {
		my $read = subtitle_glossary_read($folder);
		return { %{$read}, ok => 1 } unless length $read->{'error'};
		# An unreadable file is rebuilt below rather than handed back.
	}

	my $seed = _subtitle_glossary_seed($folder);
	my $prompt       = $seed->{'title'};
	my $replacements = {};
	my ($ok, $error, $ai) = (0, '', 0);

	if ($opts->{'no_ai'}) {
		$ok = 1;
	}
	else {
		my $episode_list = join("\n", map { '- ' . $_ } @{ $seed->{'episodes'} });
		my $sample = '';
		if (@{ $seed->{'names'} }) {
			$sample = 'Names seen in existing subtitle text: '
				. join(', ', @{ $seed->{'names'} }) . "\n";
		}
		my $system = 'You maintain a subtitle spelling glossary for one television show. '
			. 'Whisper mishears proper names; map each likely ASR or phonetic misspelling to the canonical spelling. '
			. 'Use only names you are confident belong to this show. '
			. 'Answer with strict JSON only, no prose and no markdown.';
		my $ask = 'Show: ' . $seed->{'title'} . "\n"
			. 'Folder: ' . $seed->{'folder'} . "\n"
			. (length $seed->{'parent'} ? 'Parent folder: ' . $seed->{'parent'} . "\n" : '')
			. "Episodes:\n" . ($episode_list ne '' ? $episode_list : '- (none listed)') . "\n"
			. $sample
			. 'For each main character, give the canonical spelling and add 1-3 likely ASR or phonetic misspellings to the replacement map '
			. '(e.g. Worf: Wolf; Riker: Ryker, Reiker, riker; Geordi: Jordi). '
			. 'Include lowercase variants when the recogniser commonly lowercases a name, and use the existing subtitle names as evidence. '
			. 'Return ONLY JSON: {"prompt":"one or two sentences naming the show and its main characters with their canonical spellings","replacements":{"a likely ASR misspelling":"the canonical spelling"}}. '
			. 'Keep the prompt at or under 1200 characters and the replacements at or under 40; '
			. 'an empty replacements object is still allowed if the model is unsure.';

		$@ = '';
		my ($reply, $chat_error) = eval {
			&subs::ai_chat_role(
				'chatbot_model',
				[
					{ role => 'system', content => $system },
					{ role => 'user',   content => $ask },
				],
				undef,
			);
		};
		$chat_error = $@ if !defined $chat_error && length $@;
		my $parsed = _subtitle_glossary_decode_json($reply);
		if (ref $parsed eq 'HASH' && ref $parsed->{'replacements'} eq 'HASH') {
			my $clean = _subtitle_glossary_normalize($parsed, 1);
			$prompt       = $clean->{'prompt'} if length $clean->{'prompt'};
			$replacements = $clean->{'replacements'};
			$ok  = 1;
			$ai  = 1;
		}
		else {
			$error = (defined $chat_error && length $chat_error)
				? $chat_error
				: 'the model did not answer with a glossary';
		}
	}

	$prompt = _subtitle_glossary_text($prompt);
	$prompt = $seed->{'title'} unless length $prompt;
	$prompt = 'subtitles' unless length $prompt;
	$prompt = substr($prompt, 0, 1200) if length $prompt > 1200;

	my $glossary = { prompt => $prompt, replacements => $replacements };
	my ($wrote, $write_error) = _subtitle_glossary_write($path, $glossary);
	unless ($wrote) {
		return {
			ok => 0, source => 'none', path => $path,
			prompt => $prompt, replacements => $replacements,
			ai => $ai, fallback => ($ai ? 0 : 1), error => $write_error,
		};
	}

	return {
		ok           => $ok ? 1 : 0,
		source       => 'generated',
		path         => $path,
		prompt       => $prompt,
		replacements => $replacements,
		ai           => $ai,
		fallback     => ($ai ? 0 : 1),
		error        => $error,
	};
}

# Read or generate, for a caller that just wants the glossary. The file is the
# cache: the first call for a season writes it (one model call), every later
# call reads it. Returns the same shape the engine consumes.
sub subtitle_glossary_for($folder) {
	my $path = subtitle_glossary_path($folder);
	unless (length $path) {
		return {
			prompt => '', replacements => {}, path => '',
			source => 'none', error => 'no folder given',
		};
	}
	return subtitle_glossary_read($folder) if -e $path;

	my $generated = subtitle_glossary_generate($folder, {});
	return {
		prompt       => $generated->{'prompt'} || '',
		replacements => $generated->{'replacements'} || {},
		path         => $generated->{'path'} || $path,
		source       => $generated->{'source'} || 'generated',
		error        => $generated->{'error'} || '',
	};
}

# Rewrite only cue text. WEBVTT headers and metadata, cue identifiers, cue
# timestamp lines, blank lines and NOTE/STYLE/REGION blocks are preserved
# byte-for-byte (apart from the line endings the caller passed in). Matching is
# case-sensitive and whole-word, and every key is replaced in one pass, so one
# replacement cannot feed another. No glossary means the text is returned
# unchanged, and applying never generates a glossary or touches the network.
sub subtitle_glossary_apply($folder, $text) {
	return $text unless defined $text && !ref $text && length $text;
	my $read = subtitle_glossary_read($folder);
	my $replacements = $read->{'replacements'};
	return $text unless ref $replacements eq 'HASH' && scalar keys %{$replacements};

	my @keys = sort {
		length($b) <=> length($a) || $a cmp $b
	} keys %{$replacements};
	my $alternation = join '|', map { quotemeta } @keys;
	my $pattern = qr/(?<![\p{L}\p{N}_])(?:$alternation)(?![\p{L}\p{N}_])/;

	my @lines = split /\n/, $text, -1;
	my $block = '';
	for my $i (0 .. $#lines) {
		my $line = $lines[$i];
		my $bare = $line;
		$bare =~ s/\r\z//;
		if ($bare =~ /^\s*$/) { $block = ''; next; }
		if ($bare =~ /^WEBVTT\b/i) { $block = 'header'; next; }
		if ($bare =~ /^(NOTE|STYLE|REGION)\b/i) { $block = uc $1; next; }
		# A timestamp always ends the header or a malformed block.
		if ($block eq 'header' && $bare =~ /-->/) { $block = ''; next; }
		next if $block;
		next if $bare =~ /-->/;
		# The cue identifier is the line just before a timestamp.
		my $next = $i < $#lines ? $lines[$i + 1] : '';
		next if $next =~ /-->/;
		$lines[$i] =~ s/$pattern/$replacements->{$&}/ge;
	}
	return join "\n", @lines;
}

1;
