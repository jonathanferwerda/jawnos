package subs;

# PrivacyFilter: one outbound filter for personal data, secrets, profanity and
# sensitive anatomical words.
#
# Database rows, notes and health records are sent to model providers through a
# few surfaces (Guide, Coding, Evaluation, Pen, the Zed helper script). This
# module is the single place those surfaces ask what to hide and how. It is
# pure text work except for the optional settings read, so a CLI script can
# require it without booting the app.
#
# Categories and defaults:
#   secret    credentials, tokens, private keys, key=value secrets
#   personal  email addresses, phone numbers, street addresses, SSN/SIN, IBAN,
#             payment card numbers
#   profanity common English swearing and slurs
#   anatomy   reproductive/excretory body parts and the everyday words for them
#   custom    extra terms from the house setting
#
# Placeholders are readable: restored categories get numbered tokens such as
# [[EMAIL_1]] or [[ANATOMY_4]], and the reply can be mapped back locally before
# the person sees it, so the provider never needed the original value. Categories
# whose restore default is off use fixed labels ([redacted credential],
# [expletive], [redacted id]) and are never mapped back. Indexes and locator
# output use fixed labels too (privacy_filter_index_state), so the same word
# always becomes the same token across builds and processes.
#
# Policy: the default applies to every remote provider; local and peer Ollama are
# left alone unless the setting says mode "all". A setting is JSON in
# __president/privacy_filter and may override categories, restore, extra_terms
# and per-provider categories. A caller can pass opt->{privacy_filter} as 0 or a
# partial config hash for one call.
#
# Settings shape:
#   { enabled => 1, mode => 'remote'|'all'|'off',
#     categories => { secret=>1, personal=>1, profanity=>1, anatomy=>1, custom=>1 },
#     restore    => { secret=>0, personal=>1, profanity=>0, anatomy=>1, custom=>1 },
#     extra_terms => [ 'Project X', 'Jordan' ],
#     providers  => { alibaba => { categories => { anatomy => 0 } } } }
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use JSON::PP qw(decode_json);

our $PRIVACY_FILTER_SCHEMA = 1;

my @CATEGORIES = qw(secret personal profanity anatomy custom);
my %DEFAULT_CATEGORIES = map { $_ => 1 } @CATEGORIES;
my %DEFAULT_RESTORE = (
	secret    => 0,
	personal  => 1,
	profanity => 0,
	anatomy   => 1,
	custom    => 1,
);

#{ local providers and fixed labels ------------------------------------------
my %LOCAL_PROVIDER = map { $_ => 1 } qw(ollama ollama_remote);

my %FIXED_TOKEN = (
	SECRET    => '[redacted credential]',
	EMAIL     => '[redacted email]',
	PHONE     => '[redacted phone]',
	ADDRESS   => '[redacted address]',
	ID        => '[redacted id]',
	ANATOMY   => '[redacted body part]',
	PROFANITY => '[expletive]',
	CUSTOM    => '[redacted term]',
);

# ---- vocabulary -------------------------------------------------------------
# The lists are deliberately literal: a reader should be able to add a word
# without decoding a table. The filter itself protects this file when a Coding
# agent sends it to a censoring provider.

my @ANATOMY_WORDS = (
	'penis', 'penises', 'penile', 'dick', 'dicks', 'cock', 'cocks', 'prick', 'pricks',
	'schlong', 'wang', 'johnson', 'pecker',
	'testicle', 'testicles', 'testicular', 'testis', 'testes', 'balls', 'ballsack', 'ball sack',
	'scrotum', 'scrotums', 'scrotal', 'nuts',
	'vagina', 'vaginas', 'vaginal', 'pussy', 'pussies', 'cunt', 'cunts', 'twat', 'twats',
	'vulva', 'vulvas', 'vulvar', 'labia', 'clitoris', 'clitorises', 'clitoral', 'clit', 'clits',
	'snatch', 'fanny', 'vajayjay', 'coochie', 'cooch',
	'privates', 'private parts', 'private area', 'genitals', 'genitalia',
	'genital', 'groin', 'crotch', 'perineum', 'pubic', 'pubic area',
	'vaginal opening', 'glans', 'urethra',
	'breast', 'breasts', 'mammary', 'boob', 'boobs', 'booby', 'boobies', 'tit', 'tits',
	'titties', 'nipple', 'nipples', 'areola', 'areolas',
	'butt', 'butts', 'buttock', 'buttocks', 'arse', 'ass', 'asses', 'arsehole',
	'asshole', 'assholes', 'bum', 'buns', 'booty',
	'anus', 'anal', 'rectum', 'rectal',
	'uterus', 'womb', 'cervix', 'ovary', 'ovaries', 'fallopian tube',
	'fallopian tubes', 'prostate', 'seminal vesicle', 'seminal vesicles',
	'vas deferens',
	'semen', 'cum', 'ejaculation', 'ejaculate', 'erection', 'orgasm', 'orgasms',
	'masturbation', 'masturbate', 'horny', 'aroused',
	'down there', 'front bottom', 'back passage',
);

