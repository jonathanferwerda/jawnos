# tests-for: lib/JawnOS/Domain/Format.pm
# covers:    Prices, percentages, durations and the number words people type.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(from_json);
use JawnOSTest;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

# Prices, percentages, durations and the number words people type.

# -------------------------------------------------------------- price_formatter
is(&subs::price_formatter('12.3'),  '$12.30', 'a price gets a currency mark and two places');
is(&subs::price_formatter('-5'),    '-$5.00', 'a negative price keeps its sign outside the mark');
is(&subs::price_formatter('0.999'), '$1.00',  'a price rounds to two places');
is(&subs::price_formatter('abc'),   '0.00',   'text is not a price and reads as zero');
is(&subs::price_formatter(''),      '0.00',   'an empty price reads as zero');

# ------------------------------------------------------------ percent_formatter
is(&subs::percent_formatter(0.1234), '12.340%', 'a fraction becomes a percentage with three places');
is(&subs::percent_formatter(1),      '100.000%', 'one is one hundred percent');
is(&subs::percent_formatter(0),      '0.000%',  'zero is zero percent');

# ------------------------------------------------------------ numeric_formatter
is(&subs::numeric_formatter('70'),          '70',      'a plain number is unchanged');
is(&subs::numeric_formatter('4700'),        '4700',    'a leading digit is not stripped');
is(&subs::numeric_formatter('$1,234.50'),   '1234.50', 'currency and thousands separators are removed');
is(&subs::numeric_formatter('  42 '),       '42',      'surrounding space is removed');
is(&subs::numeric_formatter(''),            0,         'an empty value is zero');
is(&subs::numeric_formatter('abc'),         0,         'text is zero');
is(&subs::numeric_formatter('-'),           0,         'a bare minus is zero');
is(&subs::numeric_formatter('١٢٣'),          '123',     'Arabic-Indic digits are transliterated');

# ------------------------------------------------------- number_words_to_digits
is(&subs::number_words_to_digits('five minutes'),           '5 minutes',  'a small number word becomes digits');
is(&subs::number_words_to_digits('twenty-one days'),        '21 days',    'a hyphenated compound is read');
is(&subs::number_words_to_digits('one hundred and five'),   '105',        'hundreds and "and" are read');
is(&subs::number_words_to_digits('two thousand five hundred'), '2500',    'thousands compose');
is(&subs::number_words_to_digits('a week'),                 '1 week',     'an article reads as one');
is(&subs::number_words_to_digits('an hour'),                '1 hour',     '"an" reads as one');
is(&subs::number_words_to_digits('twelve'),                 '12',         'a teen is read');
is(&subs::number_words_to_digits('hello'),                  'hello',      'text without a number is unchanged');

# --------------------------------------------------------------- duration_sayer
is(&subs::duration_sayer(3661),   '1h 1m',      'an hour and a minute use short units');
is(&subs::duration_sayer(90),     '1m 30s',     'a minute and a half');
is(&subs::duration_sayer(-90),    '-1m 30s',    'a negative duration keeps one minus');
is(&subs::duration_sayer(0),      '0s',         'zero is zero seconds');
is(&subs::duration_sayer(0.5),    '500.00ms',   'a sub-second duration reads in milliseconds');
is(&subs::duration_sayer(86400),  '1d',         'a day collapses to one unit');
is(&subs::duration_sayer(604800), '7d',         'a week reads as seven days');

# -------------------------------------------------------------- duration_readout
is(&subs::duration_readout(90000),
	'<span class="jawnos_duration" duration="90000">1m 30s</span>',
	'a readout carries the absolute span and its text');
is(&subs::duration_readout(-90000, class => 'small', hint => 'x'),
	'<span class="jawnos_duration small" duration="90000" sign="-" hint="x">-1m 30s</span>',
	'a negative readout carries sign="-" and its options');
is(&subs::duration_readout('abc'), '', 'a non-numeric span renders nothing');

