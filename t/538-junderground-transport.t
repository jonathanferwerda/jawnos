# tests-for: perl/junderground.pl
# covers:    jg_call reaches the switch with build_tx/start, not the
#            Mojo::UserAgent->request shortcut: the Mojolicious the house ships
#            has no request method, so every signed call died inside the route
#            once the house had a crest. The transaction still carries the
#            signed headers and body. A connection with no response is the
#            switch not answering, not a crash. A hybrid crest key (CK2/CK3)
#            also signs the ML-DSA half (X-JG-Signature-MLDSA) beside the
#            Ed25519 one; a bare Ed25519 crest sends only that. A hybrid crest
#            whose ML-DSA half will not sign warns once per process and still
#            sends the Ed25519 signature.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use MIME::Base64 qw(encode_base64 decode_base64);
use File::Temp qw(tempdir);
use JawnOSTest;

# junderground.pl declares package Manager itself. Load it from the repo, not
# a sandbox - the file needs no config, database or network.
my $root = abs_path("$FindBin::Bin/..");
{
	package Manager;
	do "$root/perl/junderground.pl";
}
die $@ if $@;
is(defined &Manager::jg_call, 1, 'junderground.pl defines Manager::jg_call');

package FakeRes;

sub new {
	my ($class, %args) = @_;
	return bless { %args }, $class;
}

sub body { return $_[0]->{'body'} }
sub code { return $_[0]->{'code'} }

package FakeDone;

sub res { return $_[0]->{'res'} }

package FakeUA;

# plan is a FakeRes for a completed call, or undef for a connection that never
# produced one. No `request` method on purpose: the old client's only path.
sub new {
	my ($class, $plan) = @_;
	return bless { plan => $plan, calls => [] }, $class;
}

sub build_tx {
	my ($self, $method, $url, $headers, $body) = @_;
	push @{ $self->{'calls'} }, {
		method  => $method,
		url     => $url,
		headers => $headers,
		body    => $body,
	};
	return bless { method => $method }, 'FakeTx';
}

sub start {
	my ($self, $tx) = @_;
	return bless { res => $self->{'plan'} }, 'FakeDone';
}

package FakeTx;

package main;

require Crypt::PK::Ed25519;
my $ed = Crypt::PK::Ed25519->new->generate_key;
my $PRIV = $ed->export_key_raw('private');

sub with_switch {
	my ($ua, $code) = @_;
	no warnings 'redefine';
	no warnings 'once';
	local *Manager::jg_url     = sub { 'https://switch.test' };
	local *Manager::jg_key     = sub { $PRIV };
	local *Manager::jg_handle  = sub { 'test_house' };
	local *Manager::jg_ua      = sub { $ua };
	local *subs::crest_record_read = sub { { name => 'Test House', pubkey => 'pk' } };
	$code->($ua);
	return;
}

subtest 'a signed call goes out through build_tx/start' => sub {
	my $ua = FakeUA->new(FakeRes->new(code => 200, body => '{"ok":1,"grant":"g"}'));
	with_switch($ua, sub {
		ok(!$ua->can('request'), 'the fake has no request method, so the old call could not work');
		my $answer = eval { Manager::jg_call(undef, 'POST', '/v1/rooms', '{"name":"Room"}', 1) };
		is($@, '', 'jg_call does not die on a UserAgent without request');
		is($answer->{'http'}, 200, 'the switch answer is returned');
		is($answer->{'ok'},   1,   'the decoded body is kept');
		is(scalar @{ $ua->{'calls'} }, 1, 'exactly one transaction was built');

		my $call = $ua->{'calls'}[0];
		is($call->{'method'}, 'POST', 'the method is the one asked for');
		is($call->{'url'}, 'https://switch.test/v1/rooms', 'the path is joined to the switch url');
		is($call->{'body'}, '{"name":"Room"}', 'the body is the one asked for');
		is($call->{'headers'}{'x-jg-handle'}, 'test_house', 'the call is signed for the house');
		ok(length $call->{'headers'}{'x-jg-signature'}, 'the call carries a signature');
		is($call->{'headers'}{'content-type'}, 'application/json', 'the body is announced as JSON');
	});
};

subtest 'a GET still builds the same way' => sub {
	my $ua = FakeUA->new(FakeRes->new(code => 200, body => '{"ok":1}'));
	with_switch($ua, sub {
		my $answer = Manager::jg_call(undef, 'GET', '/v1/houses/test_house', '', 1);
		is($answer->{'http'}, 200, 'the read is answered');
		is($ua->{'calls'}[0]{'method'}, 'GET', 'the method is GET');
		is($ua->{'calls'}[0]{'body'}, '', 'the empty body is still passed');
	});
};