my @PROFANITY_WORDS = (
	'fuck', 'fucks', 'fucked', 'fucker', 'fuckers', 'fucking', 'fuckin',
	'fuckface', 'fuckwit', 'motherfucker', 'motherfuckers', 'motherfucking',
	'shit', 'shits', 'shitted', 'shitting', 'shitty', 'bullshit', 'horseshit',
	'dipshit', 'shithead',
	'bitch', 'bitches', 'bitching', 'bitchy', 'son of a bitch',
	'bastard', 'bastards',
	'damn', 'damned', 'damnit', 'dammit', 'goddamn', 'goddamnit',
	'asshole', 'assholes', 'arsehole', 'arseholes', 'asshat', 'asshats',
	'bollocks', 'bugger', 'buggers',
	'crap', 'crappy', 'piss', 'pissed', 'pissing',
	'wanker', 'wankers', 'wanking',
	'whore', 'whores', 'slut', 'sluts', 'slutty',
	'prick', 'pricks', 'twat', 'twats', 'cocksucker', 'cocksuckers',
	'bloody',
	'nigger', 'niggers', 'nigga', 'niggas', 'faggot', 'faggots', 'fag', 'fags',
	'retard', 'retards', 'retarded', 'spic', 'spics', 'chink', 'chinks',
	'kike', 'kikes', 'wetback', 'wetbacks', 'tranny', 'trannies', 'dyke',
	'dykes',
);

# Masked spellings and leetspeak that a plain word list misses. Kept separate
# so the literal list above stays editable without editing regex escapes.
my $PROFANITY_MASKED_RE = qr{
	(?<![A-Za-z0-9])
	(?:
		f[\*@!]ck(?:ing|er|ed|s)?
		| sh[\*@!]t(?:ty|ting|s)?
		| b[\*@!]tch(?:es|ing|y)?
		| c[\*@!]nt(?:s)?
		| a[\*@!]s{1,2}hole(?:s)?
		| p[\*@!]ss(?:ed|ing)?
	)
	(?![A-Za-z0-9])
}ix;

sub _pf_words_regex {
	my (@words) = @_;
	my @parts;
	my %seen;
	for my $word (@words) {
		$word = lc(defined $word ? $word : '');
		$word =~ s/^\s+|\s+$//g;
		next unless length $word;
		next if $seen{$word}++;
		my @tokens = split /\s+/, $word;
		push @parts, join('\s+', map { quotemeta } @tokens);
	}
	return () unless @parts;
	@parts = sort { length($b) <=> length($a) } @parts;
	my $alt = join('|', @parts);
	return qr/(?<![A-Za-z0-9])(?:$alt)(?![A-Za-z0-9])/i;
}

my $ANATOMY_RE = _pf_words_regex(@ANATOMY_WORDS);
my $PROFANITY_RE = _pf_words_regex(@PROFANITY_WORDS);

# ---- personal data patterns -------------------------------------------------

my $EMAIL_RE = qr{
	(?<![A-Za-z0-9._%+\-])
	[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}
	(?![A-Za-z0-9._%+\-])
}x;

my $PHONE_NA_RE = qr{
	(?<![\dA-Za-z])
	(?:\+?1[\s.\-]?)?
	(?:\(\d{3}\)|\d{3})[\s.\-]?\d{3}[\s.\-]?\d{4}
	(?![\dA-Za-z])
}x;

