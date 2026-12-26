# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_misc11.pm lib/JawnOS/Routes/manager_agent_host.pm templates/apps/coding_chat.html.ep public/js/manager/coding.js public/js/manager/coding/02_panels.js perl/help/topics_apps.pl
# covers:    Compact - the thread's earlier turns become one handoff note and
#           the last two turns stay. A live run owns the thread and is refused;
#           a short thread is left alone; a model failure leaves the thread
#           untouched. The press is a button beside Stop and Forget, reached by
#           the local route and forwarded to the host that owns the thread.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";

sub turns {
	my ($n) = @_;
	return [ map { { role => ($_ % 2 ? 'user' : 'assistant'), content => "turn $_" } } 1 .. $n ];
}

my $saved;
{
	no warnings 'redefine';
	local *Manager::coding_conversation_load = sub { turns(8) };
	local *Manager::coding_conversation_save = sub { my ($name, $list) = @_; $saved = $list; 1 };
	local *subs::coding_run_current = sub { { state => 'finished' } };
	local *subs::coding_conversation_config = sub { { model => 'fake-model', fallback => '' } };
	local *subs::ai_chat_parts_with_fallback = sub {
		return ( [ { type => 'text', text => 'The task is the zoom; the file is display/04_zoom.js.' } ], undef );
	};
	my $out = &subs::coding_conversation_compact('ide');
	is($out->{'ok'}, 1, 'a long thread compacts');
	is($out->{'before'}, 8, 'the turns before are counted');
	is($out->{'after'}, 3, 'and the note plus the last two remain');
	is(ref $saved, 'ARRAY', 'the new thread is saved');
	is(scalar @{$saved}, 3, 'as three turns');
	like($saved->[0]{'content'}, qr/^Compacted earlier context:\n.*04_zoom\.js/s,
		'the first turn is the handoff note');
	is($saved->[1]{'content'}, 'turn 7', 'the last two turns are kept as they were');
	is($saved->[2]{'content'}, 'turn 8', 'in order');
}

{
	no warnings 'redefine';
	local *Manager::coding_conversation_load = sub { turns(8) };
	local *subs::coding_run_current = sub { { state => 'active' } };
	my $out = &subs::coding_conversation_compact('ide');
	is($out->{'ok'}, 0, 'a live run is not compacted under itself');
	like($out->{'error'}, qr/stop the run/, 'and says to stop it');
}

# The worker owns a queued run and compacts its own thread before the first call;
# that is not a second writer, so it may skip the live-run refusal.
{
	no warnings 'redefine';
	local *Manager::coding_conversation_load = sub { turns(8) };
	local *Manager::coding_conversation_save = sub { my ($name, $list) = @_; $saved = $list; 1 };
	local *subs::coding_run_current = sub { { state => 'queued' } };
	local *subs::coding_conversation_config = sub { { model => 'fake-model', fallback => '' } };
	local *subs::ai_chat_parts_with_fallback = sub { return ( [ { type => 'text', text => 'the handoff' } ], undef ) };
	my $out = &subs::coding_conversation_compact('ide', { force => 1 });
	is($out->{'ok'}, 1, 'the worker compacts a queued thread before its run');
	is(scalar @{$saved}, 3, 'into the note and the last two turns');
}

{
	no warnings 'redefine';
	local *Manager::coding_conversation_load = sub { turns(4) };
	my $out = &subs::coding_conversation_compact('ide');
	is($out->{'ok'}, 0, 'a short thread is left alone');
	like($out->{'error'}, qr/already short/, 'and says why');
}

{
	no warnings 'redefine';
	local *Manager::coding_conversation_load = sub { turns(8) };
	local *subs::coding_run_current = sub { { state => 'finished' } };
	local *subs::coding_conversation_config = sub { { model => 'fake-model' } };
	local *subs::ai_chat_parts_with_fallback = sub { return (undef, 'the model is down') };
	local *Manager::coding_conversation_save = sub { $saved = 'changed'; 1 };
	$saved = undef;
	my $out = &subs::coding_conversation_compact('ide');
	is($out->{'ok'}, 0, 'a model failure does not compact');
	like($out->{'error'}, qr/model is down/, 'and carries the model error');
	ok(!defined $saved, 'and writes nothing');
}

# ---- the press is wired everywhere -----------------------------------------
my $template = read_file("$root/templates/apps/coding_chat.html.ep");
like($template, qr/<button[^>]+class="coding_chat_stop\b/, 'stop is a button');
like($template, qr/<button[^>]+class="coding_chat_compact\b/, 'compact is a button');
like($template, qr/<button[^>]+class="coding_chat_forget\b/, 'forget is a button');
like($template, qr/coding_chat_stop.*coding_chat_compact.*coding_chat_forget/s,
	'and compact sits between stop and forget');

my $js = read_file("$root/public/js/manager/coding.js");
like($js, qr/function codingChatCompact\b/, 'the compact press has a helper');
like($js, qr{/\^\\/compact\$/i\.test\(task\)}, 'and /compact runs the same helper');
like($js, qr{'/manager/coding/compact'}, 'and posts to its route');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc11.pm");
like($routes, qr{'/manager/coding/compact'}, 'the local route exists');
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($ctrl, qr/sub action_37580\b/, 'with its action');
my $host_routes = read_file("$root/lib/JawnOS/Routes/manager_agent_host.pm");
like($host_routes, qr{'/manager/agent/host/compact'}, 'the host route exists');
my $host_ctrl = read_file("$root/lib/JawnOS/Controller/manager_agent_host.pm");
like($host_ctrl, qr/sub action_41215\b/, 'with its peer-gated action');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_conversation_compact/, 'the helper is in the domain map');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Compact this conversation'/, 'the help topic names Compact');
like($help, qr/Compact \(or typing \/compact in the composer\) turns the thread/, 'and says what it does');

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/cache_rate\s+=>/, 'the run view carries the cache rate');
like($coding, qr/tokens_cached\s+=>/, 'and the cached token count');
like($coding, qr/coding_conversation_tokens_in\s+=>/, 'and the push frame carries the thread total');

my $panels = read_file("$root/public/js/manager/coding/02_panels.js");
like($panels, qr/coding_chat_stats_total/, 'the bar paints the conversation total');
like($panels, qr/coding_conversation_tokens_in/, 'from the view\'s conversation fields');
like($template, qr/coding_chat_stats_total/, 'the total has its own span');

done_testing();
