# tests-for: lib/JawnOS/Manager/Part08.pm lib/JawnOS/Manager/Part09.pm lib/JawnOS/Domain/Remote.pm
# covers:    the v3 row-stream pull walks every route the peer advertises instead
#            of dialling one stored manager. A dead tailnet literal is followed by
#            the peer's answering LAN literal, the answering route is remembered,
#            and the sync job's note names the route the rows actually came over.
#            A gate/denial page or a non-2xx is a dead route, not an answer. When
#            every route fails the pull fails with a note naming the reason rather
#            than staying "running". The first route answering costs one attempt.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Manager/Part08.pm";
require "$FindBin::Bin/../lib/JawnOS/Manager/Part09.pm";
require "$FindBin::Bin/../lib/JawnOS/Domain/Remote.pm";

package FakeHeaders;
sub new { my ($class, $type) = @_; return bless { type => $type }, $class }
sub content_type { return $_[0]->{'type'} }

package FakeRes;
sub new { my ($class, %arg) = @_; return bless { %arg }, $class }
sub is_success { return $_[0]->{'success'} // 1 }
sub code { return $_[0]->{'code'} // 200 }
sub body { return $_[0]->{'body'} }
sub headers { return FakeHeaders->new($_[0]->{'content_type'}) }

package FakeTx;
sub new { my ($class, %arg) = @_; return bless { %arg }, $class }
sub result {
	my ($self) = @_;
	die "connect timed out\n" if $self->{'die'};
	die "SSL connect attempt failed error:0A000086:SSL routines::certificate verify failed at Part08.pm line 1182.\n" if $self->{'cert_fail'};
	return undef if $self->{'no_answer'};
	return FakeRes->new(%{ $self->{'res'} || {} });
}

# One get() per planned answer, in order, so a route walk's sequence is pinned.
package FakeUA;
sub new { my ($class, @plan) = @_; return bless { plan => \@plan, urls => [] }, $class }
sub connect_timeout { return $_[0] }
sub inactivity_timeout { return $_[0] }
sub request_timeout { return $_[0] }
sub get {
	my ($self, $url) = @_;
	push @{ $self->{'urls'} }, $url;
	my $answer = shift @{ $self->{'plan'} };
	return FakeTx->new(%{ $answer || { no_answer => 1 } });
}
sub insecure {
	my ($self, $value) = @_;
	$self->{'insecure'} = $value if defined $value;
	return $self;
}

package FakeSync;
sub done { my ($self, $state, $note) = @_; $self->{'state'} = $state; $self->{'note'} = $note }

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }
sub hash { return $_[0]->{'rows'}->[0] }

package main;

my $tailnet = 'https://100.64.0.9:45545';
my $lan     = 'https://192.168.1.108:45545';

# Run one route walk against a scripted agent. Returns the response, the route
# that answered, the failure, and what the walk remembered and noted.
sub run_fetch {
	my (%arg) = @_;
	my $ua = FakeUA->new(@{ $arg{'plan'} });
	my $remote = {
		ua        => $ua,
		manager   => $tailnet,
		uuid      => 'uuid-phone',
		sync_job  => 'job-1',
		sync_note_host => '100.64.0.9',
		%{ $arg{'remote'} || {} },
	};
	my (@remembered, @notes, @hop_calls);
	{
		no warnings 'redefine';
		local *subs::remote_relay_routes = sub { return @{ $arg{'routes'} || [ $tailnet, $lan ] } };
		local *subs::peer_hop_call = sub {
			my ($target, $req, $opts) = @_;
			push @hop_calls, { target => $target->{'signatorial'}, req => $req };
			my $h = $arg{'hop'};
			return ref $h eq 'ARRAY' ? @{$h} : (undef, '', '', 'no relay');
		};
		local *subs::remote_machine_lister = sub { return { signatorial => 'hub-sig', hostname => 'hub' } };
		local *subs::peer_manager_remember = sub { push @remembered, $_[1]; return 1 };
		local *subs::sync_job_update = sub {
			push @notes, $_[1]->{'note'} if ref $_[1] eq 'HASH' && defined $_[1]->{'note'};
			return 1;
		};
		local *subs::log_writer = sub { return $_[0] };
		my ($res, $route, $failure) = Manager::sync_peer_fetch($remote, '/manager/sync_rows?table=appointments');
		return {
			res => $res, route => $route, failure => $failure,
			urls => $ua->{'urls'}, remembered => \@remembered, notes => \@notes,
			hop_calls => \@hop_calls, remote => $remote, insecure => $ua->{'insecure'},
		};
	}
}

my $sealed = { res => { content_type => 'application/octet-stream', body => 'sealed' } };

# ------------------------------------------------ (a) tailnet dead, LAN answers
{
	my $got = run_fetch(plan => [ { die => 1 }, $sealed ]);
	is($got->{'route'}, $lan, 'a dead tailnet route falls through to the LAN literal');
	is_deeply($got->{'urls'},
		[ "$tailnet/manager/sync_rows?table=appointments", "$lan/manager/sync_rows?table=appointments" ],
		'exactly the two routes were tried, in route order');
	is_deeply($got->{'remembered'}, [ $lan ], 'the answering route is remembered');
	is_deeply($got->{'notes'}, [ 'pulling via 192.168.1.108' ],
		'the job note names the LAN host, not the dead tailnet');
	is($got->{'remote'}->{'manager'}, $lan, 'the in-memory manager moves to the route that answered');
	is($got->{'failure'}, '', 'a route that answered is not a failure');
}

# ------------------------------ a certificate failure retries on the signed rail
{
	my $got = run_fetch(plan => [ { cert_fail => 1 }, $sealed ]);
	is($got->{'route'}, $tailnet, 'a route whose leaf fails the house CA still answers on the signed rail');
	is_deeply($got->{'urls'},
		[ "$tailnet/manager/sync_rows?table=appointments", "$tailnet/manager/sync_rows?table=appointments" ],
		'the same route is retried once, not skipped');
	is($got->{'failure'}, '', 'the signed retry is not a failure');
	ok($got->{'insecure'}, 'the agent falls back to the signed rail after the certificate failure');
}

# ------------------------------------- direct routes dead, a relay peer answers
{
	my $got = run_fetch(
		plan => [ { die => 1 }, { no_answer => 1 } ],
		hop => [ FakeRes->new(content_type => 'application/octet-stream', body => 'sealed'), 'hub-sig', 'https://hub:45545', '' ],
	);
	is($got->{'route'}, 'relay:hub-sig', 'a relay carry is named as the route');
	is_deeply($got->{'urls'},
		[ "$tailnet/manager/sync_rows?table=appointments", "$lan/manager/sync_rows?table=appointments" ],
		'every direct route was tried before the relay');
	is(scalar @{ $got->{'hop_calls'} }, 1, 'one hop call was made');
	is($got->{'hop_calls'}->[0]->{'req'}->{'path'}, '/manager/sync_rows?table=appointments',
		'and it forwards the sync path');
	is($got->{'remote'}->{'manager'}, $tailnet, 'the stored manager is left alone, not replaced by a relay url');
	is_deeply($got->{'remembered'}, [], 'and no relay url is remembered as the peer manager');
	is_deeply($got->{'notes'}, [ 'pulling via hub relay' ], 'the job note names the relay');
	is($got->{'failure'}, '', 'no failure when the relay answers');
}

# ------------------------------------------- (c) first route wins, one attempt
{
	my $got = run_fetch(plan => [ $sealed ]);
	is(scalar @{ $got->{'urls'} }, 1, 'a healthy stored route is the only one tried');
	is($got->{'route'}, $tailnet, 'the first route is named answered');
	is_deeply($got->{'remembered'}, [], 'a healthy stored route is not rewritten');
	is_deeply($got->{'notes'}, [], 'and its note is left as remote_upgrade wrote it');
	is($got->{'remote'}->{'manager'}, $tailnet, 'the manager is unchanged');
}

# ------------------------------------------------ (b) every route fails
{
	my $got = run_fetch(plan => [ { die => 1 }, { no_answer => 1 } ]);
	ok(!$got->{'res'}, 'no response when every route fails');
	is($got->{'route'}, '', 'no route is named as answered');
	like($got->{'failure'}, qr/the peer did not answer/, 'the failure names the reason');
	like($got->{'failure'}, qr/all 2 routes/, 'and says every route was tried');
	is_deeply($got->{'remembered'}, [], 'nothing is remembered when nothing answers');
	is_deeply($got->{'notes'}, [], 'the note is not rewritten');
}

# ------------------------------------- a gate page is a dead route, not an answer
{
	my $got = run_fetch(plan => [
		{ res => { content_type => 'text/html', body => "<!DOCTYPE html>\n<html><body>the gate</body></html>" } },
		$sealed,
	]);
	is($got->{'route'}, $lan, 'a login gate answered by 200 does not stop the walk');
	is_deeply($got->{'remembered'}, [ $lan ], 'the route that really answered is remembered');
	is_deeply($got->{'notes'}, [ 'pulling via 192.168.1.108' ], 'and the note names it');
}

# ------------------------------------------ a non-2xx is a dead route as well
{
	my $got = run_fetch(plan => [
		{ res => { success => 0, code => 502, content_type => 'text/plain', body => 'bad gateway' } },
		$sealed,
	]);
	is($got->{'route'}, $lan, 'a 502 does not stop the walk');
	is_deeply($got->{'remembered'}, [ $lan ], 'the answering route is remembered');
}

# ---------------------------------------- the failure reaches the batch caller
{
	my $ua = FakeUA->new({ die => 1 }, { no_answer => 1 });
	my $remote = { ua => $ua, manager => $tailnet, uuid => 'uuid-phone' };
	my ($batch, $why, $skip);
	{
		no warnings 'redefine';
		local *subs::remote_relay_routes = sub { return ($tailnet, $lan) };
		($batch, $why, $skip) = Manager::sync_rows_batch($remote, 'sig', 'secret', 'appointments', 0, '');
	}
	ok(!$batch, 'a batch with no reachable route returns no rows');
	like($why, qr/all 2 routes/, 'and the reason reaches the batch caller');
	ok(!$skip, 'a transport failure is not a schema-skew skip');
}

# ------------------------------- the pull fails the job with a reason, not "running"
{
	my $peer = 'e9ce731a06afcab8f8b4b502637a717d';
	my $me   = 'de3f1c63ba2b3cfe3910ad2742c5a556';
	my $ua   = FakeUA->new(({ die => 1 }) x 8);
	my $sync = bless {}, 'FakeSync';
	my $job  = 'job-pull';
	my $remote = {
		ua => $ua, manager => $tailnet, manager_verified => 1,
		signatorial => $peer, uuid => 'uuid-phone',
		deletions => '[]', data => { manager_colour => 'blue', device => 'mobile' },
	};
	my ($status, $note);
	{
		no warnings 'redefine';
		local $subs::sync_table_cache;
		$subs::sync_table_cache = undef;
		local *subs::sync_trace = sub { };
		local *subs::log_writer = sub { };
		local *subs::signatorial_designer = sub { $me };
		local *subs::rightNow = sub { 1 };
		local *subs::random_string_creator = sub { 'TRACE' };
		local *subs::session_suds = sub { 'suds' };
		local *subs::suds_grabber = sub { 'suds' };
		local *subs::decrypter = sub { 'secret' };
		local *subs::device_setter = sub { 'controller' };
		local *subs::db_query = sub { return FakeRows->new([]) };
		local *subs::db_select = sub {
			my ($table) = @_;
			return FakeRows->new([ { credential => 'cred' } ]) if $table eq 'security';
			return FakeRows->new([]);
		};
		local *subs::sync_table_list = sub { [ 'appointments' ] };
		local *subs::sync_carry_tables = sub { [] };
		local *subs::sync_seen_get = sub { {} };
		local *subs::sync_seen_set = sub { };
		local *subs::sync_bucket_band_for = sub { 7 };
		local *subs::sync_bucket_normalize = sub { $_[0] };
		local *subs::sync_table_buckets = sub { { band => 7, buckets => {} } };
		local *subs::sync_bucket_gaps = sub { [] };
		local *subs::sync_bucket_diff = sub { [] };
		local *subs::sync_job_step = sub { };
		local *subs::sync_resume_get = sub { undef };
		local *subs::sync_resume_clear = sub { };
		local *subs::sync_resume_put = sub { };
		local *subs::sync_backoff_active = sub { 0 };
		local *subs::sync_backoff_clear = sub { };
		local *subs::data_size = sub { '0 B' };
		local *subs::remote_relay_routes = sub { return ($tailnet, $lan) };
		local *subs::peer_manager_remember = sub { return 1 };
		local *subs::sync_job_update = sub { return 1 };
		local *Manager::update_database = sub { };
		local *Manager::misc_setting_list = sub { [] };
		local *Manager::merge_finish = sub { };
		local *Manager::merge_table_rows = sub { return (0, 0, undef) };

		my $params = {
			remote_signatorial => $peer,
			plan => { appointments => 0 },
			default_cut => 0,
			remote_digest => {},
			gimme => 0,
			database => 'sandbox.db',
		};
		$status = Manager::sync_rows_pull(bless({}, 'FakeC'), $params, $sync, $job, $remote, 'auuid');
		$note = $sync->{'note'};
	}
	is($status, 'failed', 'a pull whose every route fails reports failed');
	is($sync->{'state'}, 'failed', 'the sync job is failed, not left running');
	like($note, qr/^appointments: .*all 2 routes/,
		'the job note names the table and why every route failed');
}

done_testing();
