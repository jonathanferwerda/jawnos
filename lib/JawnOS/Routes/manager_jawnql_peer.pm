package JawnOS::Routes::manager_jawnql_peer;

# The signed-peer half of the jawnql slice 7 Peer=13 rail (job 00000810): a
# peer posts one raw JQPEER1 envelope here and the machine forwards it to its
# local jawnqld socket. Every row is a signed peer route (peer_verify +
# peer_allows trusted) and the browser never reaches it directly.
use strict;
use warnings;

sub routes {
	return (
	[41222, 'post', '/manager/jawnql/peer_envelope', 'action_41222'],
	);
}

1;
