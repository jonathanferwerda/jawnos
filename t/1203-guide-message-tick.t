# tests-for: perl/gb/01_state_and_defaults.pl perl/utility_jobs.pl lib/JawnOS/Manager/Part26.pm
# covers:    the Guide's message learning rides the utility scheduler: a
#            declared fast-pool job, on by default but doing nothing until a
#            mail/chat/phone source is ticked, one bounded pass at a time, and
#            a failed pass resets so the next tick can try again.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();
my $root = root();

require "$root/perl/gb/01_state_and_defaults.pl";

my $slot = $gb::timeouts->{'guide_learn_messages'};
ok(ref $slot eq 'HASH', 'the message learner is a declared utility');
is($slot->{'toggle'}, 'on', 'it starts on so a ticked source begins learning without another switch');
is($slot->{'group'}, 'fast', 'it wakes with the fast pool');
cmp_ok($slot->{'timeout'} || 0, '>=', 300, 'its slot leaves room for a few model reads');

my $source = read_file("$root/perl/utility_jobs.pl");
my ($task) = $source =~ /(\$gb::timeouts->\{'guide_learn_messages'\}->\{'subroutine'\} = sub \{.*?\n\t\t\};)/s;
ok(defined $task && length $task, 'the task is declared in utility_jobs.pl');
like($task, qr/setting => 'guide_learn_' \. \$_/, 'it reads each source\'s remembered tick');
like($task, qr/qw\(mail chat phone\)/, 'for mail, chat and phone');
like($task, qr/handbook_messages_learn/, 'and hands the read to the sealed learner');
like($task, qr/require 'JawnOS\/Manager\/Part26\.pm'/, 'loading the learner only after a source is ticked');
like($task, qr/guide_learn_messages_running/, 'one pass at a time');

# Run the task itself with the model read stubbed. The utility process does not
# load Manager, so the job's own require is what would bring the learner in; a
# stub in this test stands in for it and proves the call and the report.
require "$root/perl/utility_jobs.pl";
President::utility_definer();
my $run = $gb::timeouts->{'guide_learn_messages'}->{'subroutine'};
ok(ref $run eq 'CODE', 'the definer attaches the task');

my %tick = (mail => 'off', chat => 'off', phone => 'off');
my ($calls, $answer) = (0, { ok => 1, learned => 2, changed => 1 });
local *subs::setting_grabber = sub {
	my ($q) = @_;
	my ($setting) = ($q->{'setting'} // '') =~ /^guide_learn_(mail|chat|phone)$/;
	return $setting ? ($tick{$setting} // 'off') : '';
};
local *Manager::handbook_messages_learn = sub {
	$calls++;
	return $answer;
};

is($run->(), undef, 'no ticked source: the pass returns before a model read');
is($calls, 0, 'and the learner is not called');

$tick{chat} = 'on';
is($run->(), 'learned 2 message facts', 'a ticked source reports what it learned');
is($calls, 1, 'the learner was called once');

$answer = { ok => 1, learned => 0, changed => 0 };
is($run->(), undef, 'a pass with nothing new stays quiet');
is($calls, 2, 'but it did ask the learner');

$answer = undef;
is($run->(), undef, 'a failed pass does not report a count');
$tick{mail} = 'on';
$answer = { ok => 1, learned => 1, changed => 1 };
is($run->(), 'learned 1 message fact', 'the guard resets after a failure and the next tick learns');

done_testing();
