# tests-for: perl/junderground.pl
# covers:    jg_key resolves the house key from the session's suds. Sessions
#            carry only suds_id now, so the client must hand crest_key_read()
#            subs::session_suds($c); asking the session for a `suds` field
#            returns undef and every signed call answers "house key locked".

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);

# junderground.pl declares package Manager itself. Load it from the repo, not
# a sandbox - the file needs no config, database or network.
my $root = abs_path("$FindBin::Bin/..");
{
	package Manager;
	do "$root/perl/junderground.pl";
}
die $@ if $@;
is(defined &Manager::jg_key, 1, 'junderground.pl defines Manager::jg_key');

package FakeSession;

sub new {
	my ($class, %args) = @_;
	return bless { %args }, $class;
}

sub session {
	my ($self, $key) = @_;
	return $self->{$key};
}

package main;

my $KEY = 'K' x 32;
my $CK2 = 'CK2:' . ('A' x 44) . ':' . ('B' x 16) . ':' . ('C' x 16);

# The core's crest_key_ok (subs::) is not loaded in this standalone test: stub the
# two forms it accepts - the raw 32-byte Ed25519 key and the hybrid CK2/CK3 blob.
sub crest_key_ok_stub {
	my ($key) = @_;
	return 0 unless defined $key && !ref $key;
	return 1 if length($key) == 32;
	return $key =~ /\ACK[23]:[A-Za-z0-9+\/=]+:[A-Za-z0-9+\/=]+:[A-Za-z0-9+\/=]+\z/ ? 1 : 0;
}

subtest 'suds_id is resolved server-side' => sub {
	my $c = FakeSession->new(suds_id => 'session-7');
	is($c->session('suds'), undef, 'the session carries no suds field');

	my (@asked, @keyed);
	local *subs::session_suds = sub {
		push @asked, $_[0];
		return 'resolved-suds';
	};
	local *subs::crest_key_read = sub {
		push @keyed, $_[0];
		return $_[0] eq 'resolved-suds' ? $KEY : undef;
	};
	local *subs::crest_key_ok = \&crest_key_ok_stub;

	is(Manager::jg_key($c), $KEY, 'jg_key returns the 32-byte house key');
	is_deeply(\@asked, [$c], 'session_suds was asked for this request');
	is_deeply(\@keyed, ['resolved-suds'], 'crest_key_read got the resolved suds');
};

subtest 'no suds means no key' => sub {
	my $c = FakeSession->new(suds_id => 'session-8');
	my @asked;
	local *subs::session_suds = sub {
		push @asked, $_[0];
		return undef;
	};
	local *subs::crest_key_read = sub {
		return defined $_[0] ? $KEY : undef;
	};
	local *subs::crest_key_ok = \&crest_key_ok_stub;

	is(Manager::jg_key($c), undef, 'jg_key is undef when session_suds yields undef');
	is_deeply(\@asked, [$c], 'session_suds was still asked for this request');
};

subtest 'a hybrid CK2/CK3 crest key is accepted' => sub {
	my $c = FakeSession->new(suds_id => 'session-9');
	local *subs::session_suds = sub { return 'resolved-suds' };
	local *subs::crest_key_read = sub { return $CK2 };
	local *subs::crest_key_ok = \&crest_key_ok_stub;

	is(Manager::jg_key($c), $CK2, 'jg_key accepts the hybrid CK2 blob the crest now mints');
};

done_testing();