subtest 'no response is the switch not answering' => sub {
	my $ua = FakeUA->new(undef);
	with_switch($ua, sub {
		my $answer = eval { Manager::jg_call(undef, 'GET', '/', '', 1) };
		is($@, '', 'jg_call does not die when the connection produced no response');
		is(ref $answer, 'HASH', 'it still returns an answer hash');
		is($answer->{'error'}, 'the switch did not answer', 'the answer names the cause');
		is($answer->{'http'},  0, 'there is no http status');
	});
};

# Build a CK2 (Ed25519 + ML-DSA-65) crest key blob from a real openssl ML-DSA-65
# key, the form jawnos crest_key_generate mints.
sub hybrid_crest {
	# An ephemeral key dir under File::Temp's 0700 temporary directory instead of a
	# predictable /tmp/jg-mldsa-$$-rand name (Freja II, job 00001408).
	my $tmp = tempdir('jawnos-jg-mldsa-XXXXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $ok = system('openssl', 'genpkey', '-algorithm', 'ML-DSA-65', '-out', "$tmp/k.pem") == 0
		&& system('openssl', 'pkey', '-in', "$tmp/k.pem", '-pubout', '-outform', 'DER', '-out', "$tmp/k.der") == 0;
	my ($pem, $der) = ('', '');
	if ($ok) {
		local $/;
		if (open my $pf, '<', "$tmp/k.pem") { $pem = <$pf>; close $pf }
		if (open my $df, '<:raw', "$tmp/k.der") { $der = <$df>; close $df }
	}
	return undef unless length $pem && length $der;
	return 'CK2:' . encode_base64($PRIV, '') . ':' . encode_base64($pem, '') . ':' . encode_base64($der, '');
}

subtest 'a hybrid crest signs the ML-DSA half beside the Ed25519 one' => sub {
	my $CK = hybrid_crest();
	plan skip_all => 'openssl has no ML-DSA-65' unless $CK;

	my $ua = FakeUA->new(FakeRes->new(code => 200, body => '{"ok":1}'));
	with_switch($ua, sub {
		local *Manager::jg_key = sub { $CK };
		Manager::jg_call(undef, 'GET', '/v1/houses/test_house', '', 1);
		my $h = $ua->{'calls'}[0]{'headers'};
		ok(length $h->{'x-jg-signature'}, 'the call still carries the Ed25519 signature');
		ok(length $h->{'x-jg-signature-mldsa'}, 'and the ML-DSA half beside it');
		is(length decode_base64($h->{'x-jg-signature-mldsa'}), 3309, 'the ML-DSA-65 signature is 3309 bytes');
		is($h->{'x-jg-handle'}, 'test_house', 'and the call is still signed for the house');
	});

	my $ua2 = FakeUA->new(FakeRes->new(code => 200, body => '{"ok":1}'));
	with_switch($ua2, sub {
		Manager::jg_call(undef, 'GET', '/v1/houses/test_house', '', 1);
		my $h = $ua2->{'calls'}[0]{'headers'};
		ok(length $h->{'x-jg-signature'}, 'a bare Ed25519 crest still signs');
		ok(!exists $h->{'x-jg-signature-mldsa'}, 'and sends no ML-DSA half');
	});
};
subtest 'a failing ML-DSA half warns once and keeps the Ed25519 signature' => sub {
	my $CK = hybrid_crest();
	plan skip_all => 'openssl has no ML-DSA-65' unless $CK;
	my $ua = FakeUA->new(FakeRes->new(code => 200, body => '{"ok":1}'));
	my @warned;
	%Manager::jg_warned = ();
	subtest 'one warning per process' => sub {
		with_switch($ua, sub {
			no warnings 'redefine';
			local *Manager::jg_key = sub { $CK };
			local *subs::crest_mldsa_sign = sub { undef };
			local $SIG{'__WARN__'} = sub { push @warned, $_[0] };
			for my $call (1, 2) {
				Manager::jg_call(undef, 'GET', '/v1/houses/test_house', '', 1);
			}
		});
		is(scalar @warned, 1, 'the failed ML-DSA signing warns once per process');
		like($warned[0] // '', qr/crest_mldsa_sign failed/, 'and the warning names the real cause');
		my $h = $ua->{'calls'}[0]{'headers'};
		ok(length $h->{'x-jg-signature'}, 'the call still carries the Ed25519 signature');
		ok(!exists $h->{'x-jg-signature-mldsa'}, 'and sends no ML-DSA half');
		is(scalar @{ $ua->{'calls'} }, 2, 'both calls still reached the switch');
	};
};

done_testing();
