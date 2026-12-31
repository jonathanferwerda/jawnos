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
# whose restore is off uses a fixed label ([redacted credential],
# [expletive], [redacted id]) and is not mapped back. Locator and agent output use fixed
# labels too (privacy_filter_index_state), so the same word always becomes the
# same token across calls and processes.
#
# Policy: the default applies to every remote provider; local Ollama is left
# alone unless the setting says mode "all", while a peer machine's Ollama is
# filtered like a remote provider. A setting is JSON in
# __president/privacy_filter and may override categories, restore, extra_terms
# and per-provider categories. A caller can pass opt->{privacy_filter} as 0 or a
# partial config hash for one call.
#
# Settings shape:
#   { enabled => 1, mode => 'remote'|'all'|'off',
#     categories => { secret=>1, personal=>1, profanity=>1, anatomy=>1, custom=>1, sensitive=>1 },
#     restore    => { secret=>0, personal=>1, profanity=>0, anatomy=>1, custom=>1, sensitive=>1 },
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

use Digest::SHA qw(hmac_sha256_hex sha256_hex);
use Fcntl qw(:flock O_CREAT O_EXCL O_RDWR O_WRONLY);
use File::Path qw(make_path);
use JSON::PP qw(decode_json encode_json);
use MIME::Base64 qw(decode_base64 encode_base64);

our $PRIVACY_FILTER_SCHEMA = 1;

my @CATEGORIES = qw(secret personal profanity anatomy custom sensitive);
my %DEFAULT_CATEGORIES = map { $_ => 1 } @CATEGORIES;
my %DEFAULT_RESTORE = (
	secret    => 0,
	personal  => 1,
	profanity => 0,
	anatomy   => 1,
	custom    => 1,
	sensitive => 1,
);

#{ local providers and fixed labels ------------------------------------------
my %LOCAL_PROVIDER = map { $_ => 1 } qw(ollama);