# ------------------------------------------------------- time_abbrev_translator
# Deterministic only: months and years follow the calendar, so a fixed $from
# makes February and a leap year assertable.
my $jan2024 = ts(2024, 1, 1);
is(&subs::time_abbrev_translator('1h'),          3600000,   'one hour in milliseconds');
is(&subs::time_abbrev_translator('30m'),         1800000,   'thirty minutes in milliseconds');
is(&subs::time_abbrev_translator('1d'),          86400000,  'one day in milliseconds');
is(&subs::time_abbrev_translator('1w'),          604800000, 'one week in milliseconds');
is(&subs::time_abbrev_translator('1h 30m'),      5400000,   'a compound shorthand adds up');
is(&subs::time_abbrev_translator('1y', $jan2024), 31622400000, 'a year across leap February is 366 days');
is(&subs::time_abbrev_translator('1y', ts(2023, 1, 1)), 31536000000, 'a common year is 365 days');
is(&subs::time_abbrev_translator('1M', $jan2024), 2678400000, 'a January month is 31 days');
is(&subs::time_abbrev_translator('1M', ts(2024, 2, 1)), 2505600000, 'a leap February is 29 days');

# Spelled and spaced units are the same lengths as the compact forms. These are
# what a person types in the appointment, budget and padlock inputs, and what
# the old reader misread as minutes or seconds.
is(&subs::time_abbrev_translator('2 days', $jan2024),            172800000,  '"2 days" is two days');
is(&subs::time_abbrev_translator('2days', $jan2024),             172800000,  '"2days" is two days');
is(&subs::time_abbrev_translator('2 day', $jan2024),             172800000,  'a singular unit with a space');
is(&subs::time_abbrev_translator('2 weeks', $jan2024),           1209600000, 'spelled weeks');
is(&subs::time_abbrev_translator('2weeks', $jan2024),            1209600000, 'joined spelled weeks');
is(&subs::time_abbrev_translator('1 hour 30 minutes', $jan2024), 5400000,    'a spelled compound adds up');
is(&subs::time_abbrev_translator('1h30m', $jan2024),             5400000,    'a joined compact compound adds up');
is(&subs::time_abbrev_translator('1hour30minutes', $jan2024),    5400000,    'a joined spelled compound adds up');
is(&subs::time_abbrev_translator('1 year', $jan2024),            31622400000, 'a spelled year is a calendar year (leap)');
is(&subs::time_abbrev_translator('1year', ts(2023, 1, 1)),       31536000000, 'a joined year in a common year');
is(&subs::time_abbrev_translator('1 month', $jan2024),           2678400000,  'a spelled month is a calendar month');
is(&subs::time_abbrev_translator('1month', ts(2024, 2, 1)),      2505600000,  'a joined month in a leap February');
is(&subs::time_abbrev_translator('1.5d', $jan2024),              129600000,   'a fractional day keeps its fraction');
is(&subs::time_abbrev_translator('a week', $jan2024),            604800000,   'an article reads as one');
is(&subs::time_abbrev_translator('an hour', $jan2024),           3600000,     '"an" reads as one');
is(&subs::time_abbrev_translator('in 2 days', $jan2024),         -172800000,  '"in" reads the length the other way');
is(&subs::time_abbrev_translator('-3h', $jan2024),               -10800000,   'a leading minus is kept');
is(&subs::time_abbrev_translator('2d 3h', $jan2024),             183600000,   'two pairs add up');
is(&subs::time_abbrev_translator('2 days, 3 hours', $jan2024),   183600000,   'sentence punctuation does not hide a unit');
is(&subs::time_abbrev_translator('5', $jan2024),                 300000,      'a bare number keeps its minutes default');
is(&subs::time_abbrev_translator('1D', $jan2024),                315360000000, 'a capital D is a decade');
is(&subs::time_abbrev_translator('1c', $jan2024),                3153600000000, 'a century in days');
is(&subs::time_abbrev_translator('1ms', $jan2024),               1,           'a millisecond is one');
is(&subs::time_abbrev_translator('2 seconds', $jan2024),         2000,        'spelled seconds');
is(&subs::time_abbrev_translator('1m', $jan2024),                60000,       'a lower-case m is a minute');
is(&subs::time_abbrev_translator('next week', $jan2024),         0,           'a unit with no number is not a length');
is(&subs::time_abbrev_translator('Infinity'),    '1',       'a non-finite timing is one millisecond');
ok(!defined &subs::time_abbrev_translator(''),             'an empty timing has no value');