my $PHONE_INTL_RE = qr{
	(?<![\dA-Za-z])
	\+\d{1,3}[\s.\-]?
	(?:\(\d{1,4}\)[\s.\-]?)?
	(?:\d[\s.\-]?){6,14}\d
	(?![\dA-Za-z])
}x;

my $ADDRESS_RE = qr{
	(?<![A-Za-z0-9])
	\d{1,6}\s+
	(?:[A-Za-z0-9][A-Za-z0-9.'\-]*\s+){0,5}
	(?:street|st\.?|road|rd\.?|avenue|ave\.?|boulevard|blvd\.?|lane|ln\.?|
	   drive|dr\.?|court|ct\.?|way|place|pl\.?|terrace|ter\.?|circle|cir\.?|
	   highway|hwy\.?|parkway|pkwy\.?)
	(?![A-Za-z0-9])
}xi;

my $ID_RE = qr{
	(?<!\d)
	(?:
		\d{3}-\d{2}-\d{4}
		| \d{3}[\s-]\d{3}[\s-]\d{3}
		| [A-Z]{2}\d{2}[A-Z0-9]{10,30}
	)
	(?!\d)
}x;

my $CARD_GROUPED_RE = qr{(?<!\d)(?:\d{4}[ -]){3}\d{4}(?!\d)};
my $CARD_PLAIN_RE   = qr{(?<!\d)\d{16}(?!\d)};
my $CARD_AMEX_RE    = qr{(?<!\d)3[47]\d{13}(?!\d)};

# Credential shapes that are worth hiding even when no label is attached.
my @SECRET_RES = (
	qr/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----/s,
	qr/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,
	qr/(?<![A-Z0-9])AKIA[0-9A-Z]{16}(?![A-Z0-9])/,
	qr/(?<![A-Za-z0-9])LTAI[0-9A-Za-z]{12,}/,
	qr/(?<![A-Za-z0-9_])ghp_[A-Za-z0-9]{36}(?![A-Za-z0-9])/,
	qr/(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}/,
	qr/(?<![A-Za-z0-9_])sk-[A-Za-z0-9_-]{20,}/,
	qr/(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{10,}/,
	qr/(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])/,
	qr/(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])/,
	qr/\bBearer\s+[A-Za-z0-9._~+\/=_-]{12,}/i,
	qr/\bticket\s*=\s*[0-9a-f]{8}-[0-9a-f-]{20,}/i,
);

my $CREDENTIAL_RE = qr{
	\b(password|passwd|passphrase|secret|token|api[\s_-]?key|apikey|
	   credential|signatorial|authorization)
	\s*[:=]\s*["']?([^\s"',;]{3,})["']?
}ix;

# ---- settings ---------------------------------------------------------------

sub _pf_bool {
	my ($value, $default) = @_;
	return $default ? 1 : 0 unless defined $value;
	if (ref $value) {
		my $on = eval { $value ? 1 : 0 } ? 1 : 0;
		return $on;
	}
	return $default ? 1 : 0 if $value eq '';
	my $word = lc $value;
	$word =~ s/^\s+|\s+$//g;
	return 1 if $word =~ /^(?:1|true|yes|on)$/;
	return 0 if $word =~ /^(?:0|false|no|off)$/;
	return $default ? 1 : 0;
}

my $pf_merge_config;
$pf_merge_config = sub {
	my ($base, $over) = @_;
	$base = privacy_filter_defaults() unless ref $base eq 'HASH';
	return $base unless ref $over eq 'HASH';
	my %out = %$base;
	$out{'categories'} = { %{ ref $base->{'categories'} eq 'HASH' ? $base->{'categories'} : {} } };
	$out{'restore'} = { %{ ref $base->{'restore'} eq 'HASH' ? $base->{'restore'} : {} } };
	$out{'extra_terms'} = [ @{ ref $base->{'extra_terms'} eq 'ARRAY' ? $base->{'extra_terms'} : [] } ];
	$out{'providers'} = { %{ ref $base->{'providers'} eq 'HASH' ? $base->{'providers'} : {} } };
	if (exists $over->{'enabled'}) {
		$out{'enabled'} = _pf_bool($over->{'enabled'}, 1);
	}
	if (defined $over->{'mode'} && !ref $over->{'mode'}) {
		my $mode = lc $over->{'mode'};
		$mode =~ s/^\s+|\s+$//g;
		$out{'mode'} = $mode if $mode =~ /^(?:remote|all|off)$/;
	}
	if (ref $over->{'categories'} eq 'HASH') {
		for my $key ( keys %{ $over->{'categories'} } ) {
			next unless exists $DEFAULT_CATEGORIES{$key};
			$out{'categories'}{$key} = _pf_bool($over->{'categories'}{$key}, 1);
		}
	}
	if (ref $over->{'restore'} eq 'HASH') {
		for my $key ( keys %{ $over->{'restore'} } ) {
			next unless exists $DEFAULT_RESTORE{$key};
			$out{'restore'}{$key} = _pf_bool($over->{'restore'}{$key}, 0);
		}
	}
	if (exists $over->{'extra_terms'}) {
		my $terms = $over->{'extra_terms'};
		$terms = [ split /,/, $terms ] if defined $terms && !ref $terms;
		$terms = [] unless ref $terms eq 'ARRAY';
		my (@clean, %seen);
		for my $t (@$terms) {
			next if ref $t;
			$t = "$t";
			$t =~ s/^\s+|\s+$//g;
			$t =~ s/\s+/ /g;
			next unless length $t;
			$t = substr($t, 0, 120);
			next if $seen{lc $t}++;
			push @clean, $t;
		}
		$out{'extra_terms'} = \@clean;
	}
	if (ref $over->{'providers'} eq 'HASH') {
		for my $name ( keys %{ $over->{'providers'} } ) {
			next unless ref $over->{'providers'}{$name} eq 'HASH';
			$out{'providers'}{lc $name} = $over->{'providers'}{$name};
		}
	}
	return \%out;
};

sub privacy_filter_defaults() {
	return {
		enabled     => 1,
		mode        => 'remote',
		categories  => { %DEFAULT_CATEGORIES },
		restore     => { %DEFAULT_RESTORE },
		extra_terms => [],
		providers   => {},
	};
}

sub privacy_filter_config($raw) {
	my $defaults = privacy_filter_defaults();
	return $defaults unless defined $raw;
	if (!ref $raw) {
		$raw = "$raw";
		$raw =~ s/^\s+|\s+$//g;
		return $defaults unless length $raw;
		return { %$defaults, enabled => 0 } if $raw =~ /^(?:off|0|false|no)$/i;
		return $defaults if $raw =~ /^(?:on|1|true|yes)$/i;
		my $decoded = eval { decode_json($raw) };
		return $defaults unless ref $decoded eq 'HASH';
		$raw = $decoded;
	}
	return $defaults unless ref $raw eq 'HASH';
	return $pf_merge_config->($defaults, $raw);
}

sub privacy_filter_settings() {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'privacy_filter', device => 'all' }) };
	return privacy_filter_config($raw);
}