my %FIXED_TOKEN = (
	SECRET    => '[redacted credential]',
	EMAIL     => '[redacted email]',
	PHONE     => '[redacted phone]',
	ADDRESS   => '[redacted address]',
	ID        => '[redacted id]',
	ANATOMY   => '[redacted body part]',
	PROFANITY => '[expletive]',
	CUSTOM    => '[redacted term]',
	SENSITIVE => '[redacted sensitive]',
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

sub _pf_words_alt {
	my ($exact, @words) = @_;
	my @parts;
	my %seen;
	for my $word (@words) {
		$word = defined $word ? ($exact ? "$word" : lc("$word")) : '';
		$word =~ s/^\s+|\s+$//g;
		next unless length $word;
		next if $seen{$word}++;
		my @tokens = split /\s+/, $word;
		push @parts, join('\s+', map { quotemeta } @tokens);
	}
	return undef unless @parts;
	@parts = sort { length($b) <=> length($a) } @parts;
	return join('|', @parts);
}

sub _pf_words_regex {
	my (@words) = @_;
	my $alt = _pf_words_alt(0, @words);
	return () unless defined $alt;
	return qr/(?<![A-Za-z0-9])(?:$alt)(?![A-Za-z0-9])/i;
}

sub _pf_words_regex_exact {
	my (@words) = @_;
	my $alt = _pf_words_alt(1, @words);
	return () unless defined $alt;
	return qr/(?<![A-Za-z0-9])(?:$alt)(?![A-Za-z0-9])/;
}

# A known person name or custom term sitting inside a path or a code
# identifier (jawn-web, /home/jawn, table_name) is an operational name: hiding
# it would hand a tool a path that does not exist. Keep the word there, while a
# standalone mention in prose is still hidden.
sub _pf_ident_regex {
	my (@words) = @_;
	my $alt = _pf_words_alt(0, @words);
	return () unless defined $alt;
	return qr/(?<![A-Za-z0-9_\/\-])(?:$alt)(?![A-Za-z0-9_\/\-])/i;
}

sub _pf_ident_regex_exact {
	my (@words) = @_;
	my $alt = _pf_words_alt(1, @words);
	return () unless defined $alt;
	return qr/(?<![A-Za-z0-9_\/\-])(?:$alt)(?![A-Za-z0-9_\/\-])/;
}

my $ANATOMY_RE = _pf_words_regex(@ANATOMY_WORDS);
my $PROFANITY_RE = _pf_words_regex(@PROFANITY_WORDS);

# Health, financial, legal and relationship terms that identify a person's
# private circumstances even when no name or address is present.
my @SENSITIVE_WORDS = (
	'diagnosis', 'diagnosed', 'diagnose', 'prognosis', 'prescription', 'prescribed',
	'medication', 'medications', 'dosage', 'allergy', 'allergies', 'asthma', 'diabetes',
	'cancer', 'chemotherapy', 'tumor', 'tumour', 'biopsy', 'pregnancy', 'pregnant',
	'miscarriage', 'abortion', 'HIV', 'AIDS', 'herpes', 'chlamydia', 'gonorrhea',
	'syphilis', 'hepatitis', 'depression', 'anxiety', 'bipolar', 'schizophrenia',
	'autism', 'ADHD', 'PTSD', 'therapist', 'therapy', 'psychiatrist', 'psychologist',
	'counseling', 'counselling', 'rehab', 'addiction', 'overdose', 'suicidal', 'suicide',
	'bankruptcy', 'foreclosure', 'lawsuit', 'divorce', 'custody', 'probation', 'parole',
	'immigration', 'deportation', 'salary', 'net worth', 'debt', 'tax lien',
);
my $SENSITIVE_RE = _pf_words_regex(@SENSITIVE_WORDS);

# Short names that are also everyday words are matched case-sensitively so
# "Will sent it" hides Will while "will send it" stays ordinary prose.
my %AMBIGUOUS_NAME_WORDS = map { $_ => 1 } qw(
	may will mark bill rose grace hope joy art ray don dawn jack jean lee ann sue tom
	tim max guy rich bob pat mel dot gene frank summer autumn june april chase hunter
	carter mason miles parker reed cole wade drew glen glenn case lance cliff pete ted
	ned fred al ed jo sam ben dan ken
);

# ---- personal data patterns -------------------------------------------------

my $EMAIL_RE = qr{
	(?<![A-Za-z0-9._%+\-])
	[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}
	(?![A-Za-z0-9._%+\-])
}x;

my $EMAIL_SPACED_RE = qr{
	(?<![A-Za-z0-9._%+\-])
	[A-Za-z0-9._%+\-]+\s*@\s*[A-Za-z0-9\-]+(?:\s*\.\s*[A-Za-z0-9\-]+)*\s*\.\s*[A-Za-z]{2,}
	(?![A-Za-z0-9._%+\-])
}xi;

my $EMAIL_OBFUSCATED_RE = qr{
	(?<![A-Za-z0-9._%+\-])
	[A-Za-z0-9._%+\-]*[A-Za-z][A-Za-z0-9._%+\-]*
	\s*(?:\[\s*at\s*\]|\(\s*at\s*\)|\s+at\s+)\s*
	[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?
	(?:
		\s*(?:\[\s*dot\s*\]|\(\s*dot\s*\)|\s+dot\s*|\.)\s*[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?
	)*
	\s*(?:\[\s*dot\s*\]|\(\s*dot\s*\)|\s+dot\s*|\.)\s*[A-Za-z]{2,}
	(?![A-Za-z0-9._%+\-])
}xi;

my $PHONE_NA_RE = qr{
	(?<![\dA-Za-z])
	(?:\+?1[\s.\-]?)?
	(?:\(\d{3}\)|\d{3})[\s.\-]?\d{3}[\s.\-]?\d{4}
	(?:\s*(?:x|ext\.?|extension)\s*\d{1,6})?
	(?![\dA-Za-z])
}xi;

my $PHONE_INTL_RE = qr{
	(?<![\dA-Za-z])
	\+\d{1,3}[\s.\-]?
	(?:\(\d{1,4}\)[\s.\-]?)?
	(?:\d[\s.\-]?){6,14}\d
	(?:\s*(?:x|ext\.?|extension)\s*\d{1,6})?
	(?![\dA-Za-z])
}xi;

my $PHONE_LOCAL_RE = qr{
	(?<![-\dA-Za-z.])
	\d{3}[\s.\-]?\d{4}
	(?:\s*(?:x|ext\.?|extension)\s*\d{1,6})?
	(?![\d.A-Za-z])
}xi;

my $PHONE_UK_RE = qr{
	(?<![\dA-Za-z])
	0\d{2,4}[\s\-]\d{3,4}[\s\-]\d{3,4}
	(?:\s*(?:x|ext\.?|extension)\s*\d{1,6})?
	(?![\dA-Za-z])
}x;

my $PHONE_LABELLED_RE = qr{
	(?<![\dA-Za-z])
	(?:phone|tel|telephone|mobile|cell|fax)\s*[:#]?\s*
	\+?[\d][\d\s().\-]{5,20}\d
	(?:\s*(?:x|ext\.?|extension)\s*\d{1,6})?
	(?![\dA-Za-z])
}xi;

my $ADDRESS_SUFFIX = qr{
	street|st\.?|road|rd\.?|avenue|ave\.?|boulevard|blvd\.?|lane|ln\.?|
	drive|dr\.?|court|ct\.?|way|place|pl\.?|terrace|ter\.?|circle|cir\.?|
	highway|hwy\.?|parkway|pkwy\.?|plaza|plz\.?|trail|trl\.?|path|loop|
	square|sq\.?|park|ridge|rdg\.?|crescent|cres\.?|close|mews|esplanade|esp\.?|
	alley|aly\.?|row|run|bend|chase|cove|glen|heights|hts\.?|landing|lndg\.?|
	point|pt\.?|view|vista|walk|wharf|
	rue|calle|avenida|strasse|straße|via|piazza|chemin|quai|cours|allee|allée|
	rua|ulitsa|jalan|straat|weg|gasse|platz
}xi;

my $ADDRESS_RE = qr{
	(?<![A-Za-z0-9])
	(?:
		(?:p\.?\s*o\.?\s*box|post\s+office\s+box)\s*#?\s*\d{1,10}
		|
		(?:(?:apt\.?|apartment|suite|ste\.?|unit|flat|room|rm\.?|\#)\s*[A-Za-z0-9\-]{1,8}\s*[,.]?\s*)?
		\d{1,6}[A-Za-z]?[ ]+
		(?:[A-Za-z0-9][A-Za-z0-9.'\-]*\s+){0,5}
		(?:$ADDRESS_SUFFIX)(?![A-Za-z0-9(])
	)
	(?:[,\s]+(?:apt\.?|apartment|suite|ste\.?|unit|flat|room|rm\.?|\#)\s*[A-Za-z0-9\-]{1,8})?
}xi;

my $ADDRESS_LOCAL_RE = qr{
	(?<![A-Za-z0-9])
	(?:\d{1,6}[A-Za-z]?[ ]+)
	(?:rue|calle|avenida|strasse|straße|via|piazza|chemin|quai|cours|allee|allée|
	   rua|ulitsa|jalan|straat|weg|gasse|platz)\b
	(?:\s+[A-Za-z0-9][A-Za-z0-9.'\-]*){1,5}
}xi;

my $COORD_PAIR_RE = qr{
	(?<![\d.])
	-?(?:90(?:\.0+)?|[1-8]?\d(?:\.\d{2,}))
	\s*,\s*
	-?(?:180(?:\.0+)?|1[0-7]\d(?:\.\d{2,})|\d{1,2}(?:\.\d{2,}))
	(?![\d.])
}x;

my $COORD_LABELLED_RE = qr{
	\b(?:lat(?:itude)?|lng|lon(?:gitude)?)\s*[:=]?\s*-?\d{1,3}\.\d{2,}\b
}xi;

my $COORD_DMS_RE = qr{
	(?<![\dA-Za-z])
	\d{1,3}\s*[°º]\s*\d{1,2}\s*['′’]\s*(?:\d{1,2}(?:\.\d+)?\s*["″”])?\s*[NSEW]
	(?![A-Za-z0-9])
}xi;

my $POSTAL_RE = qr{
	(?:
		\b(?:zip(?:\s+code)?|postal(?:\s+code)?|postcode)\s*[:#]?\s*\d{4,6}(?:-\d{3,4})?
		|
		\b[A-Z][a-z]+(?:\s+[A-Z][a-z]+)*,\s*[A-Z]{2}\s+\d{5}(?:-\d{4})?
		|
		\b\d{5}-\d{4}\b
		|
		\b[ABCEGHJKLMNPRSTVXY]\d[ABCEGHJ-NPRSTV-Z]\s?\d[ABCEGHJ-NPRSTV-Z]\d\b
		|
		\b(?:GIR\s?0AA|[A-Z]{1,2}\d[A-Z\d]?\s?\d[A-Z]{2})\b
	)
}xi;

my $IPV4_RE = qr{
	(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])
}x;

my $IPV6_RE = qr{
	# The boundary excludes every letter and digit, not only hex and ':': a Perl
	# package or method name like Manager::action holds a hex-looking run after
	# '::' (::ac) that is not an IPv6 address.
	(?<![0-9A-Za-z:])
	(?:
		(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}
		|(?:[0-9A-Fa-f]{1,4}:){1,7}:
		|(?:[0-9A-Fa-f]{1,4}:){1,6}:[0-9A-Fa-f]{1,4}
		|(?:[0-9A-Fa-f]{1,4}:){1,5}(?::[0-9A-Fa-f]{1,4}){1,2}
		|(?:[0-9A-Fa-f]{1,4}:){1,4}(?::[0-9A-Fa-f]{1,4}){1,3}
		|(?:[0-9A-Fa-f]{1,4}:){1,3}(?::[0-9A-Fa-f]{1,4}){1,4}
		|(?:[0-9A-Fa-f]{1,4}:){1,2}(?::[0-9A-Fa-f]{1,4}){1,5}
		|[0-9A-Fa-f]{1,4}:(?::[0-9A-Fa-f]{1,4}){1,6}
		|:(?::[0-9A-Fa-f]{1,4}){1,7}
	)
	(?![0-9A-Za-z:])
}x;

my $MAC_RE = qr{
	(?<![0-9A-Fa-f])
	(?:(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}|(?:[0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4})
	(?![0-9A-Fa-f])
}x;

my $HOME_PATH_RE = qr{
	(?<![A-Za-z0-9._-])(?:/(?:home|Users)/[A-Za-z0-9._\-]+|[A-Za-z]:\\Users\\[^\\\s"'<>]+)
}xi;

my $HOSTNAME_RE = qr{
	(?<![A-Za-z0-9.\-])
	(?:[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?\.)+
	(?:local|lan|internal|intranet|corp|private|home|home\.arpa|localdomain|house|jawnos|ts\.net|tailnet\.ts\.net)
	(?![A-Za-z0-9.\-])
}xi;

my $IBAN_RE = qr{
	(?<![A-Za-z0-9])
	[A-Z]{2}\d{2}(?:[ ]?[A-Z0-9]{4}){2,7}(?:[ ]?[A-Z0-9]{1,4})?
	(?![A-Za-z0-9])
}x;

my $ID_RE = qr{
	(?<![\dA-Za-z])
	(?:
		\d{3}-\d{2}-\d{4}
		| \d{3}[\s-]\d{3}[\s-]\d{3}
		| \d{2}-\d{7}
		| [A-Z]{2}\d{2}[A-Z0-9]{10,30}
	)
	(?![\dA-Za-z])
}xi;

my $DOB_RE = qr{
	\b(?:d\.?o\.?b\.?|date\s+of\s+birth|born)\s*[:=]?\s*
	(?:\d{1,4}[-/.]\d{1,2}[-/.]\d{1,4}|\d{1,2}\s+[A-Za-z]{3,9},?\s+\d{2,4}|[A-Za-z]{3,9}\s+\d{1,2},?\s+\d{2,4})
	\b
}xi;

my $VIN_RE = qr{
	\b(?:vin|vehicle\s+identification\s+number)\s*[:#]?\s*[A-HJ-NPR-Z0-9]{17}\b
}xi;

my $CARD_GROUPED_RE = qr{(?<!\d)(?:\d{4}[ -]){3}\d{4}(?!\d)};
my $CARD_AMEX_GROUPED_RE = qr{(?<!\d)3[47]\d{2}[ -]\d{6}[ -]\d{5}(?!\d)};
my $CARD_PLAIN_RE   = qr{(?<!\d)[3-6]\d{12,18}(?!\d)};
my $CARD_AMEX_RE    = qr{(?<!\d)3[47]\d{13}(?!\d)};

# Credential shapes that are worth hiding even when no label is attached.
my @SECRET_RES = (
	qr/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----/s,
	qr/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,
	qr/(?<![A-Z0-9])AKIA[0-9A-Z]{16}(?![A-Z0-9])/,
	qr/(?<![A-Za-z0-9])LTAI[0-9A-Za-z]{12,}/,
	qr/(?<![A-Za-z0-9_])ghp_[A-Za-z0-9]{36}(?![A-Za-z0-9])/,
	qr/(?<![A-Za-z0-9_])gh[ousr]_[A-Za-z0-9]{20,}/,
	qr/(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}/,
	qr/(?<![A-Za-z0-9_])sk-[A-Za-z0-9_-]{20,}/,
	qr/(?<![A-Za-z0-9_])[sr]k_(?:live|test)_[A-Za-z0-9]{10,}/i,
	qr/(?<![A-Za-z0-9_])GOCSPX-[A-Za-z0-9_-]{10,}/,
	qr/(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{10,}/,
	qr/(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])/,
	qr/(?<![A-Za-z0-9])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])/,
	qr/\bBearer\s+[A-Za-z0-9._~+\/=_-]{12,}/i,
	qr/\bticket\s*=\s*[0-9a-f]{8}-[0-9a-f-]{20,}/i,
);

# An Authorization header with a scheme and token must be redacted whole,
# before the label=value rule consumes the scheme and leaves the token behind.
my $AUTH_SCHEME_RE = qr{
	\b(?:Proxy-)?Authorization\s*[:=]\s*(?:Bearer|Basic|Digest|Token)\s+[^\s"',;]{4,}
}xi;

# scheme://user:password@host — keep the scheme and host, hide the userinfo.
my $URI_CRED_RE = qr{
	([A-Za-z][A-Za-z0-9+.\-]*://)([^\s/\@:]+):([^\s/\@]+)\@
}x;

my $CREDENTIAL_RE = qr{
	(?<![A-Za-z0-9\$])["']?
	((?:[A-Za-z0-9]+[_-]+)*
		(?:password|passwd|passphrase|passcode|pass|pwd|pin|secret|token|api[\s_-]?key|apikey|
		   credential|signatorial|authorization|set[\s_-]?cookie|cookie|authentication|auth|signature|sig|
		   secret[\s_-]?access[\s_-]?key|secret[\s_-]?key|private[\s_-]?key|access[\s_-]?key|
		   session[\s_-]?key|signing[\s_-]?key|master[\s_-]?key|encryption[\s_-]?key))
	["']?\s*(?:=>|[:=])\s*
	(?:
		"((?:\\.|[^"\\])*)"
		| '((?:\\.|[^'\\])*)'
		| ([^\s"',;]{3,})
	)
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
	$out{'sensitive_terms'} = [ @{ ref $base->{'sensitive_terms'} eq 'ARRAY' ? $base->{'sensitive_terms'} : [] } ];
	$out{'known_places'} = [ @{ ref $base->{'known_places'} eq 'ARRAY' ? $base->{'known_places'} : [] } ];
	$out{'providers'} = { %{ ref $base->{'providers'} eq 'HASH' ? $base->{'providers'} : {} } };
	$out{'vault'} = { %{ ref $base->{'vault'} eq 'HASH' ? $base->{'vault'} : { enabled => 1, ttl => 14400, refresh => 1800 } } };
	$out{'media'} = { %{ ref $base->{'media'} eq 'HASH' ? $base->{'media'} : { image => 1, audio => 0, video => 1, files => 1, documents => 1 } } };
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
	for my $key (qw(sensitive_terms known_places)) {
		if (exists $over->{$key}) {
			my $terms = $over->{$key};
			$terms = [ split /,/, $terms ] if defined $terms && !ref $terms;
			$out{$key} = _pf_merge_extra_terms([], ref $terms eq 'ARRAY' ? $terms : []);
		}
	}
	if (exists $over->{'known_names'}) {
		$out{'known_names'} = _pf_bool($over->{'known_names'}, 1);
	}
	if (ref $over->{'media'} eq 'HASH') {
		for my $key (qw(image audio video files documents)) {
			$out{'media'}{$key} = _pf_bool($over->{'media'}{$key}, $key eq 'audio' ? 0 : 1)
				if exists $over->{'media'}{$key};
		}
	}
	if (ref $over->{'providers'} eq 'HASH') {
		for my $name ( keys %{ $over->{'providers'} } ) {
			next unless ref $over->{'providers'}{$name} eq 'HASH';
			$out{'providers'}{lc $name} = $over->{'providers'}{$name};
		}
	}
	if (exists $over->{'vault'}) {
		my $v = $over->{'vault'};
		if (!ref $v) {
			$out{'vault'}{'enabled'} = _pf_bool($v, 1);
		}
		elsif (ref $v eq 'HASH') {
			if (exists $v->{'enabled'}) {
				$out{'vault'}{'enabled'} = _pf_bool($v->{'enabled'}, $out{'vault'}{'enabled'});
			}
			if (defined $v->{'ttl'} && !ref $v->{'ttl'} && $v->{'ttl'} =~ /^\d+$/) {
				my $ttl = $v->{'ttl'} + 0;
				$ttl = 60 if $ttl < 60;
				$ttl = 17400 if $ttl > 17400;
				$out{'vault'}{'ttl'} = $ttl;
			}
			if (defined $v->{'refresh'} && !ref $v->{'refresh'} && $v->{'refresh'} =~ /^\d+$/) {
				my $r = $v->{'refresh'} + 0;
				$r = 30 if $r < 30;
				my $ttl = $out{'vault'}{'ttl'} || 14400;
				$r = $ttl if $r > $ttl;
				$out{'vault'}{'refresh'} = $r;
			}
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
		sensitive_terms => [],
		known_places => [],
		known_names => 1,
		media       => { image => 1, audio => 0, video => 1, files => 1, documents => 1 },
		providers   => {},
		vault       => { enabled => 1, ttl => 14400, refresh => 1800 },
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

my $PRIVACY_SETTINGS_CACHE;

# The house database path. A tool launched from outside the checkout (an MCP
# server started in $HOME, for one) still reads the repo's own settings and
# known names, so the in-process and subprocess filters agree on what to hide.
sub _pf_db_path {
	my $rel = 'database/jawnos.db';
	return $rel if -f $rel;
	my $self = defined __FILE__ ? __FILE__ : '';
	if (length $self) {
		require Cwd;
		my $abs = Cwd::abs_path($self);
		$abs = $self unless defined $abs && length $abs;
		if ($abs =~ m{^(.*)/lib/JawnOS/Domain/PrivacyFilter\.pm$}) {
			my $p = "$1/$rel";
			return $p if -f $p;
		}
	}
	return $rel;
}

sub _pf_settings_ttl {
	my $v = $ENV{'JAWNOS_PRIVACY_SETTINGS_TTL'};
	return 5 unless defined $v && length $v;
	return $v + 0 if $v =~ /^\d+$/;
	return 0 if $v =~ /^(?:off|no|false)$/i;
	return 5;
}

sub privacy_filter_settings() {
	if (defined &subs::setting_grabber) {
		my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'privacy_filter', device => 'all' }) };
		return privacy_filter_config($raw);
	}
	# A pure CLI/index process has no app boot: read the house row directly
	# rather than loading Name.pm through an AUTOLOAD. A filter policy is built
	# for every tool and index call, so that read is cached briefly instead of
	# opening SQLite each time.
	my $path = (defined $ENV{'JAWNOS_DB_FILE'} && length $ENV{'JAWNOS_DB_FILE'})
		? $ENV{'JAWNOS_DB_FILE'} : _pf_db_path();
	my $now = time;
	my $ttl = _pf_settings_ttl();
	if ($ttl > 0 && ref $PRIVACY_SETTINGS_CACHE eq 'HASH'
		&& ($PRIVACY_SETTINGS_CACHE->{'path'} // '') eq $path
		&& ($PRIVACY_SETTINGS_CACHE->{'at'} || 0) > $now - $ttl) {
		return privacy_filter_config($PRIVACY_SETTINGS_CACHE->{'raw'});
	}
	my $raw;
	if (-f $path) {
		$raw = eval {
			require DBI;
			my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
				RaiseError => 0, PrintError => 0, ReadOnly => 1,
			});
			if (!$dbh) { undef }
			else {
				my $val;
				for my $q (
					'select value from settings where app = ? and setting = ? and device = ? order by timestamp desc, id desc limit 1',
					'select value from settings where app = ? and setting = ? order by timestamp desc, id desc limit 1',
				) {
					my $sth = $dbh->prepare($q);
					next unless $sth;
					my @b = $q =~ /device/ ? ('__president', 'privacy_filter', 'all') : ('__president', 'privacy_filter');
					if ($sth->execute(@b)) {
						($val) = $sth->fetchrow_array;
						last if defined $val && length $val;
					}
				}
				eval { $dbh->disconnect };
				$val;
			}
		};
	}
	my $cfg = privacy_filter_config($raw);
	$PRIVACY_SETTINGS_CACHE = { path => $path, at => $now, raw => $raw } if $ttl > 0;
	return $cfg;
}

sub _pf_merge_extra_terms {
	my ($base, @extra) = @_;
	my (@out, %seen);
	for my $list ($base, @extra) {
		next unless ref $list eq 'ARRAY';
		for my $t (@$list) {
			next if ref $t;
			$t = defined $t ? "$t" : '';
			$t =~ s/^\s+|\s+$//g;
			$t =~ s/\s+/ /g;
			next unless length $t;
			$t = substr($t, 0, 120);
			next if $seen{lc $t}++;
			push @out, $t;
		}
	}
	return \@out;
}

my $PRIVACY_NAMES_CACHE;

# Fixture people rows (test, testing, Email Tester, phase1-test, ...) are
# test data, not names to hide: hiding "test" would mangle test names, TAP
# lines and code words in tool and locator output.
sub _pf_fixture_name {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name;
	my $n = lc "$name";
	$n =~ s/[^a-z0-9]+/ /g;
	$n =~ s/^\s+|\s+$//g;
	return 1 if $n eq 'test' || $n eq 'testing' || $n eq 'testings' || $n eq 'testingser';
	return 1 if $n =~ /^(?:email )?test(?:er|ing|ings|ingser)?$/;
	return 1 if $n =~ /^phase ?\d+ ?test(?:er)?$/;
	return 1 if $n =~ /^test (?:user|person|resident|citizen|account)$/;
	return 1 if $n =~ /^email (?:test|tester|account|user)$/;
	return 0;
}

# Contact columns are not always person names: device and app labels (desktop,
# phone, self, ...) and email addresses would otherwise hide ordinary words in
# every prompt and tool result. Fixture rows and these obvious non-names are
# skipped; a real person name is still hidden.
my %PF_NON_NAME_WORDS = map { $_ => 1 } qw(
	self me you system admin administrator house home local remote device dev desktop
	laptop phone mobile tablet watch hub server coding pen guide voice mail sms chat
	calendar weather clock camera music store health office market budget folders files
	settings configure email password secret token null none unknown
);

sub _pf_name_candidate {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name;
	my $n = "$name";
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/\s+/ /g;
	return 0 unless length $n;
	return 0 if $n =~ /^[\d\W_]+$/;
	return 0 if _pf_fixture_name($n);
	return 0 if $n =~ /\@/ || $n =~ m{^(?:https?|ftp)://}i;
	return 0 if $n =~ /^\+?[\d\s().\-]{7,}$/;
	return 0 if $n =~ /^[a-z][a-z0-9._-]*$/ && $PF_NON_NAME_WORDS{$n};
	return 1;
}

my @KNOWN_NAME_SOURCES = (
	[ 'people', 'name' ],
	[ 'mailbox', 'contact' ],
	[ 'mailbox', 'person' ],
	[ 'pen_messages', 'contact' ],
	[ 'pen_messages', 'person' ],
	[ 'store_order', 'customer_name' ],
	[ 'store_shift', 'associate' ],
	[ 'store_shift', 'closed_by' ],
	[ 'appointments', 'account' ],
	[ 'appointments', 'vendor' ],
	[ 'office_document', 'person' ],
	[ 'office_document', 'owner' ],
);

# Known person names from the house's own people and contact tables (or the
# JAWNOS_PRIVACY_NAMES test hook), merged into extra_terms so free-text names
# are hidden without every caller editing the setting. Read-only and cached;
# never warns or dies when the database is absent.
sub privacy_filter_known_names() {
	my $env = $ENV{'JAWNOS_PRIVACY_NAMES'};
	if (defined $env) {
		my (%seen, @out);
		for my $t (split /[,\n]/, "$env") {
			$t =~ s/^\s+|\s+$//g;
			$t =~ s/\s+/ /g;
			next unless _pf_name_candidate($t);
			$t = substr($t, 0, 120);
			next if $seen{lc $t}++;
			push @out, $t;
		}
		return \@out;
	}
	my $now = time;
	if (ref $PRIVACY_NAMES_CACHE eq 'HASH' && ($PRIVACY_NAMES_CACHE->{'at'} || 0) > $now - 60) {
		return $PRIVACY_NAMES_CACHE->{'names'};
	}
	my @names;
	if (defined &subs::db_select) {
		my %by_table;
		for my $src (@KNOWN_NAME_SOURCES) {
			push @{ $by_table{$src->[0]} }, $src->[1];
		}
		for my $table (sort keys %by_table) {
			my $rows = eval { &subs::db_select($table)->hashes };
			next unless ref $rows eq 'ARRAY';
			for my $r (@$rows) {
				next unless ref $r eq 'HASH';
				for my $col (@{ $by_table{$table} }) {
					push @names, $r->{$col}
						if defined $r->{$col} && !ref $r->{$col};
				}
			}
		}
	}
	unless (@names) {
		my $path = (defined $ENV{'JAWNOS_DB_FILE'} && length $ENV{'JAWNOS_DB_FILE'})
			? $ENV{'JAWNOS_DB_FILE'} : _pf_db_path();
		if (-f $path) {
			eval {
				require DBI;
				my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
					RaiseError => 0, PrintError => 0, ReadOnly => 1,
				});
				if ($dbh) {
					for my $src (@KNOWN_NAME_SOURCES) {
						my ($table, $col) = @$src;
						my $sth = $dbh->prepare("select distinct \"$col\" from \"$table\"");
						next unless $sth && $sth->execute;
						while (my ($n) = $sth->fetchrow_array) {
							push @names, $n if defined $n;
						}
						eval { $sth->finish };
					}
					eval { $dbh->disconnect };
				}
				1;
			};
		}
	}
	my (%seen, @clean);
	for my $n (@names) {
		next if ref $n;
		$n = "$n";
		$n =~ s/^\s+|\s+$//g;
		$n =~ s/\s+/ /g;
		next unless _pf_name_candidate($n);
		$n = substr($n, 0, 120);
		next if $seen{lc $n}++;
		push @clean, $n;
		last if @clean >= 500;
	}
	$PRIVACY_NAMES_CACHE = { at => $now, names => \@clean };
	return \@clean;
}

sub privacy_filter_known_places {
	my ($cfg) = @_;
	my @places;
	if (defined $ENV{'JAWNOS_PRIVACY_PLACES'}) {
		push @places, split /[,\n]/, "$ENV{'JAWNOS_PRIVACY_PLACES'}";
	}
	if (ref $cfg eq 'HASH' && ref $cfg->{'known_places'} eq 'ARRAY') {
		push @places, @{ $cfg->{'known_places'} };
	}
	return _pf_merge_extra_terms([], \@places);
}

sub _pf_known_sensitive_terms {
	my ($cfg) = @_;
	my @terms;
	if (defined $ENV{'JAWNOS_PRIVACY_SENSITIVE'}) {
		push @terms, split /[,\n]/, "$ENV{'JAWNOS_PRIVACY_SENSITIVE'}";
	}
	if (ref $cfg eq 'HASH' && ref $cfg->{'sensitive_terms'} eq 'ARRAY') {
		push @terms, @{ $cfg->{'sensitive_terms'} };
	}
	return _pf_merge_extra_terms([], \@terms);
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
	my $remote = $LOCAL_PROVIDER{$p} ? 0 : 1;

	my $over = ref $cfg->{'providers'} eq 'HASH' ? ($cfg->{'providers'}{$p} || $cfg->{'providers'}{'*'}) : undef;
	if (ref $over eq 'HASH') {
		$cfg = $pf_merge_config->($cfg, $over);
	}

	my $known = _pf_bool($cfg->{'known_names'}, 1) ? privacy_filter_known_names() : [];
	my (@known_ci, @known_case);
	for my $n (@$known) {
		next if ref $n;
		my $s = "$n";
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		if ($AMBIGUOUS_NAME_WORDS{lc $s} && $s !~ /\s/) {
			push @known_case, ucfirst(lc $s);
		}
		else { push @known_ci, $s; }
	}
	my $places = privacy_filter_known_places($cfg);
	my $extra_terms = _pf_merge_extra_terms($cfg->{'extra_terms'}, \@known_ci, $places);
	my $extra_terms_case = _pf_merge_extra_terms([], \@known_case);
	my $sensitive_terms = _pf_known_sensitive_terms($cfg);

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
		extra_terms => $extra_terms,
		extra_terms_case => $extra_terms_case,
		sensitive_terms => $sensitive_terms,
		media       => {
			map { $_ => _pf_bool($cfg->{'media'}{$_}, $_ eq 'audio' ? 0 : 1) }
				qw(image audio video files documents)
		},
		vault       => _pf_vault_cfg($cfg),
	};
}

# ---- scoped privacy vault ---------------------------------------------------
# A thread-scoped placeholder map, sealed at rest with this machine's house
# key (~/.house.key). The scope id is a locator, not a secret: the seal key
# comes from the key file and the id is bound into the AAD, so another thread
# or another machine cannot open the file by naming the scope. Files live
# under the XDG state dir, because ~/.president is wiped at boot. The expiry
# slides on activity: a live thread keeps its map, an idle one is dropped
# after the TTL (under five hours).
my $PV_PREFIX = 'PV1:';
my $PV_AAD = 'jawnos-privacy-vault-v1';
my $PV_DEFAULT_TTL = 14400;
my $PV_DEFAULT_REFRESH = 1800;

sub _pf_vault_cfg {
	my ($policy) = @_;
	my $v = (ref $policy eq 'HASH' && ref $policy->{'vault'} eq 'HASH') ? $policy->{'vault'} : {};
	my $ttl = (defined $v->{'ttl'} && !ref $v->{'ttl'} && $v->{'ttl'} =~ /^\d+$/) ? $v->{'ttl'} + 0 : $PV_DEFAULT_TTL;
	$ttl = 1 if $ttl < 1;
	$ttl = 17400 if $ttl > 17400;
	my $refresh = (defined $v->{'refresh'} && !ref $v->{'refresh'} && $v->{'refresh'} =~ /^\d+$/) ? $v->{'refresh'} + 0 : $PV_DEFAULT_REFRESH;
	$refresh = 1 if $refresh < 1;
	$refresh = $ttl if $refresh > $ttl;
	return {
		enabled => _pf_bool($v->{'enabled'}, 1) ? 1 : 0,
		ttl     => $ttl,
		refresh => $refresh,
	};
}

sub _pv_state_dir {
	my $override = $ENV{'JAWNOS_PRIVACY_VAULT_DIR'};
	return $override if defined $override && length $override;
	my $base = $ENV{'XDG_STATE_HOME'};
	$base = '' unless defined $base && length $base;
	$base = "$ENV{'HOME'}/.local/state" unless length $base || !(defined $ENV{'HOME'} && length $ENV{'HOME'});
	return '' unless length $base;
	return "$base/jawnos/privacy-vault";
}

sub _pv_file {
	my ($scope) = @_;
	return '' unless defined $scope && length $scope;
	my $dir = _pv_state_dir();
	return '' unless length $dir;
	return $dir . '/' . sha256_hex("jawnos-privacy-scope\0" . $scope) . '.sealed';
}

sub _pv_house_key {
	my $override = $ENV{'JAWNOS_HOUSE_KEY_FILE'};
	my $home = (defined $ENV{'HOME'} && length $ENV{'HOME'}) ? $ENV{'HOME'} : '';
	my $path = (defined $override && length $override) ? $override
		: (length $home ? "$home/.house.key" : '');
	return undef unless length $path;
	my $read = sub {
		return '' unless -e $path;
		my $key = '';
		if (open(my $fh, '<', $path)) { local $/; $key = <$fh>; close $fh; }
		$key = '' unless defined $key;
		$key =~ s/\s+//g;
		return length $key ? $key : '';
	};
	my $key = $read->();
	return $key if length $key;
	return undef if -e $path;
	my $raw = '';
	if (eval { require Crypt::PRNG; $raw = Crypt::PRNG::random_bytes(32); 1 }) { }
	elsif (open(my $r, '<', '/dev/urandom')) { binmode $r; read($r, $raw, 32); close $r; }
	return undef unless defined $raw && length($raw) >= 16;
	my $fresh = unpack('H*', $raw);
	my $ok = eval {
		sysopen(my $fh, $path, O_CREAT | O_EXCL | O_WRONLY, 0600) or die "open: $!";
		print $fh $fresh;
		close $fh;
		1;
	};
	return $fresh if $ok;
	# Another process made the key first; use it rather than drawing another.
	$key = $read->();
	return length $key ? $key : undef;
}

sub privacy_vault_scope_new {
	my $raw = '';
	if (eval { require Crypt::PRNG; $raw = Crypt::PRNG::random_bytes(16); 1 }) { }
	elsif (open(my $r, '<', '/dev/urandom')) { binmode $r; read($r, $raw, 16); close $r; }
	return unpack('H*', $raw) if defined $raw && length($raw) >= 8;
	return substr(sha256_hex(join("\0", time(), $$, rand(), {})), 0, 32);
}

sub privacy_vault_scope_valid {
	my ($scope) = @_;
	return '' unless defined $scope && !ref $scope && length $scope;
	$scope = "$scope";
	return '' unless $scope =~ /^[A-Za-z0-9._:-]{4,120}$/;
	return $scope;
}

# A stable scope id for a named agent thread (for example a Coding
# conversation). Unique per thread on this machine and stable across runs.
sub privacy_scope_for_thread {
	my ($kind, $name) = @_;
	$kind = (defined $kind && !ref $kind) ? "$kind" : '';
	$name = (defined $name && !ref $name) ? "$name" : '';
	$kind =~ s/[^A-Za-z0-9._-]/_/g;
	$name =~ s/[^A-Za-z0-9._-]/_/g;
	# A stable thread locator, not a secret: key rotation must not rename a
	# live thread's scope. The seal key still comes from the house key.
	return substr(sha256_hex("jawnos-thread-scope-v2\0" . $kind . "\0" . $name), 0, 32);
}

sub _pv_seal {
	my ($secret, $scope, $plain) = @_;
	return undef unless defined $plain && defined $scope && length $scope;
	return undef unless defined $secret && length $secret;
	my $ok = eval {
		require Crypt::KeyDerivation;
		require Crypt::AuthEnc::GCM;
		require Crypt::PRNG;
		1;
	};
	return undef unless $ok;
	my $salt = Crypt::PRNG::random_bytes(16);
	my $iv = Crypt::PRNG::random_bytes(12);
	my $key = eval { Crypt::KeyDerivation::pbkdf2($secret, $salt, 10000, 'SHA256', 32) };
	return undef unless defined $key && length($key) == 32;
	my ($ct, $tag) = eval {
		Crypt::AuthEnc::GCM::gcm_encrypt_authenticate('AES', $key, $iv, $PV_AAD . "\0" . $scope, $plain);
	};
	return undef unless defined $ct && defined $tag;
	return $PV_PREFIX . encode_base64($salt . $iv . $tag . $ct, '');
}

sub _pv_open {
	my ($secret, $scope, $blob) = @_;
	return undef unless defined $blob && index($blob, $PV_PREFIX) == 0;
	return undef unless defined $scope && length $scope;
	return undef unless defined $secret && length $secret;
	my $ok = eval { require Crypt::KeyDerivation; require Crypt::AuthEnc::GCM; 1 };
	return undef unless $ok;
	my $raw = eval { decode_base64(substr($blob, length $PV_PREFIX)) };
	return undef unless defined $raw && length($raw) >= 44;
	my ($salt, $iv, $tag, $ct) = (substr($raw, 0, 16), substr($raw, 16, 12), substr($raw, 28, 16), substr($raw, 44));
	my $key = eval { Crypt::KeyDerivation::pbkdf2($secret, $salt, 10000, 'SHA256', 32) };
	return undef unless defined $key && length($key) == 32;
	my $plain = eval {
		Crypt::AuthEnc::GCM::gcm_decrypt_verify('AES', $key, $iv, $PV_AAD . "\0" . $scope, $ct, $tag);
	};
	return defined $plain ? $plain : undef;
}

sub _pv_scope_secret {
	my ($scope) = @_;
	my $house = _pv_house_key();
	return undef unless defined $house && length $house;
	return $house . "\0" . $PV_AAD . "\0" . $scope;
}

sub _pv_scope_key {
	my ($scope) = @_;
	my $secret = _pv_scope_secret($scope);
	$secret = 'jawnos-no-house-key' . "\0" . $PV_AAD . "\0" . $scope unless defined $secret && length $secret;
	return $secret;
}

sub _pv_read {
	my ($scope) = @_;
	my $file = _pv_file($scope);
	return undef unless length $file && -f $file;
	my $blob = '';
	if (open(my $fh, '<', $file)) { local $/; $blob = <$fh>; close $fh; }
	return undef unless defined $blob && length $blob;
	my $secret = _pv_scope_secret($scope);
	return undef unless defined $secret;
	my $plain = _pv_open($secret, $scope, $blob);
	return undef unless defined $plain;
	my $data = eval { decode_json($plain) };
	return undef unless ref $data eq 'HASH' && ref $data->{'entries'} eq 'HASH';
	return $data;
}

sub _pv_merge_entries {
	my ($state, $entries) = @_;
	return unless ref $state eq 'HASH' && ref $entries eq 'HASH';
	$state->{'restore_map'} = {} unless ref $state->{'restore_map'} eq 'HASH';
	$state->{'seen'} = {} unless ref $state->{'seen'} eq 'HASH';
	for my $tok (keys %$entries) {
		next unless $tok =~ /^\[\[([A-Z]+)_[0-9A-Fa-f]+\]\]$/;
		my $e = $entries->{$tok};
		next unless ref $e eq 'HASH' && defined $e->{'val'} && !ref $e->{'val'};
		my $val = $e->{'val'};
		my $prefix = $1;
		$state->{'restore_map'}{$tok} = $val;
		$state->{'seen'}{ $prefix . "\0" . $val } = $tok;
	}
	return;
}

sub _pv_reload_into {
	my ($state) = @_;
	return unless ref $state eq 'HASH' && defined $state->{'scope'} && !$state->{'vault_broken'};
	my $data = _pv_read($state->{'scope'});
	return unless ref $data eq 'HASH';
	_pv_merge_entries($state, $data->{'entries'});
	return;
}

# Old vault files left by threads that are never reopened are swept by age:
# mtime is the last write or refresh, and the maximum TTL is under 5h.
sub _pv_sweep {
	my ($dir) = @_;
	return unless defined $dir && length $dir && -d $dir;
	my $cutoff = time() - 18000;
	for my $path (glob("$dir/*.sealed")) {
		my $mtime = (stat($path))[9];
		next unless defined $mtime && $mtime < $cutoff;
		unlink $path;
	}
	return;
}

sub _pv_write {
	my ($state) = @_;
	return 0 unless ref $state eq 'HASH' && defined $state->{'scope'};
	my $scope = $state->{'scope'};
	my $cfg = $state->{'vault_cfg'} || { enabled => 0, ttl => $PV_DEFAULT_TTL };
	return 0 unless $cfg->{'enabled'} && !$state->{'vault_broken'};
	my $secret = _pv_scope_secret($scope);
	return 0 unless defined $secret;
	my $file = _pv_file($scope);
	return 0 unless length $file;
	my $dir = $file;
	$dir =~ s{/[^/]+\z}{};
	eval { make_path($dir, { mode => 0700 }) } unless -d $dir;
	return 0 unless -d $dir;
	my $lock = $file . '.lock';
	sysopen(my $lfh, $lock, O_CREAT | O_RDWR, 0600) or return 0;
	flock($lfh, LOCK_EX) or do { close $lfh; return 0 };
	my $disk = (-f $file) ? _pv_read($scope) : undef;
	# An unreadable file (a rotated house key, a corrupt blob) cannot be used;
	# replace it with the live map instead of leaving the scope stuck.
	my %entries;
	if (ref $disk eq 'HASH' && ref $disk->{'entries'} eq 'HASH') {
		for my $tok (keys %{ $disk->{'entries'} }) {
			my $e = $disk->{'entries'}{$tok};
			next unless ref $e eq 'HASH' && defined $e->{'val'} && !ref $e->{'val'};
			$entries{$tok} = { cat => (defined $e->{'cat'} ? "$e->{'cat'}" : ''), val => "$e->{'val'}" };
		}
	}
	my $map = ref $state->{'restore_map'} eq 'HASH' ? $state->{'restore_map'} : {};
	for my $tok (keys %$map) {
		next unless $tok =~ /^\[\[([A-Z]+)_[0-9A-Fa-f]+\]\]$/;
		my $val = $map->{$tok};
		next unless defined $val && !ref $val;
		$entries{$tok} = { cat => lc($1), val => "$val" };
	}
	my $now = time;
	my $created = (ref $disk eq 'HASH' && $disk->{'created'}) ? $disk->{'created'} + 0 : ($state->{'vault_created'} || $now);
	my $doc = {
		v       => 1,
		scope   => $scope,
		created => $created,
		touched => $now,
		expires => $now + $cfg->{'ttl'},
		entries => \%entries,
	};
	my $json = eval { JSON::PP->new->utf8->canonical->encode($doc) };
	if (!defined $json) { flock($lfh, LOCK_UN); close $lfh; return 0; }
	my $blob = _pv_seal($secret, $scope, $json);
	if (!defined $blob) { flock($lfh, LOCK_UN); close $lfh; return 0; }
	my $tmp = $file . '.tmp.' . $$;
	my $ok = eval {
		sysopen(my $fh, $tmp, O_CREAT | O_EXCL | O_WRONLY, 0600) or die "open: $!";
		print $fh $blob;
		close $fh;
		chmod 0600, $tmp;
		rename($tmp, $file) or die "rename: $!";
		1;
	};
	if (!$ok) { unlink $tmp; flock($lfh, LOCK_UN); close $lfh; return 0; }
	flock($lfh, LOCK_UN);
	close $lfh;
	$state->{'vault_created'} = $created;
	$state->{'vault_touched'} = $now;
	$state->{'vault_expires'} = $doc->{'expires'};
	$state->{'vault_dirty'} = 0;
	_pv_sweep($dir);
	return 1;
}

sub privacy_filter_flush {
	my ($state) = @_;
	return 0 unless ref $state eq 'HASH' && defined $state->{'scope'};
	my $cfg = $state->{'vault_cfg'};
	return 0 unless ref $cfg eq 'HASH' && $cfg->{'enabled'} && !$state->{'vault_broken'};
	my $now = time;
	my $dirty = $state->{'vault_dirty'} ? 1 : 0;
	my $due = ($state->{'vault_created'} && ($now - ($state->{'vault_touched'} || 0) >= $cfg->{'refresh'})) ? 1 : 0;
	return 0 unless $dirty || $due;
	return _pv_write($state);
}

sub privacy_vault_status {
	my ($scope, $policy) = @_;
	my $sid = privacy_vault_scope_valid($scope);
	my $cfg = _pf_vault_cfg($policy);
	my %out = (
		ok      => 0,
		scope   => $sid,
		enabled => $cfg->{'enabled'} ? 1 : 0,
		ttl     => $cfg->{'ttl'},
		refresh => $cfg->{'refresh'},
	);
	return \%out unless length $sid;
	my $file = _pv_file($sid);
	return \%out unless length $file && -f $file;
	my $data = _pv_read($sid);
	unless (ref $data eq 'HASH') {
		$out{'error'} = 'the vault could not be opened';
		return \%out;
	}
	my $now = time;
	$out{'ok'} = 1;
	$out{'entries'} = scalar keys %{ $data->{'entries'} || {} };
	$out{'created'} = ($data->{'created'} || 0) + 0;
	$out{'touched'} = ($data->{'touched'} || 0) + 0;
	$out{'expires'} = ($data->{'expires'} || 0) + 0;
	$out{'expired'} = ($out{'expires'} && $now >= $out{'expires'}) ? 1 : 0;
	return \%out;
}

sub privacy_vault_purge {
	my ($scope) = @_;
	my $sid = privacy_vault_scope_valid($scope);
	return 0 unless length $sid;
	my $file = _pv_file($sid);
	return 0 unless length $file;
	my $removed = (-f $file && unlink $file) ? 1 : 0;
	unlink($file . '.lock');
	return $removed;
}

# ---- filter state -----------------------------------------------------------

sub privacy_filter_start($policy, $scope = undef) {
	$policy = privacy_filter_policy('tool', '', {}) unless ref $policy eq 'HASH';
	my @extra = @{ ref $policy->{'extra_terms'} eq 'ARRAY' ? $policy->{'extra_terms'} : [] };
	my $extra_re = @extra ? _pf_ident_regex(@extra) : undef;
	my @extra_case = @{ ref $policy->{'extra_terms_case'} eq 'ARRAY' ? $policy->{'extra_terms_case'} : [] };
	my $extra_case_re = @extra_case ? _pf_ident_regex_exact(@extra_case) : undef;
	my @sensitive = @{ ref $policy->{'sensitive_terms'} eq 'ARRAY' ? $policy->{'sensitive_terms'} : [] };
	my $sensitive_re = @sensitive ? _pf_words_regex(@sensitive) : undef;
	my $state = {
		policy      => $policy,
		seen        => {},
		restore_map => {},
		counts      => { map { $_ => 0 } @CATEGORIES },
		next        => {},
		replaced    => 0,
		extra_re    => $extra_re,
		extra_case_re => $extra_case_re,
		sensitive_re => $sensitive_re,
		stream      => {},
	};
	my $sid = privacy_vault_scope_valid($scope);
	return $state unless length $sid;
	$state->{'scope'} = $sid;
	$state->{'scope_key'} = _pv_scope_key($sid);
	my $cfg = _pf_vault_cfg($policy);
	$state->{'vault_cfg'} = $cfg;
	return $state unless $cfg->{'enabled'};
	my $secret = _pv_scope_secret($sid);
	return $state unless defined $secret;
	my $now = time;
	my $file = _pv_file($sid);
	if (length $file && -f $file) {
		my $data = _pv_read($sid);
		if (ref $data ne 'HASH') {
			# Unreadable or corrupt: drop it and start a fresh map.
			unlink $file;
		}
		elsif (($data->{'expires'} || 0) && $now >= $data->{'expires'}) {
			# Idle past the TTL: drop it rather than resurrect old values.
			unlink $file;
		}
		else {
			_pv_merge_entries($state, $data->{'entries'});
			$state->{'vault_created'} = ($data->{'created'} || $now) + 0;
			$state->{'vault_touched'} = ($data->{'touched'} || 0) + 0;
			$state->{'vault_expires'} = ($data->{'expires'} || 0) + 0;
		}
	}
	return $state;
}

sub _pf_count {
	my ($state, $category, $n) = @_;
	$state->{'counts'}{$category} = ($state->{'counts'}{$category} || 0) + ($n || 1);
	$state->{'replaced'} = ($state->{'replaced'} || 0) + ($n || 1);
	return;
}

# Placeholder shielding: each category pass rewrites the text, so a term in a
# later category (a custom name such as "phone", a sensitive phrase) would
# otherwise match the words inside a token an earlier pass produced (3145344,
# [redacted email]) and corrupt it. Every token produced or already present in
# the input is held as a control-character sentinel during apply and swapped back
# after the last pass; no word regex can match a sentinel.
our $PF_SHIELD;

sub _pf_shield_token {
	my ($token) = @_;
	return $token unless ref $PF_SHIELD eq 'HASH';
	my $n = $PF_SHIELD->{'n'}++;
	my $id = '';
	do { $id = chr(1 + ($n % 8)) . $id; $n = int($n / 8); } while ($n > 0);
	my $key = "\x00\x1f" . $id . "\x1f\x00";
	$PF_SHIELD->{'map'}{$key} = defined $token ? "$token" : '';
	return $key;
}

sub _pf_shield_restore {
	my ($text) = @_;
	return $text unless defined $text && !ref $text;
	return $text unless ref $PF_SHIELD eq 'HASH' && ref $PF_SHIELD->{'map'} eq 'HASH' && %{ $PF_SHIELD->{'map'} };
	my $map = $PF_SHIELD->{'map'};
	$text =~ s/(\x00\x1f[\x01-\x08]+\x1f\x00)/exists $map->{$1} ? $map->{$1} : $1/ge;
	return $text;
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
			if (defined $state->{'scope_key'} && length $state->{'scope_key'}) {
				my $hex = uc substr(hmac_sha256_hex($state->{'scope_key'}, $key), 0, 8);
				$ph = '[[' . $prefix . '_' . $hex . ']]';
				if (exists $state->{'restore_map'}{$ph} && $state->{'restore_map'}{$ph} ne $value) {
					$hex = uc substr(hmac_sha256_hex($state->{'scope_key'}, $key), 0, 12);
					$ph = '[[' . $prefix . '_' . $hex . ']]';
				}
			}
			else {
				my $n = ($state->{'next'}{$prefix} || 0) + 1;
				$state->{'next'}{$prefix} = $n;
				$ph = '[[' . $prefix . '_' . $n . ']]';
			}
			$state->{'seen'}{$key} = $ph;
			$state->{'restore_map'}{$ph} = $value;
			$state->{'vault_dirty'} = 1 if defined $state->{'scope'};
		}
		return _pf_shield_token($ph);
	}
	return _pf_shield_token($FIXED_TOKEN{$prefix} || $FIXED_TOKEN{$category} || '[redacted]');
}

sub _pf_credential {
	my ($state, $label) = @_;
	_pf_count($state, 'secret', 1);
	return _pf_shield_token($label . '=[redacted credential]');
}

sub _pf_credential_value_is_code {
	my ($value) = @_;
	return 0 unless defined $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return 1 unless length $value;
	return 1 if $value =~ /^(?:sub|undef|null|nil|none|true|false|my|our|local|return|new|this|self|function|const|let|var|async|await|import|require|module|package|class|use|required|optional|enabled|disabled|allow|deny|strict|basic|bearer|digest|auto|always|never|default)\z/i;
	return 1 if $value =~ /^\$[A-Za-z_]\w*(?:->|\{|\(|\[)/;
	return 1 if $value =~ /(?:->|::|=>)/;
	return 1 if $value =~ /^[A-Za-z_]\w*\s*\(/;
	return 1 if $value =~ /^[{\[]/;
	return 0;
}

sub _pf_credential_match {
	my ($state, $label, $dq, $sq, $plain, $whole) = @_;
	my $value = defined $dq ? $dq : defined $sq ? $sq : $plain;
	return $whole if _pf_credential_value_is_code($value);
	return _pf_credential($state, $label);
}

sub _pf_strip_image_metadata {
	my ($data) = @_;
	return $data unless defined $data && length $data;
	if (length($data) >= 8 && substr($data, 0, 8) eq "\x89PNG\r\n\x1a\n") {
		my $out = substr($data, 0, 8);
		my $pos = 8;
		my $len = length($data);
		my $saw_end = 0;
		while ($pos + 12 <= $len) {
			my ($clen, $type) = unpack('N a4', substr($data, $pos, 8));
			last if $clen > $len - $pos - 12;
			my $chunk = substr($data, $pos, 12 + $clen);
			$out .= $chunk unless $type =~ /^(?:eXIf|tEXt|zTXt|iTXt|tIME)$/;
			$pos += 12 + $clen;
			if ($type eq 'IEND') { $saw_end = 1; last; }
		}
		return $saw_end ? $out : $data;
	}
	if (length($data) >= 2 && substr($data, 0, 2) eq "\xFF\xD8") {
		my $out = "\xFF\xD8";
		my $pos = 2;
		my $len = length($data);
		while ($pos + 2 <= $len && ord(substr($data, $pos, 1)) == 0xFF) {
			my $start = $pos;
			$pos++ while $pos < $len && ord(substr($data, $pos, 1)) == 0xFF;
			last if $pos >= $len;
			my $marker = ord(substr($data, $pos, 1));
			$pos++;
			if ($marker == 0xDA) {
				$out .= substr($data, $start);
				return $out;
			}
			if ($marker == 0xD9) {
				$out .= substr($data, $start, $pos - $start);
				return $out;
			}
			last if $pos + 2 > $len;
			my $seglen = unpack('n', substr($data, $pos, 2));
			last if $seglen < 2 || $pos + $seglen > $len;
			my $end = $pos + $seglen;
			my $drop = ($marker == 0xE1 || $marker == 0xED || $marker == 0xFE);
			$out .= substr($data, $start, $end - $start) unless $drop;
			$pos = $end;
		}
		return $data;
	}
	if (length($data) >= 12 && substr($data, 0, 4) eq 'RIFF' && substr($data, 8, 4) eq 'WEBP') {
		my $out = 'RIFF' . pack('V', 0) . 'WEBP';
		my $pos = 12;
		my $len = length($data);
		my $saw = 0;
		while ($pos + 8 <= $len) {
			my $fourcc = substr($data, $pos, 4);
			my $clen = unpack('V', substr($data, $pos + 4, 4));
			my $padded = $clen + ($clen % 2);
			last if $pos + 8 + $padded > $len;
			my $chunk = substr($data, $pos, 8 + $padded);
			$out .= $chunk unless $fourcc eq 'EXIF' || $fourcc =~ /^XMP\s?$/;
			$pos += 8 + $padded;
			$saw = 1;
		}
		return $data unless $saw;
		substr($out, 4, 4) = pack('V', length($out) - 8);
		return $out;
	}
	return $data;
}

sub _pf_clean_image_data {
	my ($value) = @_;
	return $value unless defined $value && !ref $value && length $value;
	if ($value =~ /^data:([^;,]+)?(;base64)?,(.*)$/s && defined $2 && length $2) {
		my ($mime, $body) = ($1, $3);
		my $bytes = eval { decode_base64($body) };
		return $value unless defined $bytes && length $bytes;
		my $clean = _pf_strip_image_metadata($bytes);
		return $value if $clean eq $bytes;
		return 'data:' . (defined $mime ? $mime : '') . ';base64,' . encode_base64($clean, '');
	}
	my $bytes = eval { decode_base64($value) };
	return $value unless defined $bytes && length $bytes;
	my $clean = _pf_strip_image_metadata($bytes);
	return $value if $clean eq $bytes;
	return encode_base64($clean, '');
}

sub _pf_clean_image_media {
	my ($value) = @_;
	return _pf_clean_image_data($value) unless ref $value;
	if (ref $value eq 'ARRAY') {
		return [ map { _pf_clean_image_media($_) } @$value ];
	}
	if (ref $value eq 'HASH') {
		my %copy = %$value;
		for my $key (qw(data url)) {
			next unless defined $copy{$key} && !ref $copy{$key};
			$copy{$key} = _pf_clean_image_data($copy{$key});
		}
		for my $key (keys %copy) {
			next if $key eq 'data' || $key eq 'url';
			$copy{$key} = _pf_clean_image_media($copy{$key}) if ref $copy{$key};
		}
		return \%copy;
	}
	return $value;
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

sub _pf_iban_valid {
	my ($value) = @_;
	$value = defined $value ? uc("$value") : '';
	$value =~ s/\s+//g;
	return 0 unless $value =~ /\A[A-Z]{2}\d{2}[A-Z0-9]{11,30}\z/;
	my $rearranged = substr($value, 4) . substr($value, 0, 4);
	my $num = '';
	for my $ch (split //, $rearranged) {
		if ($ch =~ /\d/) { $num .= $ch; }
		elsif ($ch =~ /[A-Z]/) { $num .= ord($ch) - ord('A') + 10; }
		else { return 0; }
	}
	my $rem = 0;
	for my $ch (split //, $num) { $rem = ($rem * 10 + $ch) % 97; }
	return $rem == 1 ? 1 : 0;
}

sub _pf_iban_take {
	my ($state, $match) = @_;
	return $match unless _pf_iban_valid($match);
	return _pf_take($state, 'ID', 'personal', $match, 1);
}

# A threads::shared state cannot carry a compiled Regexp, so the MCP server
# drops the cached matchers; rebuild one from the policy's term list when
# the state's cached matcher is gone.
sub _pf_state_term_re {
	my ($state, $key, $terms_key, $exact) = @_;
	my $re = $state->{$key};
	return $re if $re;
	my $policy = $state->{'policy'};
	my $terms = ref $policy eq 'HASH' ? $policy->{$terms_key} : undef;
	return undef unless ref $terms eq 'ARRAY' && @$terms;
	my @clean = grep { defined $_ && !ref $_ && length "$_" } @$terms;
	return undef unless @clean;
	return $exact ? _pf_ident_regex_exact(@clean) : _pf_ident_regex(@clean)
		if $key =~ /^extra/;
	return $exact ? _pf_words_regex_exact(@clean) : _pf_words_regex(@clean);
}

sub privacy_filter_apply($state, $text) {
	return $text unless ref $state eq 'HASH' && defined $text && !ref $text && length $text;
	local $PF_SHIELD = { n => 0, map => {} };
	my $policy = $state->{'policy'} || {};
	my $cats = $policy->{'categories'} || {};
	my $out = $text;
	# Hold canonical placeholders and fixed labels already in the input so a
	# later pass cannot rewrite another filter's token.
	$out =~ s/(\[\[\s*[A-Za-z][A-Za-z0-9]*_[0-9A-Fa-f]+\s*\]\])/_pf_shield_token($1)/ge;
	$out =~ s/(\[redacted(?: [A-Za-z][A-Za-z ]*)?\]|\[expletive\])/_pf_shield_token($1)/ge;

	if ($cats->{'secret'}) {
		# Whole Authorization schemes first, then URI userinfo, then label=value,
		# so a scheme token or a key shape inside a value is hidden once.
		$out =~ s/($AUTH_SCHEME_RE)/_pf_take($state, 'SECRET', 'secret', '', 1)/ge;
		$out =~ s/$URI_CRED_RE/$1 . _pf_take($state, 'SECRET', 'secret', '', 1) . '@'/ge;
		$out =~ s/$CREDENTIAL_RE/_pf_credential_match($state, $1, $2, $3, $4, $&)/ge;
		for my $re (@SECRET_RES) {
			$out =~ s/$re/_pf_take($state, 'SECRET', 'secret', '')/ge;
		}
	}

	if ($cats->{'personal'}) {
		$out =~ s/($EMAIL_RE)/_pf_take($state, 'EMAIL', 'personal', $1)/ge;
		$out =~ s/($EMAIL_SPACED_RE)/_pf_take($state, 'EMAIL', 'personal', $1)/ge;
		$out =~ s/($EMAIL_OBFUSCATED_RE)/_pf_take($state, 'EMAIL', 'personal', $1)/ge;
		$out =~ s/($ADDRESS_LOCAL_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($ADDRESS_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($COORD_DMS_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($COORD_PAIR_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($COORD_LABELLED_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($POSTAL_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($IPV4_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($IPV6_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($MAC_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($HOME_PATH_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($HOSTNAME_RE)/_pf_take($state, 'ADDRESS', 'personal', $1)/ge;
		$out =~ s/($IBAN_RE)/_pf_iban_take($state, $1)/ge;
		$out =~ s/($PHONE_LABELLED_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($PHONE_INTL_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($PHONE_NA_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($PHONE_UK_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($PHONE_LOCAL_RE)/_pf_take($state, 'PHONE', 'personal', $1)/ge;
		$out =~ s/($ID_RE)/_pf_take($state, 'ID', 'personal', $1, 1)/ge;
		$out =~ s/($DOB_RE)/_pf_take($state, 'ID', 'personal', $1, 1)/ge;
		$out =~ s/($VIN_RE)/_pf_take($state, 'ID', 'personal', $1, 1)/ge;
		$out =~ s/($CARD_GROUPED_RE)/_pf_card_take($state, $1)/ge;
		$out =~ s/($CARD_AMEX_GROUPED_RE)/_pf_card_take($state, $1)/ge;
		$out =~ s/($CARD_PLAIN_RE)/_pf_card_take($state, $1)/ge;
		$out =~ s/($CARD_AMEX_RE)/_pf_card_take($state, $1)/ge;

	}

	if ($cats->{'sensitive'}) {
		$out =~ s/($SENSITIVE_RE)/_pf_take($state, 'SENSITIVE', 'sensitive', $1)/ge if $SENSITIVE_RE;
		my $sre = _pf_state_term_re($state, 'sensitive_re', 'sensitive_terms', 0);
		$out =~ s/($sre)/_pf_take($state, 'SENSITIVE', 'sensitive', $1)/ge if $sre;
	}

	if ($cats->{'anatomy'} && $ANATOMY_RE) {
		$out =~ s/($ANATOMY_RE)/_pf_take($state, 'ANATOMY', 'anatomy', $1)/ge;
	}

	if ($cats->{'profanity'}) {
		$out =~ s/($PROFANITY_RE)/_pf_take($state, 'PROFANITY', 'profanity', $1)/ge if $PROFANITY_RE;
		$out =~ s/($PROFANITY_MASKED_RE)/_pf_take($state, 'PROFANITY', 'profanity', $1)/ge;
	}

	if ($cats->{'custom'}) {
		my $extra_re = _pf_state_term_re($state, 'extra_re', 'extra_terms', 0);
		if ($extra_re) {
			$out =~ s/($extra_re)/_pf_take($state, 'CUSTOM', 'custom', $1)/ge;
		}
		my $extra_case_re = _pf_state_term_re($state, 'extra_case_re', 'extra_terms_case', 1);
		if ($extra_case_re) {
			$out =~ s/($extra_case_re)/_pf_take($state, 'CUSTOM', 'custom', $1)/ge;
		}
	}

	return _pf_shield_restore($out);
}

sub privacy_filter_restore($text, $state_or_map) {
	return $text unless defined $text && !ref $text;
	my $state = ref $state_or_map eq 'HASH' ? $state_or_map : undef;
	my $map = $state ? ($state->{'restore_map'} || $state) : {};
	return $text unless ref $map eq 'HASH' && (%$map || ($state && $state->{'scope'}));
	delete $state->{'vault_reload_tried'} if $state && $state->{'scope'};
	my $resolved = 0;
	$text =~ s/(\[\[\s*([A-Za-z][A-Za-z0-9]*_[0-9A-Fa-f]+)\s*\]\])/{ my $k = '[[' . uc $2 . ']]'; my $v = $map->{$k}; unless (defined $v) { if ($state && $state->{'scope'} && !$resolved && !$state->{'vault_reload_tried'}) { $resolved = 1; $state->{'vault_reload_tried'} = 1; _pv_reload_into($state); $map = $state->{'restore_map'} || $map; $v = $map->{$k}; } } defined $v ? $v : $1 }/ge;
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
	my $scope = ref $opt eq 'HASH' ? $opt->{'privacy_scope'} : undef;
	my $state = privacy_filter_start($policy, $scope);
	my $system = (defined $$system_ref && !ref $$system_ref)
		? privacy_filter_apply($state, $$system_ref)
		: $$system_ref;
	my $media_cfg = ref $policy->{'media'} eq 'HASH' ? $policy->{'media'} : {};
	my %media_kind = (
		images => 'image', image => 'image', audio => 'audio',
		video => 'video', files => 'files', documents => 'documents',
	);
	my $media_on = sub {
		my ($kind) = @_;
		return _pf_bool($media_cfg->{$kind}, $kind eq 'audio' ? 0 : 1);
	};
	my @out;
	my $part_kind = sub {
		my ($type) = @_;
		$type = lc(defined $type ? "$type" : '');
		return 'image' if $type =~ /^image/;
		return 'audio' if $type =~ /^(?:input_)?audio/;
		return 'video' if $type =~ /^video/;
		return 'documents' if $type =~ /^document/;
		return 'files' if $type =~ /^file/;
		return undef;
	};
	my $clean_content = sub {
		my ($c) = @_;
		return privacy_filter_apply($state, $c) unless ref $c;
		if (ref $c eq 'ARRAY') {
			my @parts;
			for my $p (@$c) {
				if (ref $p eq 'HASH') {
					my $type = $p->{'type'} // '';
					my $kind = $part_kind->($type);
					next if defined $kind && !$media_on->($kind);
					my %copy = %$p;
					if (defined $kind && $kind eq 'image') {
						%copy = %{ _pf_clean_image_media(\%copy) };
					}
					if (defined $copy{'text'} && !ref $copy{'text'}
						&& (!defined $kind || $kind eq 'documents' || $kind eq 'files')) {
						$copy{'text'} = privacy_filter_apply($state, $copy{'text'});
					}
					push @parts, \%copy;
				}
				elsif (defined $p && !ref $p) {
					push @parts, privacy_filter_apply($state, $p);
				}
				else { push @parts, $p; }
			}
			return \@parts;
		}
		return $c;
	};
	for my $m ( ref $messages eq 'ARRAY' ? @$messages : () ) {
		if (ref $m eq 'HASH') {
			my %copy = %$m;
			for my $key (keys %media_kind) {
				next unless exists $copy{$key};
				my $kind = $media_kind{$key};
				if (!$media_on->($kind)) { delete $copy{$key}; next; }
				$copy{$key} = _pf_clean_image_media($copy{$key}) if $kind eq 'image';
			}
			if (defined $m->{'content'} && (!ref $m->{'content'} || ref $m->{'content'} eq 'ARRAY')) {
				$copy{'content'} = $clean_content->($m->{'content'});
			}
			push @out, \%copy;
		}
		else {
			push @out, $m;
		}
	}
	privacy_filter_flush($state);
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
			categories => { secret => 1, personal => 1, profanity => 1, anatomy => 1, custom => 1, sensitive => 1 },
			restore    => { secret => 0, personal => 0, profanity => 0, anatomy => 0, custom => 0, sensitive => 0 },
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
	if ($buf =~ /(\[\[[A-Za-z0-9_]*\]?)\z/) { $hold = length($1); }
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
	privacy_filter_flush($state) if ref $state eq 'HASH';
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
	name person contact customer sender recipient vendor associate holder occupant owner
	given family surname city state province county country place room hostname fqdn
	domain serial imei vin
	postcode lat lng lon host url href pathname uname username login handle
	nickname alias occupation employer school diagnosis medication medications
	condition conditions allergy allergies symptom symptoms treatment prescription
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
