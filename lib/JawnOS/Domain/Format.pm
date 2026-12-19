package subs;

# Format: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Cwd qw(abs_path);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Sereal::Decoder qw(decode_sereal);
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our %M;
our %Y;
our $device;
our %m;
our %time_abbrev_ms;

# SQLite hands text back as bytes (the handle is not in unicode mode). NFC and
# every other character operation would read a UTF-8 byte string as Latin-1, so
# a name with an apostrophe displayed as "Iâ€™ll" and grew another mojibake layer
# every time it was saved. Decode a byte string once. An invalid sequence is
# left alone, which keeps a legacy Latin-1 name readable rather than mangling it.
sub text_chars {
	my ($text) = @_;
	return '' unless defined $text;
	return $text if utf8::is_utf8($text);
	require Encode;
	my $decoded = eval { Encode::decode('UTF-8', $text, Encode::FB_CROAK) };
	return defined $decoded ? $decoded : $text;
}

# The soft keyboard's fiat marks. They live here, in a use utf8 file, rather
# than as literals in the template: a template can be compiled as Latin-1, and
# encode_json then writes Â£ instead of £ for every key. The crypto symbols come
# from @crypto_asset_list (also a use utf8 table) at the call site.
sub kb_symbol_map {
	return {
		'€' => 'EUR',
		'£' => 'GBP',
		'¥' => 'JPY',
		'₹' => 'INR',
		'₽' => 'RUB',
		'₩' => 'KRW',
		'₺' => 'TRY',
	};
}

# A stored key longer than this is corruption, not a name: settings_orphans.pl
# applies the same 100-character rule to quarantine a mojibake cascade. NFC is
# superlinear on such a key (a 1.5 MB key cost 75 seconds on the tablet), so a
# formatter must bound the string before it normalizes it.
our $NAME_LIMIT = 100;

sub name_overlong($name) {
	return 0 unless defined $name && length $name;
	return length($name) > $NAME_LIMIT ? 1 : 0;
}

sub format_name {
	my $name = shift || "";
	$name = &text_chars($name);
	$name = substr($name, 0, $NAME_LIMIT) if &name_overlong($name);
	# Work on characters, not bytes: a name in Chinese, Arabic or French must
	# keep its letters. The DB and JSON layers hand us decoded strings; NFC makes
	# a composed and a decomposed spelling read the same.
	$name = NFC($name);
	my $fname = lc $name;
	# the one misspelling the code has carried since the start: the stored key is
	# 'occurences', the name a person reads is spelled right
	$fname = 'occurrences' if $fname eq 'occurences';
	$fname =~ s/_/ /g;
	my @fname = grep { length } split /\s+/, $fname;
	foreach my $f (@fname) {
		my @f = split //, $f;
		$f[0] = uc $f[0] if scalar @f;
		$f = join '', @f;
	}
	return join ' ', @fname;
}

# Model rows in the order a chooser should read them: alphabetical by the name the
# user sees. Kept as a routine rather than a `sort { $a->{'name'} }` in a template
# because Mojo extracts a template's stash keys into lexicals, so a template whose
# stash holds `a` (the app name) would sort the app name instead of the rows
# (the same trap written up in templates/configure/packaging.html.ep).
sub models_by_name {
	return sort { &format_name($a->{'name'}) cmp &format_name($b->{'name'}) } @_;
}

sub unformat_name {
	my $name = shift;
	$name = '' unless defined $name;
	$name = &text_chars($name);
	# Every printable character is allowed in a name. Only invisible control
	# characters are dropped; spaces and runs of underscores become one
	# underscore so the key has a stable shape. The key is stored exactly this
	# way, and subs::path_name() makes a filesystem-safe component from it.
	$name = NFC($name);
	$name =~ s/[\x00-\x1f\x7f]+//g;
	# A straight apostrophe is the one character that would also terminate a
	# JavaScript string or a SQL literal in the hundreds of hand-built snippets
	# that name an app. Keep the mark but use the typographic form: it looks the
	# same, is safe everywhere, and still sorts and matches as itself.
	$name =~ s/'/’/g;
	$name =~ s/"/”/g;
	my $fname = lc $name;
	my $double_start = 0;
	if ($fname =~ /^__/) {
		$double_start = 1;
	}
	$fname =~ s/\s+/_/g;
	$fname =~ s/_+/_/g;
	$fname =~ s/^_+|_+$//g;
	$fname = '__' . $fname if $double_start;
	return $fname;
}

# The filesystem form of a name. App names are keys first: they may contain
# slashes, colons, semicolons, quotes and anything else a person can type. A
# file or folder cannot take all of those safely, and a shell command must not
# see them either, so this percent-encodes every byte that is not a letter,
# mark, number or one of . _ -. Letters of any script stay as themselves, so an
# existing café/中文 folder keeps its name. The encoding is injective, so two
# distinct keys never share a folder.
# Is a path really inside a directory? Both sides are resolved (symlinks and
# .. included) before the comparison, so a link inside the root cannot point
# out of it and a missing path is never accepted. Used by the routes that read
# or restore a file named by a caller.
sub path_is_within {
	my ($path, $root) = @_;
	return 0 unless defined $path && defined $root && length $path && length $root;
	return 0 unless -e $path;
	my $real = abs_path($path);
	my $base = abs_path($root);
	return 0 unless defined $real && defined $base;
	return 1 if $real eq $base;
	return index($real, $base . '/') == 0 ? 1 : 0;
}