sub privacy_filter_policy($provider, $role, $opt) {
	my $cfg = privacy_filter_settings();
	if (ref $opt eq 'HASH' && exists $opt->{'privacy_filter'}) {
		my $o = $opt->{'privacy_filter'};
		if (!defined $o || !$o || (ref $o eq 'HASH' && !%$o)) {
			$cfg->{'enabled'} = 0;
		}
		elsif (ref $o eq 'HASH') {
			$cfg = $pf_merge_config->($cfg, $o);
		}
		elsif (!ref $o) {
			$cfg = $pf_merge_config->($cfg, privacy_filter_config($o));
		}
	}
	my $p = lc(defined $provider ? "$provider" : '');
	$p =~ s/^\s+|\s+$//g;
	my $remote = ($LOCAL_PROVIDER{$p} || $p =~ /^@/) ? 0 : 1;

	my $over = ref $cfg->{'providers'} eq 'HASH' ? ($cfg->{'providers'}{$p} || $cfg->{'providers'}{'*'}) : undef;
	if (ref $over eq 'HASH') {
		$cfg = $pf_merge_config->($cfg, $over);
	}

	my $enabled = _pf_bool($cfg->{'enabled'}, 1);
	$enabled = 0 if ($cfg->{'mode'} || '') eq 'off';
	$enabled = 0 if ($cfg->{'mode'} || 'remote') eq 'remote' && !$remote;

	my %cats = %{ ref $cfg->{'categories'} eq 'HASH' ? $cfg->{'categories'} : {} };
	my $any = grep { $cats{$_} } @CATEGORIES;
	$enabled = 0 unless $any;

	return {
		enabled     => $enabled ? 1 : 0,
		mode        => $cfg->{'mode'} || 'remote',
		provider    => $p,
		role        => defined $role ? "$role" : '',
		categories  => { map { $_ => ($cats{$_} ? 1 : 0) } @CATEGORIES },
		restore     => {
			map { $_ => (_pf_bool($cfg->{'restore'}{$_}, $DEFAULT_RESTORE{$_}) ? 1 : 0) } @CATEGORIES
		},
		extra_terms => [ @{ ref $cfg->{'extra_terms'} eq 'ARRAY' ? $cfg->{'extra_terms'} : [] } ],
	};
}

