# tests-for: lib/JawnOS/Controller/manager_configure2.pm lib/JawnOS/Domain/Device.pm
# covers:    The RD route hands the roster row's signatorial and the link's ip to
#            the shared device_forget cleanup. The cleanup owns the tombstone and
#            every other store; t/1190 proves that half.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require 'JawnOS/Controller/manager_configure2.pm';

package RosterProbe;
sub new {
	my ($class, %p) = @_;
	return bless { params => \%p, rendered => undef }, $class;
}
sub param { my ($s, $k) = @_; return $s->{'params'}->{$k} }
sub render {
	my ($s, %o) = @_;
	$s->{'rendered'} = $o{'text'};
	return $s;
}

package main;

{
	my @forgot;
	no warnings 'redefine';
	local *subs::device_forget = sub { push @forgot, $_[0]; return { ok => 1 } };
	my $c = RosterProbe->new(ip => '192.168.1.149', signatorial => '');
	Manager::action_11684($c);
	is($c->{'rendered'}, 'ok', 'the route still answers ok');
	is(scalar @forgot, 1, 'one cleanup is asked for');
	is($forgot[0]->{'signatorial'}, '', 'by the signatorial the caller named, even empty');
	is($forgot[0]->{'ip'}, '192.168.1.149', 'and the link address, so a row with no name still matches');
	is($forgot[0]->{'source'}, 'remote_device_disconnect', 'marked as the RD path');
}

{
	my @forgot;
	no warnings 'redefine';
	local *subs::device_forget = sub { push @forgot, $_[0]; return { ok => 1 } };
	my $c = RosterProbe->new(signatorial => 'legacy');
	Manager::action_11684($c);
	is($c->{'rendered'}, 'ok', 'a named row answers ok');
	is($forgot[0]->{'signatorial'}, 'legacy', 'and goes by its signatorial');
}

done_testing();