# Is a path inside one of these roots, even though it does not exist yet? Used
# before a create or a save, where path_is_within's -e test cannot apply. A `..`
# component is refused outright, and the path must be absolute and name the root
# or a child of it. Symlinks inside a root are not resolved here; callers that
# write should also keep the tree free of links they did not make.
sub path_is_under {
	my ($path, @roots) = @_;
	return 0 unless defined $path && length $path && $path =~ m{\A/};
	return 0 if $path =~ m{(?:\A|/)\.\.(?:/|\z)};
	$path =~ s{/+}{/}g;
	$path =~ s{/\z}{};
	foreach my $root ( @roots ) {
		next unless defined $root && length $root;
		my $r = $root;
		$r =~ s{/+}{/}g;
		$r =~ s{/\z}{};
		next unless length $r;
		return 1 if $path eq $r || index($path, $r . '/') == 0;
	}
	return 0;
}

# A path the manager may read and serve: this house's home, its archive drive,
# the phone's shared store, or the temp directory. The archive drive is a house
# root too: on the machine that holds it, Music, Gallery and video thumbnails
# live there, so a request naming that path is still the house's own media. The
# file must exist, and path_is_within resolves symlinks, so a link inside a root
# cannot point out of it. The optional second argument is for a read that must
# look for a file another machine kept: the path does not exist here yet, so
# path_is_under (which does not require it) checks the roots instead.
sub media_path_allowed {
	my ($path, $allow_missing) = @_;
	return 0 unless defined $path && length $path;
	my $archive = &subs::archive_root();
	my @roots = grep { defined && length } (&subs::home('~'), $archive, $gb::tmp_dir, '/sdcard', '/storage');
	return &subs::path_is_under($path, @roots) ? 1 : 0 if $allow_missing;
	foreach my $root ( @roots ) {
		return 1 if &subs::path_is_within($path, $root);
	}
	return 0;
}

# A media path the manager can answer with a picture: the file exists and holds
# more than a container header. A broken sync left one-, three- and 22-byte
# fragments in the media paths, and every reader of such a file fails. Callers
# that list media (the Travel strip, the Gallery's near view) leave an
# unreadable row out rather than offer a cell that answers 404.
sub media_path_servable {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 0 unless -e $path;
	return 0 unless (-s $path) > 100;
	return 0 if &subs::file_sentinel_stub($path);
	return 1;
}

sub path_name {
	my $name = shift;
	$name = '' unless defined $name;
	$name = &text_chars($name);
	$name = NFC($name);
	my $out = $name;
	$out =~ s/([^A-Za-z0-9\p{L}\p{M}\p{N}._-])/
		join('', map { sprintf('%%%02X', $_) } unpack('C*', encode_utf8($1)))
	/gex;
	$out = '%2E' if $out eq '.';
	$out = '%2E%2E' if $out eq '..';
	$out = '%2D' . substr($out, 1) if $out =~ /^-/;
	if ( length( encode_utf8($out) ) > 200 ) {
		# Cap by bytes, not characters: a long name in Chinese or Arabic stays
		# under the filesystem's component limit, and never ends mid-way through
		# a percent-encoded byte.
		my $prefix = '';
		foreach my $ch ( split //, $out ) {
			last if length( encode_utf8( $prefix . $ch ) ) > 179;
			$prefix .= $ch;
		}
		$out = $prefix . '-' . substr( md5_sum( encode_utf8($name) ), 0, 16 );
	}
	return $out;
}

# The interface language: the house-wide row first, then the person's own
# ("Me") row, then any device row, then the language chosen at install, then
# English. setting_grabber's request-scoped memo makes the repeated asks in
# one page cheap; reading it per call also means a change made in one worker
# is seen by every other worker on the next request, not after a restart.
sub language {
	my $value = eval { &setting_grabber({ app => 'misc', setting => 'language', device => 'all' }) };
	my $signatorial;
	unless (defined $value && length $value) {
		$signatorial = eval { &signatorial_designer() };
		if ($signatorial) {
			$value = eval { &setting_grabber({ app => 'misc', setting => 'language', device => $signatorial }) };
		}
	}
	unless (defined $value && length $value) {
		$value = eval { &setting_grabber({ app => 'misc', setting => 'language' }) };
	}
	unless (defined $value && length $value) {
		$value = eval { my $cfg = &config_reader(); $cfg->{'language'} };
	}
	return &language::valid($value);
}

sub language_reset {
	return;
}