# ---- filter state -----------------------------------------------------------

sub privacy_filter_start($policy) {
	$policy = privacy_filter_policy('tool', '', {}) unless ref $policy eq 'HASH';
	my @extra = @{ ref $policy->{'extra_terms'} eq 'ARRAY' ? $policy->{'extra_terms'} : [] };
	my $extra_re = @extra ? _pf_words_regex(@extra) : undef;
	return {
		policy      => $policy,
		seen        => {},
		restore_map => {},
		counts      => { map { $_ => 0 } @CATEGORIES },
		next        => {},
		replaced    => 0,
		extra_re    => $extra_re,
		stream      => {},
	};
}

sub _pf_count {
	my ($state, $category, $n) = @_;
	$state->{'counts'}{$category} = ($state->{'counts'}{$category} || 0) + ($n || 1);
	$state->{'replaced'} = ($state->{'replaced'} || 0) + ($n || 1);
	return;
}

sub _pf_take {
	my ($state, $prefix, $category, $value, $no_restore) = @_;
	_pf_count($state, $category, 1);
	my $policy = $state->{'policy'} || {};
	my $restore = !$no_restore && $policy->{'restore'}{$category} ? 1 : 0;
	if ($restore && defined $value && length $value) {
		my $key = $prefix . "\0" . $value;
		my $ph = $state->{'seen'}{$key};
		unless (defined $ph) {
			my $n = ($state->{'next'}{$prefix} || 0) + 1;
			$state->{'next'}{$prefix} = $n;
			$ph = '[[' . $prefix . '_' . $n . ']]';
			$state->{'seen'}{$key} = $ph;
			$state->{'restore_map'}{$ph} = $value;
		}
		return $ph;
	}
	return $FIXED_TOKEN{$prefix} || $FIXED_TOKEN{$category} || '[redacted]';
}

sub _pf_credential {
	my ($state, $label) = @_;
	_pf_count($state, 'secret', 1);
	return $label . '=[redacted credential]';
}

sub _pf_luhn {
	my ($digits) = @_;
	$digits =~ s/\D+//g;
	return 0 unless length($digits) >= 13 && length($digits) <= 19;
	my $sum = 0;
	my $alt = 0;
	for my $ch (reverse split //, $digits) {
		my $d = $ch + 0;
		if ($alt) {
			$d *= 2;
			$d -= 9 if $d > 9;
		}
		$sum += $d;
		$alt = !$alt;
	}
	return ($sum % 10 == 0) ? 1 : 0;
}

sub _pf_card_take {
	my ($state, $match) = @_;
	return $match unless _pf_luhn($match);
	return _pf_take($state, 'ID', 'personal', $match, 1);
}

