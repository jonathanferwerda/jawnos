# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_mail.pm lib/JawnOS/Controller/manager_mail2.pm perl/Alarm.pl templates/mail/email_compose.html.ep public/js/mailbox.js perl/help/topics_mail.pl
# covers:    The timeline entry an email leaves is the time it took to write (or
#           a second or two for a letter that was not typed, and for one that
#           arrives), not the app's years-long default warranty. The row is a
#           letter record, so the alarm haircut leaves it and its files in place;
#           only the unclaimed pool still expires.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

my $root = repo_root();
sub source { return read_file("$root/" . $_[0]) }

my $sent    = source('lib/JawnOS/Domain/Sent.pm');
my $people  = source('lib/JawnOS/Domain/People.pm');
my $loader  = source('lib/JawnOS/Domain/Loader.pm');
my $mail    = source('lib/JawnOS/Controller/manager_mail.pm');
my $mail2   = source('lib/JawnOS/Controller/manager_mail2.pm');
my $alarm   = source('perl/Alarm.pl');
my $compose = source('templates/mail/email_compose.html.ep');
my $js      = source('public/js/mailbox.js');
my $help    = source('perl/help/topics_mail.pl');

# --- the measured writing time ----------------------------------------------
like($sent, qr/sub mail_writing_ms \{/, 'the writing-time reader is a domain sub');
like($loader, qr/JawnOS::Domain::Sent' for qw\(mail_writing_ms /,
	'and the loader names it');
require "$root/lib/JawnOS/Domain/Sent.pm";

my $now = 1_800_000_000_000;
is(subs::mail_writing_ms($now - 5000, $now), 5000,
	'a five-second letter records five seconds');
is(subs::mail_writing_ms($now - 2000, $now), 2000,
	'a two-second letter records two seconds');
is(subs::mail_writing_ms($now - 999, $now), 2000,
	'less than a second is the house second-or-two');
is(subs::mail_writing_ms(undef, $now), 2000,
	'a letter with no first keystroke gets the second-or-two');
is(subs::mail_writing_ms('not a time', $now), 2000,
	'a malformed stamp gets the second-or-two');
is(subs::mail_writing_ms($now - (25 * 60 * 60 * 1000), $now), 24 * 60 * 60 * 1000,
	'an implausibly long stamp is capped at a day, not a draft left for a week');

# --- a sent letter files the measured time, not the app warranty -----------
like($sent, qr/my \$writing_ms = \$data->\{'writing_ms'\};/,
	'the filed letter takes the writing time the route measured');
like($sent, qr/\$writing_ms = &mail_writing_ms\(\$data->\{'started'\}, \$stamp\)/,
	'and measures a caller that only carries the first-keystroke stamp');
like($sent, qr/duration => \$writing_ms,/, 'the filed row keeps the writing time as its duration');
like($sent, qr/warranty => \$stamp \+ \$writing_ms,/, 'and its warranty is that short span, not the app default');
like($sent, qr/writing_ms => \$data->\{'writing_ms'\}/, 'the send path carries the measured span to the filer');
like($mail2, qr/my \$started = \$c->param\('started'\);/,
	'the send route reads the first-keystroke stamp');
like($mail2, qr/my \$writing_ms = &subs::mail_writing_ms\(\$started\);/,
	'and measures at the press, not after the SMTP round trip');
like($mail2, qr/writing_ms => \$writing_ms/, 'and hands that span to the sender');

# --- a received letter is a short entry too --------------------------------
like($people, qr/my \$read_ms = 2000;/, 'a received letter is the house second-or-two');
like($people, qr/\$appt_data->\{'duration'\} = \$read_ms;/, 'it keeps that as its duration');
like($people, qr/\$appt_data->\{'warranty'\} = \$timestamp \+ \$read_ms;/, 'and its short warranty');
like($people, qr/\$appt_data->\{'warranty'\} = &subs::rightNow\(\) \+ \(30 \* 24 \* 60 \* 60 \* 1000\);/,
	'the unclaimed pool keeps its month, so an unknown letter can still be claimed');
like($mail, qr/duration => 2000,/, 'the New sender entry is short too');
like($mail, qr/warranty => \$now \+ 2000,/, 'and does not inherit the default warranty');

# --- the letter's row is not culled by its short warranty ------------------
like($alarm, qr/not \(type = 'email' and \(source is null or source != 'unclaimed'\)\)/,
	'the haircut leaves a letter row in place, but still expires the unclaimed pool');

# --- the client starts the clock on the first keystroke --------------------
like($compose, qr/id="email_compose_started"/, 'the compose carries a started field');
like($js, qr/started: '',/, 'the send message has a started field');
like($js, qr/if \(started\.length && !started\.val\(\)\) \{ started\.val\(String\(Date\.now\(\)\)\); \}/,
	'and the first keystroke fills it');

# --- the help says what the entry means ------------------------------------
like($help, qr/it records the time the letter took to write, or a second or two/,
	'the Email help explains the short timeline entry');

done_testing();
