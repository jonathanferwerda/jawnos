# tests-for: lib/JawnOS/Domain/Target.pm lib/JawnOS/Domain/Render.pm lib/JawnOS/Domain/Pay2.pm lib/JawnOS/Controller/manager_misc2.pm
# covers:    The shared target selector: self, all, a device type word/plural/
#            phrase, and a machine name or signatorial; duplicate signatorials
#            deduped with an active copy preferred; exclusions; an unknown
#            name/type answering unknown_target instead of dying; target_label's
#            words; and target_fanout calling only the remote targets. Also the
#            three callers that use it: destination_relay's type fan-out and
#            named queue, volume_relay's local-vs-forward split (a relayed copy
#            never reads the roster), and the /manager/volume/set route passing
#            a type or name through instead of coercing it to self.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require JawnOS::Domain::Loader;
require 'JawnOS/Controller/manager_misc2.pm';

# Load the real definitions before shadowing any of them with a local stub.
subs::preload($_) for qw(
	target_resolve target_fanout target_label target_type_words
	target_device_applies target_filter_applies
	destination_relay volume_relay
	device_setter machine_hostname signatorial_designer
	remote_machine_lister remote_useragent_maker remote_relay_queue_push
);

# --- a stand-in peer agent ---------------------------------------------------
{
	package FakeUA;
	sub new {
		my ($class, %arg) = @_;
		return bless { posted => [], ok => exists $arg{'ok'} ? $arg{'ok'} : 1 }, $class;
	}
	sub connect_timeout    { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub insecure           { return $_[0] }
	sub post {
		my ($self, $url, $how, $form) = @_;
		push @{$self->{'posted'}}, { url => $url, form => { %{$form || {}} } };
		return FakeTx->new($self->{'ok'});
	}
}
{
	package FakeTx;
	sub new { return bless { ok => $_[1] }, $_[0] }
	sub result { return FakeRes->new($_[0]->{'ok'}) }
}
{
	package FakeRes;
	sub new { return bless { ok => $_[1] }, $_[0] }
	sub is_success { return $_[0]->{'ok'} ? 1 : 0 }
	sub code       { return $_[0]->{'ok'} ? 200 : 500 }
}

# --- the selector itself, with an injected roster and no database ------------
my @rows = (
	{ signatorial => 'lap', uuid => 'u-lap', hostname => 'Laptop', device => 'computer',
	  connection => 'active', ip => '10.0.0.1', manager => 'https://10.0.0.1:45545' },
	{ signatorial => 'tab', uuid => 'u-tab', hostname => 'Table', device => 'computer',
	  connection => 'active', ip => '10.0.0.2', manager => 'https://10.0.0.2:45545' },
	{ signatorial => 'wr', uuid => 'u-wr', hostname => 'Wrist', device => 'watch',
	  connection => 'active', ip => '10.0.0.3', manager => 'https://10.0.0.3:45545' },
	{ signatorial => 'srv', uuid => 'u-srv', hostname => 'Server', device => 'server',
	  connection => 'inactive', ip => '10.0.0.4', manager => 'https://10.0.0.4:45545' },
);
my %base = (
	rows => [ @rows ],
	me => 'me-sig',
	self_hostname => 'Desk',
	self_uuid => 'u-me',
	self_device => 'computer',
);

sub sigs { return [ map { ref $_ eq 'HASH' ? ( $_->{'signatorial'} // '' ) : () } @{ $_[0] || [] } ] }

# --- self --------------------------------------------------------------------
my $self = subs::target_resolve('self', %base);
is($self->{'ok'}, 1, 'self resolves');
is($self->{'scope'}, 'self', 'as the self scope');
is(scalar @{ $self->{'targets'} }, 1, 'to one machine');
is($self->{'targets'}[0]{'signatorial'}, 'me-sig', 'this machine');
is($self->{'targets'}[0]{'local'}, 1, 'marked local');

# --- all ---------------------------------------------------------------------
my $all = subs::target_resolve('all', %base);
is($all->{'ok'}, 1, 'all resolves');
is_deeply(sigs($all->{'targets'}), [ 'lap', 'tab', 'wr', 'me-sig' ],
	'every active peer plus this machine; the inactive server is left out');
is($all->{'targets'}[3]{'local'}, 1, 'this machine is the local target');
is(subs::target_resolve('everyone', %base)->{'scope'}, 'all', "'everyone' is the house");

# --- a device type, in each accepted form ------------------------------------
for my $word ( 'computer', 'computers', 'computer devices' ) {
	my $typed = subs::target_resolve($word, %base);
	is($typed->{'ok'}, 1, "$word resolves");
	is($typed->{'scope'}, 'type', "$word is a type target");
	is($typed->{'type'}, 'computer', "$word names the computer type");
	is_deeply(sigs($typed->{'targets'}), [ 'lap', 'tab', 'me-sig' ],
		"$word selects both computers and this machine, which is one");
}
my $mobile = subs::target_resolve('mobile', %base);
is($mobile->{'ok'}, 1, 'a valid type with no machine is not an error');
is(scalar @{ $mobile->{'targets'} }, 0, 'and selects nothing here');
is(subs::target_resolve('watch', %base)->{'targets'}[0]{'signatorial'}, 'wr',
	'a singular type word selects the watch');

# --- an individual machine ---------------------------------------------------
my $table = subs::target_resolve('the table', %base);
is($table->{'ok'}, 1, 'a machine name resolves');
is($table->{'scope'}, 'machine', 'as the machine scope');
is_deeply(sigs($table->{'targets'}), ['tab'], 'to the named row');
is($table->{'targets'}[0]{'local'}, 0, 'which is remote here');
is_deeply(sigs(subs::target_resolve('lap', %base)->{'targets'}), ['lap'], 'a bare name works');
is_deeply(sigs(subs::target_resolve('me-sig', %base)->{'targets'}), ['me-sig'],
	'a signatorial naming this machine resolves locally');
is(subs::target_resolve('me-sig', %base)->{'targets'}[0]{'local'}, 1, 'and is marked local');

# --- an unknown name or type -------------------------------------------------
my $missing = subs::target_resolve('the toaster', %base);
is($missing->{'ok'}, 0, 'an unknown name does not resolve');
is($missing->{'error'}, 'unknown_target', 'and says so');
is(scalar @{ $missing->{'targets'} }, 0, 'with no target');
ok(scalar @{ $missing->{'skipped'} }, 'and a skipped entry');
is($missing->{'skipped'}[0]{'name'}, 'the toaster', 'naming what was asked for');
my $bad_type = subs::target_resolve({ scope => 'type', type => 'toaster' }, %base);
is($bad_type->{'ok'}, 0, 'an unknown type does not resolve');
is($bad_type->{'error'}, 'unknown_target', 'and says so');

# --- duplicate signatorials --------------------------------------------------
my @dupes = (
	{ signatorial => 'lap', uuid => 'u-old', hostname => 'Laptop', device => 'computer',
	  connection => 'inactive', ip => '10.0.0.9', manager => 'https://10.0.0.9:45545' },
	@rows,
);
my %dup_base = %base;
$dup_base{'rows'} = [ @dupes ];
my $duped = subs::target_resolve('all', %dup_base);
my @lap = grep { $_->{'signatorial'} eq 'lap' } @{ $duped->{'targets'} };
is(scalar @lap, 1, 'a duplicate signatorial appears once');
is($lap[0]{'connection'}, 'active', 'and the active copy wins');
is(scalar( grep { $_->{'signatorial'} eq 'lap' } @{ subs::target_resolve('computers', %dup_base)->{'targets'} } ),
	1, 'the type selector dedupes too');

# --- exclude -----------------------------------------------------------------
my $without_lap = subs::target_resolve({ scope => 'all', exclude => ['lap'] }, %base);
ok(!scalar( grep { $_ eq 'lap' } @{ sigs($without_lap->{'targets'}) } ), 'an excluded machine is dropped');
ok(scalar( grep { ($_->{'reason'} // '') eq 'excluded' } @{ $without_lap->{'skipped'} } ),
	'and reported as skipped');
my $without_wr = subs::target_resolve('all', %base, exclude => ['wr']);
ok(!scalar( grep { $_ eq 'wr' } @{ sigs($without_wr->{'targets'}) } ), 'exclude is also read from the options');

# --- target_label ------------------------------------------------------------
is(subs::target_label('all'), 'the whole house', 'all reads as the whole house');
is(subs::target_label('self'), 'this machine', 'self reads as this machine');
is(subs::target_label('computers'), 'every computer', 'a type reads as every <type>');
is(subs::target_label('computer devices'), 'every computer', 'including the phrase form');
is(subs::target_label('the table'), 'the table', 'a name keeps its article');
is(subs::target_label({ scope => 'machine', name => 'table' }), 'the table', 'a structured name too');

# --- target_type_words -------------------------------------------------------
my $words = subs::target_type_words();
ok(ref $words eq 'HASH', 'target_type_words returns the vocabulary');
ok(scalar( grep { $_ eq 'computer' } @{ $words->{'types'} || [] } ), 'the types include computer');
is($words->{'words'}{'computers'}, 'computer', 'the plural maps to the type');
is($words->{'words'}{'computer devices'}, 'computer', 'the phrase maps to the type');
is($words->{'words'}{'watches'}, 'watch', 'an irregular plural maps to the type');

# --- target_fanout calls only the remote targets -----------------------------
my @called;
my $fan = subs::target_fanout('computers', sub { push @called, $_[0]{'signatorial'} }, %base);
is_deeply(\@called, [ 'lap', 'tab' ], 'only the remote computers are called');
ok(!scalar( grep { $_ eq 'me-sig' } @called ), 'this machine is left to the caller');
is($fan->{'sent'}, 2, 'two calls');
is($fan->{'expected'}, 2, 'two expected');
is($fan->{'ok'}, 1, 'and the fan-out succeeded');

my $broken = subs::target_fanout('computers', sub { die "boom\n" }, %base);
is($broken->{'ok'}, 0, 'a callback that dies fails the fan-out');
is($broken->{'sent'}, 0, 'with nothing counted sent');
is(scalar @{ $broken->{'results'} }, 2, 'but both attempts are reported');
like($broken->{'results'}[0]{'error'}, qr/boom/, 'with the callback error');

# --- volume_relay: a type, a name, an unknown, and a relayed copy ------------
{
	no warnings 'redefine';
	my @set;
	my @roster;
	my @lister_calls;
	my $get_level = 40;
	my $set_ok = 1;
	my $ua = FakeUA->new;
	local *subs::clock_system_volume_get = sub { return $get_level };
	local *subs::clock_system_volume_set = sub { push @set, $_[0]; return $set_ok };
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::machine_hostname = sub { return 'Desk' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::remote_machine_lister = sub {
		my $args = shift || {};
		push @lister_calls, { %{$args} };
		my @rows = @roster;
		@rows = grep { ( $_->{'connection'} || '' ) eq $args->{'connection'} } @rows if $args->{'connection'};
		@rows = grep { ( $_->{'signatorial'} || '' ) eq $args->{'signatorial'} } @rows if $args->{'signatorial'};
		return [ @rows ];
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://192.168.1.123:45545' };
	};
	local *subs::subprocessor = sub { my ($sub) = @_; $sub->() if $sub; return 1 };

	@roster = (
		{ signatorial => 'lap', hostname => 'Laptop', device => 'computer', connection => 'active',
		  ip => '192.168.1.123', manager => 'https://192.168.1.123:45545' },
		{ signatorial => 'wr', hostname => 'Wrist', device => 'watch', connection => 'active',
		  ip => '192.168.1.124', manager => 'https://192.168.1.124:45545' },
	);

	# A computer target applies here (this machine is a computer) and reaches only
	# the computer peer, not the watch.
	@set = ();
	@lister_calls = ();
	$ua = FakeUA->new;
	my $r = subs::volume_relay({ to => 'computers', data => { volume => 50 } }, {});
	is($r->{'ok'}, 1, 'a computer target is a success');
	is($r->{'local'}, 1, 'this machine is a computer and applies it');
	is_deeply(\@set, [50], 'the local sink moved');
	is_deeply($r->{'forwarded'}, ['lap'], 'only the computer peer was forwarded');
	is(scalar @{$ua->{'posted'}}, 1, 'one peer dialled');
	is($ua->{'posted'}[0]{'form'}{'target'}, 'computers', 'the forwarded copy keeps the type target');

	# A watch target does not apply here.
	@set = ();
	$ua = FakeUA->new;
	$r = subs::volume_relay({ to => 'watch', data => { volume => 30 } }, {});
	is($r->{'ok'}, 1, 'a watch target is handed over');
	ok(!$r->{'local'}, 'this computer does not apply it');
	is_deeply(\@set, [], 'nothing local moved');
	is_deeply($r->{'forwarded'}, ['wr'], 'the watch was forwarded');

	# A named machine.
	@set = ();
	$ua = FakeUA->new;
	$r = subs::volume_relay({ to => 'Laptop', data => { volume => 25 } }, {});
	is_deeply($r->{'forwarded'}, ['lap'], 'a machine name selects that peer');
	is_deeply(\@set, [], 'and does not move this machine');

	# An unknown target is reported, not guessed.
	@set = ();
	$ua = FakeUA->new;
	$r = subs::volume_relay({ to => 'the toaster', data => { volume => 20 } }, {});
	is($r->{'ok'}, 0, 'an unknown target fails');
	is($r->{'error'}, 'unknown_target', 'and says the target was unknown');
	ok(scalar @{ $r->{'skipped'} }, 'with a skipped entry');
	is_deeply(\@set, [], 'nothing local moved');
	is(scalar @{$ua->{'posted'}}, 0, 'and no peer was dialled');

	# A relayed copy is the end of the line: it applies locally when the target
	# matches its own device, and never reads the roster.
	@set = ();
	@lister_calls = ();
	$ua = FakeUA->new;
	$r = subs::volume_relay({ to => 'computers', data => { volume => 60 } }, { relayed => 1 });
	is($r->{'ok'}, 1, 'a relayed computer copy applies');
	is_deeply(\@set, [60], 'to the local sink');
	ok(!exists $r->{'forwarded'}, 'and does not fan out again');
	is(scalar @lister_calls, 0, 'a relayed copy never asks the roster');
}

# --- destination_relay: a type fan-out, every machine, and the named queue ---
{
	no warnings 'redefine';
	my @roster;
	my @queued;
	my $ua = FakeUA->new;
	local $subs::log = undef;
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::machine_hostname = sub { return 'Desk' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::remote_machine_lister = sub {
		my $args = shift || {};
		my @rows = @roster;
		@rows = grep { ( $_->{'connection'} || '' ) eq $args->{'connection'} } @rows if $args->{'connection'};
		@rows = grep { ( $_->{'signatorial'} || '' ) eq $args->{'signatorial'} } @rows if $args->{'signatorial'};
		return [ @rows ];
	};
	local *subs::remote_useragent_maker = sub {
		return { ua => $ua, manager => 'https://10.0.0.1:45545' };
	};
	local *subs::manager_file_maker = sub { return 'me-sig' };
	local *subs::rightNow = sub { return 1_766_000_000_000 };
	local *subs::remote_relay_queue_push = sub {
		push @queued, { %{ $_[0] || {} } };
		return 1;
	};

	@roster = (
		{ signatorial => 'lap', uuid => 'u-lap', hostname => 'Laptop', device => 'computer',
		  connection => 'active', ip => '10.0.0.1', manager => 'https://10.0.0.1:45545' },
		{ signatorial => 'wr', uuid => 'u-wr', hostname => 'Wrist', device => 'watch',
		  connection => 'active', ip => '10.0.0.2', manager => 'https://10.0.0.2:45545' },
	);

	$ua = FakeUA->new;
	my $typed = subs::destination_relay({ destination => 'computers', app => 'test', movement => 'command' });
	is($typed->{'ok'}, 1, 'a computer destination relays');
	is($typed->{'all'}, 0, 'a type is not the whole-house flag');
	is($typed->{'sent'}, 1, 'one computer peer took it');
	is($typed->{'expected'}, 1, 'and one was asked');
	is(scalar @{$ua->{'posted'}}, 1, 'only the computer peer was dialled');
	like($ua->{'posted'}[0]{'url'}, qr{/manager/reset}, 'through the peer reset route');

	$ua = FakeUA->new;
	my $house = subs::destination_relay({ destination => 'all', app => 'test', movement => 'command' });
	is($house->{'ok'}, 1, 'every machine relays');
	is($house->{'all'}, 1, 'and says it is a fan-out');
	is($house->{'sent'}, 2, 'both active peers took it');
	is($house->{'expected'}, 2, 'both were asked');

	$ua = FakeUA->new;
	my $named = subs::destination_relay({ destination => 'lap', app => 'test', movement => 'command' });
	is($named->{'ok'}, 1, 'a named machine relays');
	is($named->{'all'}, 0, 'and is not a fan-out');
	is($named->{'sent'}, 1, 'to the named peer');
	is($named->{'queued'}, 0, 'no queue when it landed');
	is($named->{'label'}, 'Laptop (10.0.0.1)', 'the label names it');

	# A named row with no address is queued, and the miss is reported.
	@roster = (
		{ signatorial => 'dead', uuid => 'u-dead', hostname => 'Dead', device => 'computer',
		  connection => 'inactive', manager => 'https://10.0.0.9:45545' },
	);
	@queued = ();
	$ua = FakeUA->new;
	my $miss = subs::destination_relay({ destination => 'dead', app => 'test', movement => 'command' });
	is($miss->{'sent'}, 0, 'a row with no address was not dialled');
	is($miss->{'queued'}, 1, 'the named miss was queued');
	is($miss->{'ok'}, 1, 'and counts as handed over');
	ok(scalar( grep { ( $_->{'reason'} || '' ) eq 'no_address' } @{ $miss->{'skipped'} || [] } ),
		'the missing address is in the skipped list');
}

# --- the route: a type and a name pass through, an unknown falls back to self -
sub call_volume {
	my (%params) = @_;
	my $app = Mojolicious->new(quiet => 1);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('POST');
	$tx->req->url->path('/manager/volume/set');
	$tx->req->headers->content_type('application/x-www-form-urlencoded');
	$tx->req->body(join('&', map { $_ . '=' . $params{$_} } sort keys %params));
	my $c = $app->build_controller($tx);
	Manager::action_45412($c);
	return $c->res->json;
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::volume_relay = sub {
		push @calls, { %{ $_[0] || {} } };
		return { ok => 1, volume => 40 };
	};
	my $res = call_volume(target => 'computers', volume => '40');
	is($res->{'ok'}, 1, 'a type target is accepted');
	is($calls[0]{'to'}, 'computers', 'and passes through unchanged');
	is($calls[0]{'data'}{'volume'}, '40', 'with the level');

	@calls = ();
	$res = call_volume(target => 'the table', delta => '%2B10');
	is($calls[0]{'to'}, 'the table', 'a machine name passes through');
	is($calls[0]{'data'}{'delta'}, '10', 'and the leading plus is still stripped');

	@calls = ();
	$res = call_volume(volume => '40');
	is($calls[0]{'to'}, 'all', 'no target still means the house');
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::volume_relay = sub {
		push @calls, { %{ $_[0] || {} } };
		return $_[0]{'to'} eq 'self' ? { ok => 1, volume => 40 } : { ok => 0, error => 'unknown_target' };
	};
	my $res = call_volume(target => 'the toaster', volume => '40');
	is(scalar @calls, 2, 'an unparseable target retries once');
	is($calls[0]{'to'}, 'the toaster', 'the named target is tried first');
	is($calls[1]{'to'}, 'self', 'then this machine');
	is($res->{'ok'}, 1, 'the self retry succeeds');
	is($res->{'fallback_target'}, 'the toaster', 'and the original target is reported');
}

# --- device applicability ----------------------------------------------------
ok(subs::target_device_applies('computer', [qw(computer server)]), 'a declared class applies');
ok(!subs::target_device_applies('microcontroller', [qw(computer server)]), 'another class does not');
ok(subs::target_device_applies('', [qw(computer)]), 'an unknown class is not a refusal');
ok(subs::target_device_applies('mobile', []), 'no declaration means no restriction');
ok(subs::target_device_applies('computer', ['all']), 'all covers every class');
ok(subs::target_device_applies('computers', [qw(computer)]), 'a plural is read as its singular');

my @mcu = (
	{ signatorial => 'pc', uuid => 'u-pc', hostname => 'PC', device => 'computer', connection => 'active' },
	{ signatorial => 'deck', uuid => 'u-deck', hostname => 'Deck', device => 'microcontroller', connection => 'active' },
);
my $filtered = subs::target_filter_applies('all', [qw(computer)], rows => [@mcu], me => 'me-sig', self_device => 'computer');
my @dev = map { $_->{'device'} } @{ $filtered->{'targets'} || [] };
ok(!grep({ $_ eq 'microcontroller' } @dev), 'a microcontroller target is dropped');
ok(grep({ $_ eq 'computer' } @dev), 'the computer target is kept');
is(scalar(grep { ($_->{'reason'} // '') eq 'not_applicable' } @{ $filtered->{'skipped'} || [] }), 1,
	'and the deck is named in skipped');

done_testing();