sub privacy_filter_apply($state, $text) {
	return $text unless ref $state eq 'HASH' && defined $text && !ref $text && length $text;
	my $policy = $state->{'policy'} || {};
	my $cats = $policy->{'categories'} || {};
	my $out = $text;

	if ($cats->{'secret'}) {
		# Label=value first, so a known key shape inside the value is hidden by
		# the same rule instead of being replaced twice.
		$out =~ s/$CREDENTIAL_RE/_pf_credential($state, $1)/ge;
		for my $re (@SECRET_RES) {
			$out =~ s/$re/_pf_take($state, 'SECRET', 'secret', '')/ge;
		}
	}

	if ($cats->{'personal'}) {
		$out =~ s/($EMAIL_RE)/_pf_take($state, 'EMAIL', 'personal', $1)/ge;
		$out =~ s/($PHONE_INTL_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($PHONE_NA_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($ADDRESS_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($ID_RE)/_pf_take($state, 'ID', 'personal', $1, 1)/ge;
		$out =~ s/($CARD_GROUPED_RE)/_pf_card_take($state, $1)/ge;
		$out =~ s/($CARD_PLAIN_RE)/_pf_card_take($state, $1)/ge;
		$out =~ s/($CARD_AMEX_RE)/_pf_card_take($state, $1)/ge;
	}

	if ($cats->{'anatomy'} && $ANATOMY_RE) {
		$out =~ s/($ANATOMY_RE)/_pf_take($state, 'ANATOMY', 'anatomy', $1)/ge;
	}

	if ($cats->{'profanity'}) {
		$out =~ s/($PROFANITY_RE)/_pf_take($state, 'PROFANITY', 'profanity', $1)/ge if $PROFANITY_RE;
		$out =~ s/($PROFANITY_MASKED_RE)/_pf_take($state, 'PROFANITY', 'profanity', $1)/ge;
	}

	if ($cats->{'custom'} && $state->{'extra_re'}) {
		my $re = $state->{'extra_re'};
		$out =~ s/($re)/_pf_take($state, 'CUSTOM', 'custom', $1)/ge;
	}

	return $out;
}

sub privacy_filter_restore($text, $state_or_map) {
	return $text unless defined $text && !ref $text;
	my $map = ref $state_or_map eq 'HASH' ? ($state_or_map->{'restore_map'} || $state_or_map) : {};
	return $text unless ref $map eq 'HASH' && %$map;
	$text =~ s/(\[\[\s*([A-Za-z][A-Za-z0-9]*_\d+)\s*\]\])/{ my $k = '[[' . uc $2 . ']]'; exists $map->{$k} ? $map->{$k} : $1 }/ge;
	return $text;
}

sub privacy_filter_report($state) {
	return { replaced => 0, counts => { map { $_ => 0 } @CATEGORIES } } unless ref $state eq 'HASH';
	my $counts = $state->{'counts'} || {};
	return {
		replaced => 0 + ($state->{'replaced'} || 0),
		counts   => { map { $_ => 0 + ($counts->{$_} || 0) } @CATEGORIES },
	};
}

# Filter a system prompt and message list for one provider call. Returns
# ($state, $filtered_system, \@filtered_messages); when the policy is off the
# state is undef and the originals are returned unchanged.
sub privacy_filter_outbound($provider, $role, $opt, $system_ref, $messages) {
	my $policy = privacy_filter_policy($provider, $role, $opt);
	return (undef, $$system_ref, $messages) unless $policy->{'enabled'};
	my $state = privacy_filter_start($policy);
	my $system = (defined $$system_ref && !ref $$system_ref)
		? privacy_filter_apply($state, $$system_ref)
		: $$system_ref;
	my @out;
	for my $m ( ref $messages eq 'ARRAY' ? @$messages : () ) {
		if (ref $m eq 'HASH' && defined $m->{'content'} && !ref $m->{'content'}) {
			push @out, { %$m, 'content' => privacy_filter_apply($state, $m->{'content'}) };
		}
		else {
			push @out, $m;
		}
	}
	return ($state, $system, \@out);
}

sub privacy_filter_text($text, $policy) {
	$policy = privacy_filter_policy('tool', '', {}) unless ref $policy eq 'HASH';
	my $state = privacy_filter_start($policy);
	my $out = privacy_filter_apply($state, $text);
	return ($out, privacy_filter_report($state));
}

# A fixed-label filter state for indexes and locator/CLI output: every category
# is on and no category uses numbered placeholders, so the same term becomes
# the same token in every run, independent of ordering or numbering.
sub privacy_filter_index_state() {
	my $policy = privacy_filter_policy('tool', 'index', {
		privacy_filter => {
			enabled    => 1,
			mode       => 'all',
			categories => { secret => 1, personal => 1, profanity => 1, anatomy => 1, custom => 1 },
			restore    => { secret => 0, personal => 0, profanity => 0, anatomy => 0, custom => 0 },
		},
	});
	return privacy_filter_start($policy);
}

# Streaming restore: hold a trailing possible placeholder ([ or [[...) until the
# next delta completes or rules it out, so a live answer never shows half a
# token or the placeholder itself when a restore mapping exists.
sub privacy_filter_stream_push($state, $kind, $piece, $sink) {
	return unless ref $sink eq 'CODE';
	return $sink->($kind, $piece) unless ref $state eq 'HASH' && ($kind eq 'text' || $kind eq 'reasoning');
	my $buf = $state->{'stream'}{$kind};
	$buf = '' unless defined $buf;
	$buf .= defined $piece ? "$piece" : '';
	my $hold = 0;
	if ($buf =~ /(\[\[[A-Z0-9_]*\]?)\z/) { $hold = length($1); }
	elsif ($buf =~ /(\[)\z/) { $hold = 1; }
	$hold = 0 if $hold > 80;
	my $emit = $hold ? substr($buf, 0, length($buf) - $hold) : $buf;
	$state->{'stream'}{$kind} = $hold ? substr($buf, length($buf) - $hold) : '';
	if (length $emit) {
		$emit = privacy_filter_restore($emit, $state);
		$sink->($kind, $emit);
	}
	return;
}

sub privacy_filter_stream_finish($state, $sink) {
	return unless ref $state eq 'HASH' && ref $sink eq 'CODE';
	my $bufs = $state->{'stream'} || {};
	for my $kind (qw(text reasoning)) {
		my $buf = $bufs->{$kind};
		next unless defined $buf && length $buf;
		my $emit = privacy_filter_restore($buf, $state);
		$sink->($kind, $emit) if length $emit;
	}
	$state->{'stream'} = {};
	return;
}

sub privacy_filter_stream_reset($state) {
	$state->{'stream'} = {} if ref $state eq 'HASH';
	return;
}

# Column names whose contents are sensitive wherever they appear. Values are
# still checked by privacy_filter_apply; this only catches whole columns such as
# password or email where even a short value should not reach the model.
my %SECRET_COLUMN_TOKEN = map { $_ => 1 } qw(
	password passwd passphrase secret token tokens credential creds privkey
	salt cookie authorization auth otp recovery seed mnemonic signatorial
	email e_mail phone mobile telephone tel address street postal zip ssn sin
	dob birth birthdate card iban routing latitude longitude location
	ip mac pubkey cosig wrapped payload encrypted
);
my %SECRET_COLUMN_EXACT = map { $_ => 1 } qw(
	key api_key apikey private_key pin_hash pin_salt ws_auth enc_file
	remote_address local_address tailnet_ip share_pubkey share_privkey
	account_number routing_number card_number access_key secret_key token_hash
);
my $SECRET_COLUMN_PATTERN = qr{
	(?:api|api_|private_|access_|secret_|token_|pin_|enc_|share_|remote_|local_|tailnet_)
	(?:key|hash|salt|auth|file|address|ip|pubkey|privkey|cosig|number)
	|xox|bearer|jwt|session|csrf|nonce
}xi;

sub privacy_filter_column_secret($column) {
	my $name = lc(defined $column ? "$column" : '');
	$name =~ s/^\s+|\s+$//g;
	return 0 unless length $name;
	return 1 if $SECRET_COLUMN_EXACT{$name};
	return 1 if $name =~ $SECRET_COLUMN_PATTERN;
	my @tokens = grep { length } split /[^a-z0-9]+/, $name;
	for my $token (@tokens) {
		return 1 if $SECRET_COLUMN_TOKEN{$token};
	}
	return 0;
}

1;
