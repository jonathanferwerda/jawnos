#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/AgentHost.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Routes.pm lib/JawnOS/Routes/manager_agent_host.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Controller/manager_misc11.pm
# covers:    the coding agent's explicit host (agentic mode, phase 3): the
#           agent_host_* domain subs and their loader map, the peer route group,
#           the signed gate on every peer action, and the browser routes that
#           forward to a remote host while local stays as it was. The agents list
#           reuses each host's memoised rows for conversation state, so a poll
#           never dials a peer once per conversation; a failed host backs off.
#
# This is a source-parsing test on purpose: it needs no live database, no peer
# and no running Manager. The runtime shapes are exercised where the routes run.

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

my $root = "$FindBin::Bin/..";

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub sub_body {
	my ($text, $name) = @_;
	my ($body) = $text =~ /sub\s+\Q$name\E\s*(?:\([^)]*\))?\s*\{(.*?)\n\}/s;
	return $body // '';
}

# --- the domain subs are reachable by name --------------------------------
# A domain sub no loader maps is dead surface: AUTOLOAD cannot find it. The
# private helpers are mapped too because the loader is the only path to them.
require JawnOS::Domain::Loader;

my @agent_host_subs = qw(
	agent_host_sig agent_host_local agent_host_default agent_host_rows agent_host_for
	agent_host_set agent_host_run_set agent_host_run_get agent_host_resolve
	agent_host_forward _agent_host_clean _agent_host_name
);
is_deeply(
	[ grep { !subs::provides($_) } @agent_host_subs ],
	[],
	'every agent_host_* sub is registered in the domain loader'
);

my $loader = source('lib/JawnOS/Domain/Loader.pm');
like(
	$loader,
	qr/JawnOS::Domain::AgentHost' for qw\([^)]*\bagent_host_forward\b/,
	'the host helpers are mapped to Domain::AgentHost'
);
like($loader, qr/\bagent_host_default\b/, 'the default-host helper is mapped too');

require JawnOS::Domain::AgentHost;
ok(defined &subs::agent_host_forward, 'Domain::AgentHost defines agent_host_forward');

