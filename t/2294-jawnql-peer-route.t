#!/usr/bin/perl
# tests-for: lib/JawnOS/Routes/manager_jawnql_peer.pm lib/JawnOS/Controller/manager_jawnql_peer.pm
# covers:    the Manager signed-peer POST /manager/jawnql/peer_envelope route
#            (action 41222) that forwards one raw JQPEER1 envelope to the local
#            jawnqld Peer=13 proxy behind the signed peer gate and the shun check.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Routes/manager_jawnql_peer.pm";

my @rows = JawnOS::Routes::manager_jawnql_peer::routes();
is(scalar(@rows), 1, 'the peer envelope route is one row');
is_deeply($rows[0], [41222, 'post', '/manager/jawnql/peer_envelope', 'action_41222'],
	'the row is POST /manager/jawnql/peer_envelope with action 41222');

my $src = read_file("$root/lib/JawnOS/Controller/manager_jawnql_peer.pm");
like($src, qr/^sub action_41222\b/m, 'the controller defines action_41222');
like($src, qr/sub action_41222.*?db_select\('remote_machines'.*?peer_verify\(\$c, \$rm\).*?peer_allows\(\$c, \$rm, 'trusted'\)/s,
	'the action gates on the signed peer rail and the trusted rung');
like($src, qr/device_identity_shunned\(/s, 'the action checks the shun authority before proxying');
like($src, qr/SVC_SHUNNED/, 'a shunned peer is refused with SVC_SHUNNED');
like($src, qr/\$c->req->body/, 'the raw request body is the opaque envelope');
like($src, qr/16 \* 1024 \* 1024/, 'the 16 MiB service payload cap is enforced');
like($src, qr/sync_jawnql_peer_envelope_local\(\$body\)/, 'the envelope is forwarded to the local jawnqld proxy');
like($src, qr/content_type\('application\/octet-stream'\)/, 'the raw reply envelope is returned as octet-stream');

done_testing();
