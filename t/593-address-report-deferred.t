# tests-for: perl/AddressDirectory.pl
# covers:    POST /manager/address_report answers before the peer fan-out. The
#            stable-address probe and push/_forward_report are network work (up
#            to seconds per peer), so they run in a subprocessor child and never
#            hold the request worker; a second report for the same subject in
#            the coalesce window shares the first fan-out.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = root();
my $loaded = do "$root/perl/AddressDirectory.pl";
is($@, '', 'AddressDirectory.pl compiles');
ok($loaded, 'AddressDirectory.pl loads');

# A tiny controller: just the methods route_report touches.
package THeaders;
sub new { bless {}, shift }
sub header { undef }

package TReq;
sub new { bless { json => $_[1], headers => THeaders->new }, shift }
sub json { $_[0]->{json} }
sub headers { $_[0]->{headers} }

package TTx;
sub new { bless {}, shift }
sub remote_address { '127.0.0.1' }
sub local_address { '127.0.0.1' }

package TCtrl;
sub new {
	my ($class, $json, $params) = @_;
	return bless {
		req      => TReq->new($json),
		tx       => TTx->new,
		params   => ($params || {}),
		rendered => undef,
	}, $class;
}
sub req { $_[0]->{req} }
sub tx { $_[0]->{tx} }
sub param { my ($self, $name) = @_; return $self->{params}{$name}; }
sub render { my ($self, %args) = @_; $self->{rendered} = \%args; return $self; }

package main;

my $subject = {
	signatorial => 'caller-a',
	ip          => '192.168.1.10',
	port        => 45545,
	manager     => 'https://192.168.1.10:45545',
	device      => 'computer',
};

# --- a server report: answer first, probe and push in the child -------------
{
	my ($captured, $probe, $push, $forward, $writes) = (undef, 0, 0, 0, 0);
	local *AddressDirectory::_caller_row         = sub { { signatorial => 'caller-a' } };
	local *AddressDirectory::_caller_ok          = sub { 1 };
	local *AddressDirectory::_row_for_sig        = sub { $subject };
	local *AddressDirectory::_network_from_report = sub { ({}, '192.168.1.10', 45545, 45545) };
	local *AddressDirectory::_generation         = sub { $_[0] ? 8 : 7 };
	local *AddressDirectory::directory_records   = sub { { 'peer-b' => { port => 45545 } } };
	local *AddressDirectory::_is_server_here     = sub { 1 };
	local *AddressDirectory::_recently           = sub { 0 };
	local *AddressDirectory::_stamp              = sub { 1 };
	local *AddressDirectory::push                = sub { $push++; return 1 };
	local *AddressDirectory::_forward_report     = sub { $forward++; return 1 };
	local *subs::peer_stable_ip                  = sub { $probe++; return { ip => '192.168.1.10', changed => 0 } };
	local *subs::db_update                       = sub { $writes++; return 1 };
	local *subs::log_writer                      = sub { 1 };
	local *subs::subprocessor                    = sub { $captured = $_[0]; return 1 };

	my $c = TCtrl->new(
		{ signatorial => 'caller-a', hostname => 'h', port => 45545, device => 'computer' },
		{ signatorial => 'caller-a' },
	);
	AddressDirectory::route_report($c);

	is($c->{rendered}{json}{ok}, 1, 'the report answers ok');
	is($c->{rendered}{json}{generation}, 8, 'the server generation is in the reply');
	ok(ref $c->{rendered}{json}{directory} eq 'HASH', 'the directory is in the reply');
	ok($writes >= 1, 'the local facts land before the reply');
	is($probe, 0, 'the stable-address probe is not on the request path');
	is($push, 0, 'push is not on the request path');
	ok(ref $captured eq 'CODE', 'the fan-out was handed to a subprocessor child');

	$captured->() if ref $captured eq 'CODE';
	is($probe, 1, 'the child runs the stable-address probe');
	is($push, 1, 'and the child pushes the directory');
}

# --- a non-server relay: the forward also waits for the child ----------------
{
	my ($captured, $forward, $push, $recent) = (undef, 0, 0, 0);
	local *AddressDirectory::_caller_row       = sub { { signatorial => 'caller-a' } };
	local *AddressDirectory::_caller_ok        = sub { 1 };
	local *AddressDirectory::_row_for_sig      = sub { $subject };
	local *AddressDirectory::_network_from_notice = sub { ({}, '192.168.1.10', 45545, 45545) };
	local *AddressDirectory::_generation       = sub { 7 };
	local *AddressDirectory::directory_records = sub { {} };
	local *AddressDirectory::_is_server_here   = sub { 0 };
	local *AddressDirectory::_recently         = sub { $recent };
	local *AddressDirectory::_stamp            = sub { 1 };
	local *AddressDirectory::push              = sub { $push++; return 1 };
	local *AddressDirectory::_forward_report   = sub { $forward++; return 1 };
	local *subs::lan_presence_verify           = sub { 1 };
	local *subs::peer_stable_ip                = sub { return { ip => '192.168.1.10', changed => 0 } };
	local *subs::db_update                     = sub { 1 };
	local *subs::log_writer                    = sub { 1 };
	local *subs::subprocessor                  = sub { $captured = $_[0]; return 1 };

	my $c = TCtrl->new(
		{ notice => { signatorial => 'caller-a', ts => CORE::time() } },
		{ signatorial => 'caller-a' },
	);
	AddressDirectory::route_report($c);

	is($forward, 0, 'the relay forward is not on the request path');
	ok(ref $captured eq 'CODE', 'the relay fan-out was handed to a child');
	$captured->() if ref $captured eq 'CODE';
	is($forward, 1, 'and the child forwards the signed notice');
	is($push, 0, 'a non-server never pushes');

	# --- a repeated report inside the window starts no second child ----------
	$captured = undef;
	$recent = 1;
	my $again = TCtrl->new(
		{ notice => { signatorial => 'caller-a', ts => CORE::time() } },
		{ signatorial => 'caller-a' },
	);
	AddressDirectory::route_report($again);
	ok(!defined $captured, 'a repeated report inside the coalesce window starts no child');
}

done_testing();