sub language_dir {
	return &language::dir_for(&language());
}

sub language_list {
	return @language::languages;
}

sub language_label {
	my $code = shift || &language();
	return &language::label($code);
}

# A translated label. Placeholders are {0}, {1}, ... so the same catalog can
# feed Perl templates and JavaScript.
sub lang {
	my $key = shift;
	return &language::translate(&language(), $key, @_);
}

sub lang_js {
	# encode_json hands back UTF-8 bytes; a template is a character string, so
	# decode it here the same way json_chars does or every non-ASCII label is
	# double-encoded on the page.
	return &json_chars(&language::for_javascript(&language()));
}

# Translate a full UI or help string through the generated catalog. This is the
# server-side counterpart of jawnosT(): it is for printed documents, mail and a
# template that needs the text before the browser can translate the DOM.
sub ui {
	my $string = shift;
	return &language::ui_translate(&language(), $string);
}

# The CSP nonce for this request. perl/hooks.pl mints one before dispatch and
# the after_dispatch CSP hook reads it for the report-only header; a template
# names it on an inline <script>. Outside a request (a renderer harness, a
# background builder) it is empty on purpose: no page is served with a policy
# there, and a stale value must never be trusted.
our $csp_nonce = '';

sub csp_nonce {
	return $csp_nonce;
}

# A help note the person opens where it stands: an icon-only question mark from
# the selected set, and the prose it names. Native <details>, so keyboard, focus
# and touch come free; the text stays in the DOM already translated, so a value
# in it (a measured reach, a domain name) stays live. Nothing is remembered - the
# note closes on the next render, which is what keeps a settings panel compact.
#
#   <%== &subs::help_note(&subs::ui('One paragraph')) %>
#   <%== &subs::help_note([ &subs::ui('First'), &subs::ui('Second') ], topic => 'clothesline') %>
#   <%== &subs::help_note('config.json\'s <b>domain</b> is <b>' . &subs::html_text($domain) . '</b>', html => 1) %>
#
# `html => 1` takes the markup as trusted (a note that carries <b> or <code> and
# its own interpolation); the default escapes the text. `topic` names the help
# entry F1 opens from the note, and `hint` replaces the default "Explain".
sub help_note {
	my ($text, %opts) = @_;
	my @paras = ref $text eq 'ARRAY' ? @$text : ($text);
	my $body;
	if ($opts{'html'}) {
		$body = join '', map { '<p>' . (defined $_ ? $_ : '') . '</p>' } @paras;
	}
	else {
		$body = join '', map { '<p>' . &html_text(defined $_ ? $_ : '') . '</p>' } @paras;
	}
	my $icon = &icon_path('question mark', '/images/decipherable/question mark.png');
	my $hint = (defined $opts{'hint'} && length $opts{'hint'}) ? $opts{'hint'} : &ui('Explain');
	my $topic = defined $opts{'topic'} ? $opts{'topic'} : '';
	my $class = (defined $opts{'class'} && length $opts{'class'}) ? ' ' . &html_text($opts{'class'}) : '';
	my $open = $opts{'open'} ? ' open' : '';
	return '<details class="jawn_help' . $class . '"' . $open . '>'
		. '<summary aria-label="' . &html_text($hint) . '"'
		. ($topic ? ' help="' . &html_text($topic) . '"' : '')
		. ' hint="' . &html_text($hint) . '">'
		. '<img class="jawn_help_icon" src="' . &html_text($icon) . '" alt="" aria-hidden="true">'
		. '</summary>'
		. '<div class="jawn_help_body">' . $body . '</div>'
		. '</details>';
}

sub translation_languages {
	return &language::translation_languages();
}

sub translation_language {
	return &language::translation_language(@_);
}

