# tests-for: lib/JawnOS/Controller/manager_misc2.pm
# covers:    The volume route accepts the leading plus people and models say for
#           "up" (delta=+10, volume=+40), strips it before the relay, and still
#           refuses a value that is not a number.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Mojolicious;
use Mojo::Transaction::HTTP;

require 'JawnOS/Controller/manager_misc2.pm';

sub call_volume {
	my (%params) = @_;
	my $app = Mojolicious->new(quiet => 1);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('POST');
	$tx->req->url->path('/manager/volume/set');
	$tx->req->headers->content_type('application/x-www-form-urlencoded');
	$tx->req->body(join('&', map { $_ . '=' . $params{$_} } sort keys %params));
	my $c = $app->build_controller($tx);
	my $captured;
	local *subs::volume_relay = sub { $captured = $_[0]; return { ok => 1, volume => 40 } };
	Manager::action_45412($c);
	return ($c->res->json, $captured);
}

my ($res, $relay) = call_volume(delta => '%2B10', target => 'self');
is($res->{'ok'}, 1, 'delta=+10 is accepted');
is($relay->{'data'}->{'delta'}, '10', 'the leading plus is stripped before the relay');
is($relay->{'to'}, 'self', 'the target still reaches the relay');

($res, $relay) = call_volume(volume => '%2B40', target => 'all');
is($res->{'ok'}, 1, 'volume=+40 is accepted');
is($relay->{'data'}->{'volume'}, '40', 'and normalized');
is($relay->{'to'}, 'all', 'the house target still reaches the relay');

($res, $relay) = call_volume(delta => '-10');
is($res->{'ok'}, 1, 'a negative delta still works');
is($relay->{'data'}->{'delta'}, '-10', 'and is unchanged');

($res, $relay) = call_volume(delta => 'abc');
is($res->{'ok'}, 0, 'a non-numeric delta is refused');
like($res->{'error'}, qr/level or a change/, 'with the route\'s own error');

done_testing();
