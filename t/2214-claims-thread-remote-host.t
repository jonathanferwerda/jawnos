# tests-for: public/js/manager/ide_agent.js lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_agent_host.pm lib/JawnOS/Routes/manager_agent_host.pm
# covers:    Claims Send/Prompt to Agent when the IDE's machine picker names a remote agent host:
#            a laptop with the board relayed from the dev box has no local claim job files, so
#            job-scoped claim actions relay to the host's /manager/agent/host/claims route.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Slurp qw(read_file);

use lib "$FindBin::Bin/lib", "t/lib";
use JawnOSTest;

subs::preload(qw(
	intelligence_claim_job intelligence_claim_prompt intelligence_claim_remote_host
	intelligence_claim_job_vote intelligence_claim_job_delete
	intelligence_claim_thread_start intelligence_claim_thread_link
	intelligence_claim_ready_slices intelligence_claim_ready_start
));

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $domain = source('lib/JawnOS/Domain/Intelligence.pm');
my $host_ctrl = source('lib/JawnOS/Controller/manager_agent_host.pm');
my $host_routes = source('lib/JawnOS/Routes/manager_agent_host.pm');
my $loader = source('lib/JawnOS/Domain/Loader.pm');

like($domain, qr/sub intelligence_claim_remote_host\b/, 'the domain finds the host that owns the claim job files');
like($domain, qr/_claim_local_board/, 'the host choice checks whether this checkout has claim files');
like($domain, qr{/manager/agent/host/claims}, 'job-scoped claim actions relay over the host rail');
like($domain, qr/store_host/, 'the host start records its signatorial for the gateway');
like($loader, qr/\bintelligence_claim_remote_host\b/, 'the domain loader maps the remote host helper');
like($domain, qr/request_timeout\s*=>\s*30/, 'the relayed board fetch allows the source board build time (it routinely exceeds 4s)');
like($host_routes, qr{\[41221, 'post', '/manager/agent/host/claims', 'action_41221'\]}, 'the host claims route is registered as 41221');
like($host_ctrl, qr/sub action_41221\b/, 'the peer host controller has the claims relay action');
like($host_ctrl, qr/no_relay\s*=>\s*1/, 'the relayed action never bounces back to a peer');
like($host_ctrl, qr/store_host/, 'the relayed action keeps the host signatorial on a started thread');
like($host_ctrl, qr/peer_verify\s*\(/, 'the claims relay verifies the peer signature');
like($host_ctrl, qr/peer_allows\s*\([^)]*'trusted'/, 'the claims relay requires the Trusted rung');

# A dispatched job read, prompt, link and thread start all reach the peer route
# with the operation name, and their answer travels back unchanged.
{
	my @calls;
	my $fake = sub {
		my ($host, $method, $path, $form) = @_;
		push @calls, { host => $host, method => $method, path => $path, form => $form };
		my $op = $form->{'op'} // '';
		return { ok => 1, id => '00000123', prompt => 'P', job => { id => '00000123' } }
			if $op eq 'job' || $op eq 'prompt';
		return { ok => 1, id => '00000123', conversation => 'slice-00000123', host => 'devbox', queued => 1 }
			if $op eq 'thread';
		return { ok => 1, id => '00000123', conversation => 'ide_agent_1', host => 'devbox', linked => 1 }
			if $op eq 'link';
		return { ok => 1, id => '00000123', vote => 'up' }
			if $op eq 'vote';
		return { ok => 1, id => '00000123', removed => ['00000123'] }
			if $op eq 'delete';
		return { ok => 0, error => 'unexpected op' };
	};
	my $job = &subs::intelligence_claim_job('00000123', claim_host => 'devbox', claim_forward => $fake);
	is($job->{'ok'}, 1, 'the job read relays');
	is($calls[-1]->{'path'}, '/manager/agent/host/claims', 'the job read uses the host claims route');
	is($calls[-1]->{'form'}->{'op'}, 'job', 'the job read carries its operation');

	my $prompt = &subs::intelligence_claim_prompt('00000123', claim_host => 'devbox', claim_forward => $fake);
	is($prompt->{'ok'}, 1, 'the prompt build relays');
	is($prompt->{'prompt'}, 'P', 'the forwarded prompt travels back');
	is($calls[-1]->{'form'}->{'op'}, 'prompt', 'the prompt carries its operation');

	my $thread = &subs::intelligence_claim_thread_start('00000123',
		claim_host => 'devbox', claim_forward => $fake, host => 'devbox', source => 'ide_agent_9', prompt => 'do it');
	is($thread->{'ok'}, 1, 'the slice thread start relays');
	is($thread->{'host'}, 'devbox', 'the forwarded thread keeps the host');
	is($calls[-1]->{'form'}->{'op'}, 'thread', 'the thread start carries its operation');
	is($calls[-1]->{'form'}->{'host'}, 'devbox', 'the chosen host rides the relay');
	is($calls[-1]->{'form'}->{'source'}, 'ide_agent_9', 'the source conversation rides the relay');

	my $link = &subs::intelligence_claim_thread_link('00000123',
		claim_host => 'devbox', claim_forward => $fake, conversation => 'ide_agent_1',
		host => 'devbox', prompt => 'do it');
	is($link->{'ok'}, 1, 'the prompt-to-agent link relays');
	is($calls[-1]->{'form'}->{'op'}, 'link', 'the link carries its operation');
	is($calls[-1]->{'form'}->{'conversation'}, 'ide_agent_1', 'the conversation rides the relay');

	# An over-padded id (ten digits) names the same 8-digit job, so the relayed
	# form always carries the board's id and never the padding.
	my $vote = &subs::intelligence_claim_job_vote('0000000123', 'up',
		claim_host => 'devbox', claim_forward => $fake);
	is($vote->{'ok'}, 1, 'the vote relays to the host that owns the job files');
	is($calls[-1]->{'form'}->{'op'}, 'vote', 'the vote carries its operation');
	is($calls[-1]->{'form'}->{'id'}, '00000123', 'a ten-digit id is normalized before it relays');
	is($calls[-1]->{'form'}->{'vote'}, 'up', 'the chosen thumb rides the relay');

	my $del = &subs::intelligence_claim_job_delete('0000000123',
		claim_host => 'devbox', claim_forward => $fake);
	is($del->{'ok'}, 1, 'the delete relays to the host that owns the job files');
	is($calls[-1]->{'form'}->{'op'}, 'delete', 'the delete carries its operation');
	is($calls[-1]->{'form'}->{'id'}, '00000123', 'a ten-digit id is normalized before the delete relays');
	is_deeply($del->{'removed'}, ['00000123'], 'the removed ids travel back');

	# The host side runs both ops against its own board without bouncing back.
	like($host_ctrl, qr/\$op eq 'vote'/, 'the host claims route handles a relayed vote');
	like($host_ctrl, qr/\$op eq 'delete'/, 'the host claims route handles a relayed delete');
	like($host_ctrl, qr/intelligence_claim_job_vote\(\$id, \$vote, no_relay => 1\)/,
		'the relayed vote runs locally with no bounce');
	like($host_ctrl, qr/intelligence_claim_job_delete\(\$id, no_relay => 1\)/,
		'the relayed delete runs locally with no bounce');
}

done_testing();