# Translate text or a batch of UI strings through the configured Guide model.
# Results are cached in the cache table, so the same label is paid for once.
#
#   &translate_engine({ to => 'French', text => 'Save' })
#   &translate_engine({ to => 'fr', strings => [ 'Save', 'Cancel' ] })
#   &translate_engine({ to => 'en', text => 'Hola', any_source => 1 })
#
# Returns { ok => 1, to => {...}, translations => {...}, cached => N,
# translated => N, model => ... } or { ok => 0, error => '...' }.
sub translate_engine {
	my ($params) = @_;
	$params ||= {};
	my $target = &translation_language( $params->{'to'} );
	unless ($target) {
		return { ok => 0, error => 'Unknown language: ' . ( $params->{'to'} // '' ) . '. Ask for the language list.' };
	}
	my $from = $params->{'from'} ? &translation_language( $params->{'from'} ) : undef;
	my $model = $params->{'model'};
	my $fallback = &setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' });
	unless (defined $model && length $model) {
		$model = &setting_grabber({ app => 'mail', setting => 'help_assistant' });
	}
	unless (defined $model && length $model) {
		return { ok => 0, error => 'No translation model is set. Choose a model under Configure -> Plat (the Guide model).' };
	}

	my @raw;
	push @raw, $params->{'text'} if defined $params->{'text'} && length $params->{'text'};
	if ( ref $params->{'strings'} eq 'ARRAY' ) {
		push @raw, @{ $params->{'strings'} };
	}
	my ( %seen, @items );
	foreach my $s (@raw) {
		next unless defined $s;
		$s = "$s";
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		next if $seen{$s}++;
		push @items, $s;
	}
	return { ok => 0, error => 'nothing to translate' } unless @items;
	my $chars = 0;
	$chars += length($_) for @items;
	return { ok => 0, error => 'that is too much to translate at once' } if $chars > 40000 || @items > 400;

	# English is the source language for the UI strings; translating it into
	# itself is a no-op. Arbitrary content (a circled screen, a selection) may be
	# in any language, so `any_source` asks the model to detect it and translate
	# into English too.
	my $any_source = $params->{'any_source'} ? 1 : 0;
	if ( !$any_source && ( $target->{'code'} eq 'en' || ( $from && $from->{'code'} eq $target->{'code'} ) ) ) {
		my %same = map { $_ => $_ } @items;
		my $res = {
			ok => 1, to => $target, from => ( $from || $target ), model => $model,
			translations => \%same, cached => scalar(@items), translated => 0,
		};
		$res->{'translation'} = $same{ $params->{'text'} } if defined $params->{'text'} && length $params->{'text'};
		return $res;
	}

	my ( %out, @missing );
	my $cached = 0;
	foreach my $s (@items) {
		my $hash = &translation_cache_hash( $target->{'code'}, $model, $s );
		my $row = eval { &db_query('select data from cache where app = ? and context = ? and subcontext = ? order by server_time desc limit 1', 'translation', $target->{'code'}, $hash)->hash };
		my $hit = ( $row && $row->{'data'} ) ? eval { decode_sereal( $row->{'data'} ) } : undef;
		if ( defined $hit && length $hit ) {
			$out{$s} = $hit;
			$cached++;
		}
		else {
			push @missing, [ $s, $hash ];
		}
	}

	my $translated = 0;
	my @queue = @missing;
	while (@queue) {
		my ( @batch, $batch_chars );
		$batch_chars = 0;
		while (@queue) {
			my $it = $queue[0];
			last if @batch && ( @batch >= 35 || $batch_chars + length( $it->[0] ) > 6000 );
			push @batch, shift @queue;
			$batch_chars += length( $it->[0] );
			last if $batch_chars >= 6000;
		}
		my @texts = map { $_->[0] } @batch;
		my $got = &translation_model_batch( $model, $fallback, $target, $from, \@texts );
		my @missed;
		foreach my $it (@batch) {
			my ( $s, $hash ) = @{$it};
			my $t = $got->{$s};
			if ( !defined $t || !length $t ) {
				# tolerate a key the model normalized (whitespace, a curly quote)
				my $nk = $s;
				$nk =~ s/\s+/ /g;
				$nk =~ s/^\s+|\s+$//g;
				foreach my $k ( keys %{$got} ) {
					my $kk = $k;
					$kk =~ s/\s+/ /g;
					$kk =~ s/^\s+|\s+$//g;
					if ( $kk eq $nk && defined $got->{$k} && length $got->{$k} ) { $t = $got->{$k}; last; }
				}
			}
			if ( defined $t && length $t ) {
				$out{$s} = $t;
				$translated++;
				&cache_set({ app => 'translation', context => $target->{'code'}, subcontext => $hash, warranty => '-1y' }, $t);
			}
			else {
				push @missed, $it;
			}
		}
		if ( @missed && scalar(@batch) > 1 ) {
			my $mid = int( @missed / 2 );
			my @halves = ( [ @missed[ 0 .. $mid - 1 ] ], [ @missed[ $mid .. $#missed ] ] );
			foreach my $half (@halves) {
				next unless @{$half};
				my @ht = map { $_->[0] } @{$half};
				my $more = &translation_model_batch( $model, $fallback, $target, $from, \@ht );
				foreach my $it ( @{$half} ) {
					my ( $s, $hash ) = @{$it};
					my $t = $more->{$s};
					next unless defined $t && length $t;
					$out{$s} = $t;
					$translated++;
					&cache_set({ app => 'translation', context => $target->{'code'}, subcontext => $hash, warranty => '-1y' }, $t);
				}
			}
			@missed = grep { !defined $out{ $_->[0] } } @missed;
		}
		if (@missed) {
			foreach my $it (@missed) {
				my ( $s, $hash ) = @{$it};
				my $one = &translation_model_batch( $model, $fallback, $target, $from, [$s] );
				my $t = $one->{$s};
				next unless defined $t && length $t;
				$out{$s} = $t;
				$translated++;
				&cache_set({ app => 'translation', context => $target->{'code'}, subcontext => $hash, warranty => '-1y' }, $t);
			}
		}
	}

	my $result = {
		ok => 1,
		to => $target,
		from => ( $from || { code => 'auto', native => 'Auto-detect', name => 'Auto-detect' } ),
		model => $model,
		translations => \%out,
		cached => $cached,
		translated => $translated,
	};
	$result->{'translation'} = $out{ $params->{'text'} } if defined $params->{'text'} && length $params->{'text'};
	return $result;
}

sub translation_cache_hash {
	my ( $code, $model, $text ) = @_;
	return substr( sha256_hex( 'v1' . "\x1f" . $code . "\x1f" . ( $model // '' ) . "\x1f" . $text ), 0, 20 );
}

# One model turn over a list of strings. Returns a hash of source => translation.
sub translation_model_batch {
	my ( $model, $fallback, $target, $from, $texts ) = @_;
	my $source = $from ? ( $from->{'native'} . ' (' . $from->{'code'} . ')' ) : 'the source language (detect it)';
	my $system = 'You are the JawnOS translation engine. Translate every string into '
		. $target->{'native'} . ' (' . $target->{'code'} . ') from ' . $source . ".\n"
		. "Return ONLY a JSON object whose keys are the exact input strings and whose values are the translations.\n"
		. "Do not add, omit, merge or split keys. Preserve placeholders such as {0} and {1}, HTML tags and entities, punctuation, file paths, code identifiers, and product names (JawnOS, Jawn, Ollama, Piper, Linux, Windows, Android) exactly.\n"
		. "These are interface labels and help text: translate naturally, keep help text complete, and do not summarize.\n"
		. 'If a string is only a product name or code token, keep it unchanged.';
	my $user = "Input JSON array:\n" . JSON::PP->new->utf8(0)->encode($texts);
	my ( $out, $err ) = &evaluation_model_call_with_fallback( $model, $fallback, $system, $user, &ai_role_thinking_effective('help_assistant'), 'help_assistant' );
	return {} if $err || !defined $out || !length $out;
	my $parsed = &json_from_model($out);
	return {} unless ref $parsed eq 'HASH';
	my %got;
	foreach my $s ( @{$texts} ) {
		my $t = $parsed->{$s};
		$got{$s} = $t if defined $t && length $t;
	}
	return \%got;
}

sub apostrophe_escape {
	my $string = shift || "";
	$string =~ s/\'/\\\'/gi;
	$string =~ s/\?/\\\?/gi;
	return $string;
}

sub shorthand_name {
	my $name = shift || "";
	my $shorten = shift || 5;
	my $name1 = substr($name, 0, $shorten);
	return $name1;
}

sub initialize_name {
	my $name = shift || "";
	my $returner;
	my $count = 0;
	foreach my $n ( split ' ', $name ) {
		if ($count <= 2) {
			$returner .= &shorthand_name($n, 1);
		}
		$count++;
	}
	return $returner;
}

sub teaser_name {
	my $name = shift || "";
	my $name1 = substr($name, 0, 50);
	return $name1;
}

sub abbreviate_name {
	my $name = shift || "";
	$name =~ s/[^a-zA-Z 0-9]//g;
	my @words = split ' ', $name;

	my $abbrev = '';

	foreach my $word (@words) {
		my @letters = split '', $word;
		$abbrev = $abbrev . $letters[0] if scalar @letters > 0;
	}
	return $abbrev;
}

sub terminal_name {
	my $name = shift || "";

	foreach my $split ( (' ', '(', ')', '{', '}', '&', '\'', '"', '+' )) {
		#my @words = split $split, $name;
		#$name = join '\\' . $split, @words;

		$name =~ s/\Q$split/\\$split/gi;
	}


	return $name;
}

# Percent-encode a filesystem name for a URL. Names that come from a directory
# walk are decoded to characters (see Music::process_file), and a Mojolicious
# template is a character string, so encode back to UTF-8 bytes first: url_escape
# would otherwise escape a multi-byte character's codepoint (Æ -> %C6) instead of
# its UTF-8 bytes (%C3%86). Plain ASCII and already-byte strings pass through.
sub url_escape_utf8 {
	my $name = shift // '';
	utf8::encode($name) if utf8::is_utf8($name);
	return url_escape($name);
}

# Encode template data to JSON characters. The versions are arguments so a test
# can exercise the Windows runtime's path without being on Windows.
#
# Mojo::JSON hands encode_json to Cpanel::JSON::XS when it is installed, and
# 4.43 on perl 5.42 (the Windows bundle's runtime) never returns from a hash
# whose keys include UTF8-flagged strings. The soft keyboard's currency symbols
# are exactly that shape: /manager was still encoding when the watchdog called
# the web port dead. Mojo::JSON's own pure-Perl encoder is what it uses when XS
# is absent; it is correct and writes the same bytes, so take that path on that
# build.
sub json_encode_for_template {
	my ($data, $perl, $xs) = @_;
	my $xs_loops = defined $xs && $xs =~ /^\d+(?:\.\d+)?$/ && $xs <= 4.43
		&& defined $perl && $perl >= 5.042;
	my $json = $xs_loops
		? Mojo::Util::encode('UTF-8', Mojo::JSON::_encode_value($data))
		: encode_json($data);
	utf8::decode($json) unless utf8::is_utf8($json);
	return $json;
}

# encode_json returns UTF-8 bytes, but a Mojolicious template is a character
# string: interpolating those bytes upgrades them as Latin-1 and mangles every
# non-ASCII value in the data (an "Ænima" tag renders as "Ãnima"). Decode back to
# characters for the template, the same reason process_file decodes the names it
# hands the window.
sub json_chars {
	return &json_encode_for_template(shift, "$]", $Cpanel::JSON::XS::VERSION);
}

sub html_name {
	my $name = shift || "";
	# DOM ids and class names still have to be ASCII tokens, but a name in
	# Chinese, Arabic or French must not collapse to an empty string. Transliterate
	# what Latin letters it can, keep the plain punctuation a CSS identifier can
	# take, and add a stable digest whenever the name had to change at all, so two
	# distinct app names never share a window class.
	$name = &text_chars($name);
	my $original = NFC($name);
	my $ascii = Text::Unidecode::unidecode($original);
	$ascii =~ s/[^a-zA-Z0-9_-]+//g;
	if ( !length $ascii || $ascii ne $original ) {
		$ascii = ( length $ascii ? $ascii : 'app' ) . '-' . substr( md5_sum( encode_utf8($original) ), 0, 8 );
	}
	return $ascii;
}

# A name printed inside HTML text or an attribute. The stored key keeps every
# printable character, so the renderer must encode the markup characters rather
# than rely on the key being safe.
sub html_text {
	my $string = shift;
	return '' unless defined $string;
	return xml_escape($string);
}

sub http_name {
	my $name = shift || "";
	$name = &text_chars($name);
	my $ascii = Text::Unidecode::unidecode($name);
	$ascii =~ s/ /_/gi;
	$ascii =~ s/[^a-zA-_Z0-9]+//g;
	$ascii = html_unescape $ascii;
	return $ascii;
}

sub wiki_name {
	my $name = shift;
	$name = &text_chars($name);
	my @name = split '_', $name;

	$name[0] = ucfirst $name[0];
	$name = join '_', @name;
	return $name;
}

sub formatted_time {
	my $time = shift;
	return localtime($time / 1000 )->strftime('%a %b %d %Y - %I:%M:%S%P');
}

sub price_formatter {
	my $price = shift;
	$price = '' unless defined $price;
	# A price without a sign left $1 undef (and it could hold an earlier match).
	my $point = '';
	$point = $1 if $price =~ s/^([\-])//;
	if ($price =~ /[0-9.]/gi) {
		$price = $point . sprintf( "\$%.2f", $price);
	} else { $price = $point . '0.00'; }
	return $price;
}

sub percent_formatter {
	my $percent = shift;
	$percent = $percent * 100;
	$percent = sprintf("%.3f", $percent) . '%';
	return $percent;
}

sub numeric_formatter {
	my $number = shift;
	$number = '' unless defined $number;
	# A number typed in another script (Arabic-Indic, Devanagari, full-width)
	# is still a number. Transliterate it to ASCII digits before the filter
	# below, which would otherwise erase every digit of it.
	$number = Text::Unidecode::unidecode($number) if $number =~ /[^\x00-\x7F]/;
	# Strip currency symbols, spaces, thousands separators, etc. -- everything
	# that isn't part of the number itself. The old pattern stripped the first
	# *digit*, turning 70 into 0 and 4700 into 700.
	$number =~ s/[^0-9.\-]//gi;
	$number = '' if $number eq '' || $number eq '-' || $number eq '.' || $number eq '-.';
	if (!$number) { $number = 0; }
	return $number
}

# Numbers people write as words, turned into digits so the same duration reader
# can take "five minutes" or "2 hours". Only the number itself is rewritten; the
# rest of the phrase is left for the unit reader.
sub number_words_to_digits {
	my ($text) = @_;
	return $text unless defined $text && $text =~ /[a-z]/i;
	my $original = $text;
	$text =~ s/([a-z])-([a-z])/$1 $2/gi;   # twenty-one -> twenty one
	my %small = (
		zero => 0, one => 1, two => 2, three => 3, four => 4, five => 5,
		six => 6, seven => 7, eight => 8, nine => 9, ten => 10,
		eleven => 11, twelve => 12, thirteen => 13, fourteen => 14,
		fifteen => 15, sixteen => 16, seventeen => 17, eighteen => 18,
		nineteen => 19, twenty => 20, thirty => 30, forty => 40, fifty => 50,
		sixty => 60, seventy => 70, eighty => 80, ninety => 90,
	);
	my %scale = (hundred => 100, thousand => 1000, million => 1000000);
	my (@out, $current, $total, $in_number, $changed);
	$current = $total = $in_number = $changed = 0;
	foreach my $word ( split /\s+/, $text ) {
		my $clean = lc($word);
		$clean =~ s/[^a-z]//g;
		if ($clean eq 'a' || $clean eq 'an') {
			$current += 1; $in_number = 1; $changed = 1; next;
		}
		if (defined $small{$clean}) {
			$current += $small{$clean}; $in_number = 1; $changed = 1; next;
		}
		if (defined $scale{$clean}) {
			$current = ($current || 1) * $scale{$clean};
			if ($clean eq 'thousand' || $clean eq 'million') {
				$total += $current; $current = 0;
			}
			$in_number = 1; $changed = 1; next;
		}
		if ($clean eq 'and' && $in_number) { next; }
		if ($in_number) {
			push @out, $total + $current;
			$current = $total = $in_number = 0;
		}
		push @out, $word;
	}
	push @out, $total + $current if $in_number;
	return $original unless $changed;
	return join(' ', @out);
}

sub duration_sayer {
	my $durational = shift;
	my $timestamp = &subs::rightNow();

	# A negative duration is a difference read the other way - a budget's
	# shortfall, a moment that has passed - and Time::Duration itself formats the
	# size and drops the sign. Without holding the sign out here the sub-second
	# branch below would catch every negative (all of them are < 1) and print a
	# whole shortfall as "-1800000.00 ms".
	my $sign = (defined $durational && $durational < 0) ? '-' : '';
	$durational = abs($durational || 0);

	my $leap_year =  &subs::time_abbrev_translator('4y') / 1000;
	if ($durational > $leap_year) {
		my $leaps = (( $durational) / ($leap_year));
		$durational = $durational - (&subs::time_abbrev_translator($leaps . 'd' ) / 1000);
	}

	my $duration = duration($durational);
	if ($durational < 1) {
		$duration = $durational == 0 ? '0s' : sprintf("%.2f", $durational * 1000) . ' milliseconds';
	}


	$duration =~ s/ hours?/h/gi;
	$duration =~ s/ minutes?/m/gi;
	$duration =~ s/ days?/d/gi;
	$duration =~ s/ months?/M/gi;
	$duration =~ s/ weeks?/w/gi;
	$duration =~ s/ seconds?/s/gi;
	$duration =~ s/ milliseconds?/ms/gi;
	$duration =~ s/ years?/y/gi;
	$duration =~ s/ and / /gi;
	$duration =~ s/just now/0s/gi;
	return $sign . $duration;
}

# A duration a person can read several ways. The element carries the span in
# milliseconds and the client turns it through the short form, all hours and all
# minutes when it is clicked, remembering the reading for that window; the
# server's own reading is the first paint. A negative span (a shortfall, a
# moment read the other way) keeps its minus in `sign`, because the client's
# readings fold a sign away when they take the size.
sub duration_readout {
	my ($milliseconds, %option) = @_;
	return '' unless defined $milliseconds && $milliseconds =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	my $negative = $milliseconds < 0 ? 1 : 0;
	my $absolute = $negative ? -$milliseconds : $milliseconds;
	my $class = 'jawnos_duration';
	$class .= ' ' . $option{'class'} if defined $option{'class'} && length $option{'class'};
	my $attributes = '';
	$attributes .= ' style="' . $option{'style'} . '"' if defined $option{'style'} && length $option{'style'};
	$attributes .= ' hint="' . $option{'hint'} . '"' if defined $option{'hint'} && length $option{'hint'};
	return '<span class="' . $class . '" duration="' . $absolute . '"'
		. ($negative ? ' sign="-"' : '') . $attributes . '>'
		. &duration_sayer($milliseconds / 1000) . '</span>';
}

# The unit a timing token names, normalised to one word. The single letters are
# case-sensitive, so they are matched before the lower-case spellings.
sub time_abbrev_unit {
	my $token = shift;
	return undef unless defined $token && length $token;
	return 'month'  if $token eq 'M';
	return 'decade' if $token eq 'D';
	my $t = lc $token;
	return 'month'       if $t =~ /^(?:mo|mon|mos|month|months)$/;
	return 'millisecond' if $t =~ /^(?:ms|msec|msecs|millisecond|milliseconds)$/;
	return 'second'      if $t =~ /^(?:s|sec|secs|second|seconds)$/;
	return 'minute'      if $t =~ /^(?:m|mi|min|mins|minute|minutes)$/;
	return 'hour'        if $t =~ /^(?:h|hr|hrs|hour|hours)$/;
	return 'day'         if $t =~ /^(?:d|day|days)$/;
	return 'week'        if $t =~ /^(?:w|wk|wks|week|weeks)$/;
	return 'year'        if $t =~ /^(?:y|yr|yrs|year|years)$/;
	return 'decade'      if $t =~ /^(?:decade|decades)$/;
	return 'century'     if $t =~ /^(?:c|century|centuries)$/;
	return undef;
}

# A length written the many ways people write one: "2d", "2 days", "2days",
# "1 hour 30 minutes", "1h30m", "in 2h", "-3h", "a week", "1.5d". The
# compact forms are what the app stores; the spelled forms are what a person
# types in the appointment and budget inputs.
#
# A single capital M is a month while a lower-case m is a minute, and D is a
# decade while d is a day, as everywhere else in the app. Months and years step
# the real calendar (February is 28 or 29; 29 February shortens to the 28th), so
# a length read here agrees with a schedule stepped elsewhere.
#
# Returns milliseconds (a duration), not a timestamp; a number with no unit keeps
# the old contract and reads as minutes.
sub time_abbrev_translator {
	my ($timing, $timestamp) = @_;
	return '1' if defined $timing && $timing =~ /Infinity|NaN/i;
	return unless defined $timing && $timing =~ /\S/;

	my $text = $timing;
	$text =~ s/^\s+|\s+$//g;
	# "in 2 days" is a length read the other way; the old reader carried the
	# sign separately and ago_calc still relies on it.
	my $negative = ($text =~ s/^in\s+//i) ? 1 : 0;

	# Split a compact form into number/unit tokens: 1h30m -> 1 h 30 m,
	# 2days -> 2 days, 1.5d -> 1.5 d. A sign stays with its number.
	$text =~ s/([0-9.])([A-Za-z])/$1 $2/g;
	$text =~ s/([A-Za-z])([0-9])/$1 $2/g;

	my $at = (defined $timestamp && $timestamp) ? $timestamp : &rightNow();
	my ($total, $number, $have_number) = (0, undef, 0);

	my $add = sub {
		my ($value, $unit) = @_;
		return unless defined $value;
		$value = -$value if $negative && $value > 0;
		if (!defined $unit) {
			# a bare number keeps the old contract: minutes
			$total += $value * 60 * 1000;
		}
		elsif ($unit eq 'month' || $unit eq 'year') {
			# a calendar step, so February and 29 February are real lengths
			$total += &calendar_shift($at, int($value), $unit) - $at;
		}
		else {
			$total += $value * $time_abbrev_ms{$unit};
		}
	};

	foreach my $token (split /\s+/, $text) {
		next unless length $token;
		# a comma or full stop belongs to the sentence, not the unit
		my $word = $token;
		$word =~ s/^[^A-Za-z0-9.+-]+//;
		$word =~ s/[^A-Za-z0-9]+$//;
		next unless length $word;

		if ($word =~ /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/) {
			$add->($number, undef) if $have_number;
			$number = $word + 0;
			$have_number = 1;
			next;
		}
		if ($word =~ /^(?:a|an)$/i) {
			$add->($number, undef) if $have_number;
			$number = 1;
			$have_number = 1;
			next;
		}
		next if $word =~ /^(?:and|ago|from|now)$/i;

		my $unit = &time_abbrev_unit($word);
		if (defined $unit && $have_number) {
			$add->($number, $unit);
			$number = undef;
			$have_number = 0;
		}
		# a unit with no number ("next week") is not a length this reader can
		# bill; leave the phrase to the caller's other handlers
		# an unknown word is skipped, as the old reader did
	}
	$add->($number, undef) if $have_number;
	return $total;
}

sub is_leap_year {
	my $timestamp = shift;
	my $year = localtime( $timestamp / 1000 )->strftime( "%Y");
	if ($timestamp < 10000) {
		$year = $timestamp;
	}
	return 0 if $year % 4;
	return 1 if $year % 100;
	return 0 if $year % 400;
	return 1;

}

# A calendar month's length. February is 29 in a leap year, and is_leap_year
# carries the century rule: 2000 is a leap year, 1900 and 2100 are not.
sub days_in_month {
	my ($year, $month) = @_;
	$month = ($month || 0) + 0;
	return 0 unless $month >= 1 && $month <= 12;
	return 31 if $month == 1 || $month == 3 || $month == 5 || $month == 7 || $month == 8 || $month == 10 || $month == 12;
	return 30 if $month == 4 || $month == 6 || $month == 9 || $month == 11;
	return &is_leap_year(($year || 0) + 0) ? 29 : 28;
}

# A large browser script is a short index plus a folder of ordered parts, the
# same shape a big template page uses (a page plus a folder of its own name).
# The index keeps its old path so a help topic, a source-grep test or a direct
# <script> tag still names a real file; the parts are picked up in name order,
# which is why they carry a numeric prefix. This is the one definition of the
# convention - the bundle route, the help inventory and the test helper all
# follow it.
sub js_part_files {
	my $rel = shift // '';
	$rel =~ s{^/+}{};
	$rel = 'public/' . $rel unless $rel =~ m{^public/};
	return () unless -f $rel;
	my @files = ($rel);
	(my $dir = $rel) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	return @files;
}

# The same list as browser paths, for a template that loads a script directly
# (the manager bundle uses js_part_files itself).
sub js_script_urls {
	my @urls;
	foreach my $file (&js_part_files(@_)) {
		(my $url = $file) =~ s{^public}{};
		push @urls, $url;
	}
	return @urls;
}

1;