# ---------------------------------------------------------------- json_chars
# A template's JSON comes back as characters, but the encoder matters on the
# Windows runtime: Mojo::JSON uses Cpanel::JSON::XS 4.43 there, and on perl
# 5.42 it never returns from a hash whose keys are UTF8-flagged. The soft
# keyboard's currency symbols are that shape, so /manager hung until the
# watchdog restarted the tree. json_encode_for_template takes the pure-Perl
# encoder on that build; its versions are arguments so this test runs the same
# path here, where the XS build is absent or safe.
my %symbol_units = (
	"\x{A3}" => 'GBP',  "\x{A5}" => 'JPY',  "\x{D0}" => 'DOGE',
	"\x{141}" => 'LTC', "\x{39E}" => 'ETH', "\x{20A9}" => 'KRW',
	"\x{20AC}" => 'EUR', "\x{20B3}" => 'ADA', "\x{20B9}" => 'INR',
	"\x{20BA}" => 'TRY', "\x{20BD}" => 'RUB', "\x{20BF}" => 'BTC',
	"\x{25CE}" => 'SOL',
);
my $win_json = &subs::json_encode_for_template({ units => \%symbol_units }, '5.042003', '4.43');
ok(utf8::is_utf8($win_json), 'the Windows encoder path returns characters, not bytes');
my $win_units = from_json($win_json)->{'units'};
is(scalar keys %{$win_units}, scalar keys %symbol_units, 'every wide-keyed symbol is encoded');
is($win_units->{"\x{20AC}"}, 'EUR', 'the euro symbol keeps its code');
my $safe_json = &subs::json_encode_for_template({ units => \%symbol_units }, '5.040001', undef);
is(from_json($safe_json)->{'units'}->{"\x{141}"}, 'LTC', 'the ordinary encoder path also keeps wide keys');
is(&subs::json_chars({ k => "\x{20AC}" }), '{"k":"€"}', 'json_chars still hands the template characters');

# ---------------------------------------------------------------- help_note
# An icon-only disclosure for the prose that used to sit open in a panel: a
# native <details>, one <p> per paragraph, and a F1 topic when one is named.
my $note = &subs::help_note("A thing worth knowing", hint => 'More');
like($note, qr/^<details class="jawn_help">/, 'a note is a details element');
like($note, qr/<summary[^>]*hint="More"/, 'the summary carries the hint');
like($note, qr/jawn_help_icon/, 'the summary wears the set question mark');
like($note, qr/<div class="jawn_help_body"><p>A thing worth knowing<\/p><\/div>/, 'the text sits in a paragraph');
unlike($note, qr/ help=/, 'a note with no topic names none');

my $marked = &subs::help_note('A <b>bold</b> claim');
like($marked, qr/&lt;b&gt;bold&lt;\/b&gt;/, 'plain text is escaped by default');

my $raw = &subs::help_note('A <b>bold</b> claim', html => 1);
like($raw, qr/<b>bold<\/b>/, 'html => 1 keeps trusted markup');

my $two = &subs::help_note([ 'First', 'Second' ], topic => 'clothesline');
is(scalar(() = $two =~ /<p>/g), 2, 'an array of paragraphs makes one <p> each');
like($two, qr/ help="clothesline"/, 'the summary names the topic F1 opens');

my $opened = &subs::help_note('Open at once', open => 1);
like($opened, qr/^<details class="jawn_help" open>/, 'open starts the note open');

done_testing();
