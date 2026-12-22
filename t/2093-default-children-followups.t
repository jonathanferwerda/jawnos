# tests-for: lib/JawnOS/Manager/Part14.pm lib/JawnOS/Domain/UsualWrite.pm lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Domain/Calendar.pm lib/JawnOS/Domain/Generate.pm lib/JawnOS/Manager/Part05.pm
# covers:    every start-like write reaches the default model/option maker: a
#           first press keeps start/record, manager_reset passes the real
#           duration key, a record usual and game starts run the maker, children
#           of record parents follow stop/cancel/delay/resume, a scheduled plan
#           moves its whole default tree, and a non-session child sharing
#           source_uuid cannot suppress a default

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
my $part05 = read_file("$root/lib/JawnOS/Manager/Part05.pm");
my $usual  = read_file("$root/lib/JawnOS/Domain/UsualWrite.pm");
my $appt   = read_file("$root/lib/JawnOS/Domain/Appointment.pm");
my $cal    = read_file("$root/lib/JawnOS/Domain/Calendar.pm");
my $gen    = read_file("$root/lib/JawnOS/Domain/Generate.pm");

# --- first press and manager_reset durations ---------------------------------
like($part14, qr/\$type !~ \/\^\(\?:stop\|cancel\|resume\|pause\|delay\|usual\|pre_usual\|start\|record\)\$\//,
	'a first start or record press is not coerced to add');

like($part14, qr/\tduration => \(abs \$fork_duration\) \* -1,\n\t\t\t\ttype => \$fork_type/,
	'the start/record branch gives the maker a real duration key');
unlike($part14, qr/\$fork_duration =>/,
	'and never uses the duration value as the hash key');

like($part14, qr/\t\t\tduration => \(abs \$duration\),\n\t\t\ttype => \$type/,
	'the reset branch gives the maker a real duration key too');
unlike($part14, qr/\$duration => \(abs \$duration\)/,
	'and never uses the duration value as the hash key');

# --- children of record parents follow the parent ---------------------------
my @child_session = $part14 =~ /\(\$so->\{'type'\} \/\/ ''\) =~ \/\^\(\?:start\|record\)\$\//g;
ok(scalar @child_session >= 3,
	'stop, cancel and delay all carry record children as well as start children');
like($part05, qr/\(\$so->\{'type'\} \/\/ ''\) =~ \/\^\(\?:start\|record\)\$\//,
	'appointment_writer closes a record child with its parent too');
like($part14, qr/\(\$so->\{'type'\} \/\/ ''\) =~ \/\^\(\?:stop\|cancel\|pause\)\$\//,
	'a resume reopens a child paused with its parent');

# --- every start-like writer runs the maker ---------------------------------
my ($record_sub) = $usual =~ /(sub usual_record_write \{.*?\n\}\n)/s;
ok($record_sub, 'usual_record_write is one sub');
like($record_sub, qr/&subs::usual_appointment_maker\(/,
	'a record usual asks the app for its default models and options');

my ($game_sub) = $appt =~ /(sub game_play_appointment_tick \{.*?\n\}\n)/s;
ok($game_sub, 'game_play_appointment_tick is one sub');
like($game_sub, qr/&db_insert\('appointments', \$row\);[\s\S]*?&usual_appointment_maker\(\$row, \$settings\)/,
	'a Gou game start runs the default maker');

my ($browser_sub) = $appt =~ /(sub browser_game_play \{.*?\n\}\n)/s;
ok($browser_sub, 'browser_game_play is one sub');
like($browser_sub, qr/&db_insert\('appointments', \$row\);[\s\S]*?&usual_appointment_maker\(\$row, \$settings\)/,
	'a browser game start runs the default maker');

# --- scheduled plan and recursion filter ------------------------------------
like($cal, qr/while \( my \$parent_uuid = shift \@parents \)/,
	'a scheduled plan shifts the whole default tree, not only direct children');
like($part05, qr/my \$plan_has_defaults = \$merged/,
	'a merged plan checks whether it already carries defaults');
like($part05, qr/unless \(\$mirror \|\| \$plan_has_defaults\)/,
	'and runs the maker when the plan was written without them');
like($gen, qr/\$recursion_check = \[ grep \{ \(\$_->\{'type'\} \/\/ ''\) =~ \/\^\(\?:start\|record\|usual\|stop\|cancel\|pause\|add\)\$\//,
	'a non-session child sharing source_uuid cannot suppress a default');

done_testing();
