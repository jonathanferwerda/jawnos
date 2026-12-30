#!/usr/bin/perl
package Manager;

# manager_jawnql_peer: the signed-peer half of the jawnql slice 7 rail (job
# 00000810). A peer posts one raw JQPEER1 envelope here over the signed peer
# TLS rail (peer_verify + peer_allows trusted); this machine refuses a shunned
# peer, forwards the opaque envelope to its local jawnqld Peer=13 socket via
# subs::sync_jawnql_peer_envelope_local, and returns the raw reply envelope.
# The service enforces its own session token and --shun-file snapshot; this
# edge adds the device_identity_shunned() check and never parses or rewrites
# the envelope (no SyncKey here). The routes are in
# lib/JawnOS/Routes/manager_jawnql_peer.pm.
use strict;
use warnings;
use utf8;

# POST /manager/jawnql/peer_envelope
sub action_41222 {
	my $c = shift;
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm) && &subs::peer_allows($c, $rm, 'trusted')) {
		$c->rendered(403);
		return;
	}
	# The shun holds at both boundaries: here before the local proxy, and again
	# inside jawnqld's own --shun-file snapshot before the handler sees it.
	if (&subs::device_identity_shunned(
		signatorial => $rm->{'signatorial'}, uuid => $rm->{'uuid'},
		peer_uuid => $rm->{'uuid'}, machine_uuid => $rm->{'uuid'}, mac => $rm->{'mac'})) {
		$c->res->headers->content_type('text/plain');
		$c->render(text => 'SVC_SHUNNED: peer identity is shunned');
		return;
	}
	my $body = $c->req->body;
	$body = $body->slurp if ref $body;
	my $limit = 16 * 1024 * 1024;
	unless (defined $body && length($body) && length($body) <= $limit) {
		$c->rendered(length($body // '') > $limit ? 413 : 400);
		return;
	}
	my ($reply, $err) = &subs::sync_jawnql_peer_envelope_local($body);
	unless (defined $reply) {
		my $why = defined $err && length $err ? $err : 'jawnql peer proxy failed';
		$c->res->code(502);
		$c->res->headers->content_type('text/plain');
		$c->render(text => $why);
		return;
	}
	$c->res->headers->content_type('application/octet-stream');
	$c->render(data => $reply);
}

1;