# --- the host choice is one value for the house -----------------------------
{
	my %store;
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		my $dev = $a->{'device'} // 'computer';
		return $store{ $a->{'setting'} }{$dev};
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		my $dev = $a->{'device'} // 'computer';
		$store{ $a->{'setting'} }{$dev} = $a->{'value'};
		return 1;
	};
	local *subs::agent_host_sig = sub { 'dev' };

	&subs::agent_host_set('conv', 'dev');
	is($store{'agent_host_conv'}{'all'}, 'dev', 'the host is stored for the house');
	is(&subs::agent_host_for('conv'), 'local', 'the host machine reads its own identity as local');

	$store{'agent_host_conv'}{'all'} = 'other';
	is(&subs::agent_host_for('conv'), 'other', 'another peer stays a peer');

	delete $store{'agent_host_conv'}{'all'};
	$store{'agent_host_conv'}{'computer'} = 'old';
	is(&subs::agent_host_for('conv'), 'old', 'the old per-device row is the fallback');

	$store{'agent_host_conv'}{'all'} = '';
	is(&subs::agent_host_for('conv'), 'local', 'an explicit local house value maps to local');
}
{
	local *subs::agent_host_sig = sub { 'dev' };
	local *subs::agent_host_run_get = sub { '' };
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return 'dev' if ($a->{'setting'} // '') eq 'agent_host_conv' && ($a->{'device'} // '') eq 'all';
		return undef;
	};
	local *subs::db_select = sub { die 'a local host must not be looked up as a peer' };
	my ($host, $rm) = &subs::agent_host_resolve('conv', undef, undef);
	is($host, 'local', 'the host\'s own signatorial resolves to local');
	ok(!defined $rm, 'and has no remote row');
}
{
	local *subs::agent_host_sig = sub { 'dev' };
	my $r = &subs::agent_host_forward('dev', 'get', '/manager/agent/host/hosts', {});
	like($r->{'error'} // '', qr/this machine/, 'forward refuses to dial this machine');
}

# --- the default host comes from the nightly coding box --------------------
# `qa_nightly_device` is a house setting (device 'all'); its value is a
# signatorial, 'none', or ''. Empty, none, this machine and an unknown name all
# mean local; a dialable remote_machines row is the default peer.
my $agenthost = source('lib/JawnOS/Domain/AgentHost.pm');
my $default = sub_body($agenthost, 'agent_host_default');
ok(length $default, 'agent_host_default exists');
like($default, qr/qa_nightly_device/, 'the default reads the nightly coding box');
like($default, qr/lc\(\$nightly\) eq 'none'/, 'none means local');
like($default, qr/!length \$nightly/, 'an empty setting means local');
like($default, qr/agent_host_sig/, 'this machine is compared by its signatorial');
like($default, qr/remote_machines/, 'a remote default must be a known row');
like($default, qr/manager/, 'a remote default must carry a manager');
like($default, qr/return 'local'/, 'the fallback is local');

my $forward_body = sub_body($agenthost, 'agent_host_forward');
like($forward_body, qr/connect_timeout/, 'a forward can bound its connect time');
like($forward_body, qr/request_timeout/, 'a forward can bound its request time');
like($forward_body, qr/\$opts->\{'inactivity_timeout'\}/, 'an unset inactivity timeout keeps the old ten seconds');
like($forward_body, qr/cause\s*=>\s*\$class/, 'a dead forward keeps a short cause class and names the plain reason');

my $host_rows = sub_body($agenthost, 'agent_host_rows');
like($host_rows, qr/agent_host_default/, 'the host rows read the default');
like($host_rows, qr/default'\}\s*=\s*1/, 'the matching row is marked default');

# --- a host's agent list is fetched through a memoised coderef -------------
# A named sub would need a loader map the other agent owns, so the cache is a
# package coderef: it bounds a slow peer to one call per window and never dies.
like($agenthost, qr/our\s+%agent_host_agents_memo/, 'AgentHost declares the per-host memo');
like($agenthost, qr/our\s+\$agent_host_agents_fetch\s*=\s*sub/, 'AgentHost declares the fetch coderef');
unlike($agenthost, qr/sub\s+agent_host_agents_fetch\b/, 'the cache is not a named sub the loader must map');
my ($fetch_body) = $agenthost =~ /our\s+\$agent_host_agents_fetch\s*=\s*sub\s*\{(.*?)\n\};/s;
ok(length $fetch_body, 'the fetch coderef has a body');
like($fetch_body, qr/agent_host_forward/, 'the coderef forwards to the host');
like($fetch_body, qr{/manager/agent/host/agents}, 'the coderef asks the host agent registry');
like($fetch_body, qr/connect_timeout\s*=>\s*2/, 'the agents fetch bounds its connect time');
like($fetch_body, qr/inactivity_timeout\s*=>\s*3/, 'the agents fetch bounds its inactivity time');
like($fetch_body, qr/request_timeout\s*=>\s*4/, 'the agents fetch bounds its request time');
like($fetch_body, qr/\?\s*5\s*:\s*30/, 'a success is cached for five seconds and a failure for thirty');
like($fetch_body, qr/\{ at =>/, 'the memo records when it was filled');
like($fetch_body, qr/ok\s*=>/, 'the memo records whether the fetch succeeded');
like($fetch_body, qr/rows =>/, 'the memo stores the shaped rows');
like($fetch_body, qr/return \[\]/, 'a failed or local fetch degrades to an empty list');
like($fetch_body, qr/eval/, 'the fetch cannot die');

# --- the route group is registered ----------------------------------------
require JawnOS::Routes;
no warnings 'once';
ok(
	( grep { $_ eq 'manager_agent_host' } @JawnOS::Routes::NAMES ),
	'manager_agent_host is in the @NAMES route group'
);

require JawnOS::Routes::manager_agent_host;
my @rows = JawnOS::Routes::manager_agent_host->routes;
is(scalar @rows, 21, 'the peer host group has twenty-one routes');

my %route_at = map { $_->[2] => $_ } @rows;
my %expected = (
	'/manager/agent/host/hosts'   => 'get',
	'/manager/agent/host/heal'    => 'post',
	'/manager/agent/host/run'     => 'get',
	'/manager/agent/host/cancel'  => 'post',
	'/manager/agent/host/approve' => 'post',
	'/manager/agent/host/reject'  => 'post',
	'/manager/agent/host/forget'  => 'post',
	'/manager/agent/host/thread'  => 'get',
	'/manager/agent/host/agents'  => 'get',
	'/manager/agent/host/archive' => 'post',
	'/manager/agent/host/delete'  => 'post',
	'/manager/agent/host/config'  => 'post',
	'/manager/agent/host/relay'   => 'post',
	'/manager/agent/host/land'    => 'post',
	'/manager/agent/host/compact' => 'post',
	'/manager/agent/host/steer'   => 'post',
	'/manager/agent/host/exec'    => 'post',
	'/manager/agent/host/screen'  => 'post',
	'/manager/agent/host/webui'   => 'post',
	'/manager/agent/host/wake'    => 'post',
	'/manager/agent/host/claims'  => 'post',
);
is_deeply([ sort keys %route_at ], [ sort keys %expected ], 'every peer path is present exactly once');
for my $path ( sort keys %expected ) {
	my $row = $route_at{$path};
	ok($row, "$path is routed");
	is($row->[1], $expected{$path}, "$path uses the right method");
	is($row->[3], 'action_' . $row->[0], "$path is handled by action_$row->[0]");
}

# --- every peer action carries the signed gate -----------------------------
my $peer_ctrl = source('lib/JawnOS/Controller/manager_agent_host.pm');
for my $row (@rows) {
	my $action = $row->[3];
	my $body = sub_body($peer_ctrl, $action);
	ok(length $body, "$action exists in the controller");
	like($body, qr/param\('signatorial'\)/, "$action reads the caller's signatorial");
	like($body, qr/peer_verify\s*\(/, "$action verifies the peer signature");
	like($body, qr/peer_allows\s*\([^)]*'trusted'/, "$action requires the Trusted rung");
	like($body, qr/rendered\(403\)/, "$action refuses an unsigned caller with 403");
}

# The host enforces its own model setting; the peer heal must not look for one
# on the laptop that has none.
my $peer_heal = sub_body($peer_ctrl, 'action_41202');
like($peer_heal, qr/coding_run_enqueue/, 'the peer heal enqueues the run');
unlike($peer_heal, qr/coding_assistant/, 'the peer heal does not demand a local model');
like($peer_heal, qr/coding_conversation_config_set/, 'the peer heal takes the gateway\'s choices');

# The host's agent list is shaped like the local list's rows: state and host,
# the peer gate untouched, and no local model required.
my $peer_list = sub_body($peer_ctrl, 'action_41209');
like($peer_list, qr/coding_run_current/, 'a coding row carries its run state');
like($peer_list, qr/agent_host_sig/, 'a row carries the host identity');
like($peer_list, qr/\bstate\s*=>/, 'the shaped row has a state field');
like($peer_list, qr/\bhost\s*=>/, 'the shaped row has a host field');
like($peer_list, qr/\buuid\s*=>/, 'a shaped row carries its uuid for the gateway tombstone filter');
like($peer_list, qr/eq 'coding' \? 'coding' : 'guide'/, 'guide rows are told from coding rows');
like($peer_list, qr/peer_verify\s*\(/, 'the host list still verifies the peer');
like($peer_list, qr/peer_allows\s*\([^)]*'trusted'/, 'the host list still requires Trusted');
like($peer_list, qr/rendered\(403\)/, 'the host list still refuses an unsigned caller');
unlike($peer_list, qr/coding_assistant/, 'the host list needs no local model');

# --- the browser routes accept host and forward ----------------------------
my $misc11 = source('lib/JawnOS/Controller/manager_misc11.pm');

my %forwards = (
	action_37291 => '/manager/agent/host/heal',
	action_37569 => '/manager/agent/host/run',
	action_37570 => '/manager/agent/host/cancel',
	action_37582 => '/manager/agent/host/steer',
	action_37571 => '/manager/agent/host/approve',
	action_37572 => '/manager/agent/host/reject',
	action_37338 => '/manager/agent/host/forget',
	action_37211 => '/manager/agent/host/thread',
);
for my $action ( sort keys %forwards ) {
	my $body = sub_body($misc11, $action);
	ok(length $body, "$action exists");
	like($body, qr/param\('host'\)/, "$action accepts a host");
	like($body, qr/agent_host_resolve/, "$action resolves the host");
	like($body, qr/agent_host_forward/, "$action forwards to a remote host");
	like($body, qr#\Q$forwards{$action}\E#, "$action forwards to $forwards{$action}");
}

# Local behaviour is untouched: heal still checks the local model and enqueues,
# and only the remote branch skips the check.
my $browser_heal = sub_body($misc11, 'action_37291');
like($browser_heal, qr/coding_conversation_config/, 'the browser heal checks the conversation model');
like($browser_heal, qr/coding_run_enqueue/, 'the browser heal keeps the local enqueue');
like($browser_heal, qr/agent_host_set/, 'a successful remote heal stores the conversation host');
like($browser_heal, qr/agent_host_run_set/, 'a successful remote heal stores the run host');

# The archive and config actions reach a peer that owns the conversation.
for my $pair (
	[ 'action_37257', '/manager/agent/host/archive' ],
	[ 'action_37573', '/manager/agent/host/config' ],
) {
	my ($action, $path) = @$pair;
	my $body = sub_body($misc11, $action);
	like($body, qr/agent_host_resolve/, "$action resolves the host");
	like($body, qr#\Q$path\E#, "$action forwards to $path");
}
my $coding_src = module_source('lib/JawnOS/Domain/Coding.pm');
$coding_src =~ s/[^\x00-\x7F]/ /g;
my $del_body = sub_body($coding_src, 'coding_conversation_delete');
like($del_body, qr/agent_host_resolve/, 'action_37256 resolves the host (via coding_conversation_delete)');
like($del_body, qr{/manager/agent/host/delete}, 'action_37256 forwards to /manager/agent/host/delete');
my $config_body = sub_body($misc11, 'action_37573');
like($config_body, qr/agent_host_resolve\(\$conversation, undef, \$c->param\('host'\)\)/,
	'the config save resolves the host the panel named, not only the stored one');
like($config_body, qr/\$reply->\{'config'\}/,
	'and answers with the host\'s own config');

# --- the agents list exposes state and host -------------------------------
my $list = sub_body($misc11, 'action_37193');
like($list, qr/\bstate\s*=>/, 'the agents list adds a state field');
like($list, qr/\bhost\s*=>/, 'the agents list adds a host field');
like($list, qr/agent_host_for/, 'the list reads each conversation host');
like($list, qr/coding_run_current/, 'a local conversation state comes from the run record');
unlike($list, qr/agent_host_forward/, 'the list does not dial a peer per conversation');
like($list, qr/remote_state/, 'the remote state comes from the host agent rows');
like($list, qr/\$remote_state\{\s*'coding:'\s*\.\s*\$name\s*\}/, 'a remote coding row reads its state from the host rows');
like($list, qr/agent_host_default/, 'the list reads the default host');
like($list, qr/default_host\s*=>/, 'the response carries default_host');
like($list, qr/setting like \?/, 'the host set is read from a settings prefix query');
like($list, qr/'agent_host_%'/, 'the list scans agent_host_* settings');
like($list, qr/\[0 \.\. 7\][^\n]*> 8|\@merge_hosts > 8/, 'the host set is capped at eight');
like($list, qr/agent_host_agents_fetch->\(\$host\)/, 'each host is asked through the cache coderef');
like($list, qr/\$host_rows\{\$host\}/, 'the host rows are fetched once and reused');
unlike($list, qr/agent_host_forward\(\s*\$default_host/, 'the list no longer calls the default host directly for agents');
like($list, qr/default'\}\s*=\s*1/, 'the default host row is marked');
like($list, qr/host => \$host/, 'merged rows name their host');
like($list, qr/\$kind \. ':' \. \$name/, 'peer rows dedupe by kind:name');
like($list, qr/local_at{\$key}/, 'a local row wins a name clash');
like($list, qr/\$local->{'host'}/, 'and carries the peer title when it points at that host');
like($list, qr/tombstoned/, 'the list drops host rows whose conversation is tombstoned locally');
like($list, qr/sync_log/, 'reading the durable single-row tombstones');
like($list, qr/agent_conversation/, 'for the agent conversation table');

# --- a non-JSON answer names the reason -----------------------------------
# The agent-host rail requires the Trusted rung, so a signed machine below it
# gets a 403 page; a key the peer did not accept gets the Gate page (served
# with a 200). Both used to collapse to the bare "the peer did not return
# JSON", which reads as a network fault. The forward now keeps the status and
# says which refusal it was. The user agent is faked, so no peer is dialled.
{
	package FakePeerRows;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }

	package FakePeerTx;
	sub new { bless { res => $_[1] }, $_[0] }
	sub result { return $_[0]->{'res'} }

	package FakePeerUA;
	sub new { bless { res => $_[1] }, $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub connect_timeout { return $_[0] }
	sub request_timeout { return $_[0] }
	sub get  { return FakePeerTx->new($_[0]->{'res'}) }
	sub post { return FakePeerTx->new($_[0]->{'res'}) }

	package FakePeerRes;
	sub new { bless { code => $_[1], body => $_[2] }, $_[0] }
	sub code { return $_[0]->{'code'} }
	sub body { return $_[0]->{'body'} }

	package main;

	my $row = { uuid => 'u-peer', signatorial => 'peer', manager => 'https://peer.example:45545/manager' };
	my $forward = sub {
		my ($code, $text) = @_;
		local *subs::agent_host_sig = sub { 'me' };
		local *subs::db_select = sub { FakePeerRows->new([ $row ]) };
		local *subs::peer_useragent = sub {
			return (FakePeerUA->new(FakePeerRes->new($code, $text)), { manager => $row->{'manager'} });
		};
		local *subs::peer_manager_base = sub { return 'https://peer.example:45545' };
		return &subs::agent_host_forward('peer', 'get', '/manager/agent/host/run', {});
	};

	my $refused = $forward->(403, '<html><body>Forbidden</body></html>');
	like($refused->{'error'} // '', qr/HTTP 403/, 'a 403 answer names the status');
	like($refused->{'error'} // '', qr/Trusted/, 'and says the Trusted rung is required');
	is($refused->{'status'}, 403, 'the status is still carried for a caller that reads it');

	my $gate = $forward->(200, '<!DOCTYPE html><html><head><title>Gate</title></head></html>');
	like($gate->{'error'} // '', qr/Gate page/, 'the Gate page is named, not just "not JSON"');
	like($gate->{'error'} // '', qr/did not accept this machine/, 'and it says the key was not accepted');

	my $other = $forward->(200, 'plain text');
	like($other->{'error'} // '', qr/HTTP 200/, 'any other non-JSON answer still names its status');

	my $ok = $forward->(200, '{"ok":1,"run":7}');
	is($ok->{'run'}, 7, 'a JSON hash still comes back decoded');
}

# A transport that dies (connect or inactivity timeout, a refused or reset
# connection) used to collapse to the bare "the peer did not answer" and the
# eval error was thrown away (job 00001341). The answer now names a mapped
# plain reason and keeps only a short cause class for the log - never the raw
# exception text, which can carry a URL, host or ticket (review note).
{
	package FakeDeadUA;
	sub new { bless { mode => $_[1] }, $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub connect_timeout { return $_[0] }
	sub request_timeout { return $_[0] }
	sub get {
		my $self = shift;
		die "Odd hiccup at https://user:sekret\@peer.example:45545/manager (Bearer sekret)\n" if ($self->{'mode'} // '') eq 'odd';
		die "Connect timeout for https://user:sekret\@peer.example:45545/manager (Bearer sekret)\n";
	}
	sub post { die "Inactivity timeout for https://user:sekret\@peer.example:45545/manager (Bearer sekret)\n" }

	package main;
	my $row = { uuid => 'u-peer', signatorial => 'peer', manager => 'https://peer.example:45545/manager' };
	local *subs::agent_host_sig = sub { 'me' };
	local *subs::db_select = sub { FakePeerRows->new([ $row ]) };
	local *subs::peer_manager_base = sub { return 'https://peer.example:45545' };

	local *subs::peer_useragent = sub { return (FakeDeadUA->new('connect'), { manager => $row->{'manager'} }) };
	my $dead = &subs::agent_host_forward('peer', 'get', '/manager/agent/host/run', {});
	like($dead->{'error'} // '', qr/the peer did not answer/, 'a transport death still says the peer did not answer');
	like($dead->{'error'} // '', qr/could not connect in time/, 'and names the connect timeout in plain words');
	is($dead->{'cause'}, 'connect_timeout', 'the cause is a short class, not the raw exception');
	unlike(($dead->{'error'} // '') . ' ' . ($dead->{'cause'} // ''), qr/sekret|peer\.example|Bearer|Connect timeout|hiccup/, 'the error and cause carry no raw URL, host, ticket or transport text');

	local *subs::peer_useragent = sub { return (FakeDeadUA->new('idle'), { manager => $row->{'manager'} }) };
	my $slow = &subs::agent_host_forward('peer', 'post', '/manager/agent/host/claims', {});
	like($slow->{'error'} // '', qr/went quiet before it answered/, 'an inactivity timeout reads as the peer going quiet');
	is($slow->{'cause'}, 'inactivity_timeout', 'and its cause is the inactivity class');

	local *subs::peer_useragent = sub { return (FakeDeadUA->new('odd'), { manager => $row->{'manager'} }) };
	my $odd = &subs::agent_host_forward('peer', 'get', '/manager/agent/host/run', {});
	like($odd->{'error'} // '', qr/the peer did not answer \(could not reach it\)/, 'an unknown transport failure gets the neutral fallback');
	is($odd->{'cause'}, 'transport_error', 'and the generic class');
	unlike(($odd->{'error'} // '') . ' ' . ($odd->{'cause'} // ''), qr/sekret|peer\.example|hiccup|Bearer/, 'never the raw exception text');
}

done_testing();
