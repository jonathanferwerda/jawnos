# tests-for: lib/JawnOS/Routes/manager_misc10.pm lib/JawnOS/Controller/manager_misc10.pm
# covers:    the Display app's remote control. Three routes: the machine picker
#            excludes this machine and leaks no roster secret; set_remote proves
#            the peer and maps an unreachable/non-JSON/403 answer to a clear
#            sentence; remote_setting authenticates the caller exactly like the
#            peer command route (pinned key + Trusted rung), refuses anything
#            outside the display allowlist, and on success writes both the
#            device row and the class row and clears the config cache. No live
#            network and no real database: the peer helpers are mocked.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);

require 'JawnOS/Controller/manager_misc10.pm';
require 'JawnOS/Routes/manager_misc10.pm';

# ---------------------------------------------------------------- fixtures
package DisplayTestResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
sub hashes { return $_[0]{'rows'} }
sub hash { return $_[0]{'rows'}[0] }

package DisplayFakeRes;
sub new { my ($class, $code, $body) = @_; return bless { code => $code, body => $body }, $class }
sub is_success { return ($_[0]{'code'} >= 200 && $_[0]{'code'} < 300) ? 1 : 0 }
sub code { return $_[0]{'code'} }
sub body { return $_[0]{'body'} }

package DisplayFakeUA;
sub new { my ($class, $code, $body) = @_; return bless { code => $code, body => $body, posts => [] }, $class }
sub inactivity_timeout { return $_[0] }
sub post {
	my ($self, $url, $kind, $form) = @_;
	push @{$self->{'posts'}}, { url => $url, kind => $kind, form => $form };
	return $self;
}
sub result { return DisplayFakeRes->new($_[0]{'code'}, $_[0]{'body'}) }
sub last_post { return $_[0]{'posts'}[-1] }

package DisplayTestController;
sub new {
	my ($class, %params) = @_;
	return bless { params => { %params }, json => undef, status => undef }, $class;
}
sub param {
	my ($self, $name, $value) = @_;
	if (@_ >= 3) { $self->{'params'}{$name} = $value; return $value }
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %arg) = @_;
	$self->{'json'} = $arg{'json'} if exists $arg{'json'};
	return $self;
}
sub rendered {
	my ($self, $code) = @_;
	if (@_ >= 2) { $self->{'status'} = $code; return $self }
	return $self->{'status'};
}
sub rendered_json { return $_[0]{'json'} }
sub rendered_status { return $_[0]{'status'} }
sub stash { return $_[0]{'stash'} }

package main;

# ---------------------------------------------------------------- the routes
{
	my %route = map { ($_->[1] . ' ' . $_->[2]) => $_->[3] }
		JawnOS::Routes::manager_misc10::routes();
	is($route{'get /manager/display/machines'}, 'action_73801', 'the machine picker is routed');
	is($route{'post /manager/display/set_remote'}, 'action_73802', 'set_remote is routed');
	is($route{'post /manager/display/remote_setting'}, 'action_73803', 'the peer writer is routed');
}

my $PEER_ROW = {
	uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table',
	pubkey => '-----BEGIN PUBLIC KEY-----abc', grant_scope => 'trusted',
	cookie => 'SECRET-COOKIE',
};

# ---------------------------------------------------------------- machines
{
	local *subs::signatorial_designer = sub { return 'sig-me' };
	local *subs::remote_machine_lister = sub {
		return [
			{ uuid => 'u-me', signatorial => 'sig-me', hostname => 'me' },
			{
				uuid => 'u-peer', signatorial => 'sig-peer', hostname => 'Laptop',
				fqdn => 'laptop.local', connection => 'active', privilege => 'peer',
				grant_scope => 'trusted', cookie => 'SECRET-COOKIE', pubkey => 'SECRET-PUBKEY',
			},
			{
				uuid => 'u-sleep', signatorial => 'sig-sleep', fqdn => 'sleepy.local',
				connection => 'inactive', privilege => 'peer', grant_scope => 'visitor',
			},
		];
	};

	my $c = DisplayTestController->new;
	Manager::action_73801($c);
	my $json = $c->rendered_json;
	is($json->{'ok'}, 1, 'the picker answers ok');
	my @m = @{ $json->{'machines'} || [] };
	is(scalar @m, 2, 'this machine is excluded from the list');

	my ($laptop) = grep { $_->{'uuid'} eq 'u-peer' } @m;
	ok($laptop, 'a linked peer is listed');
	is($laptop->{'name'}, 'Laptop', 'the name is the hostname');
	is($laptop->{'reachable'}, 1, 'an active peer is reachable');
	is($laptop->{'privilege'}, 'peer', 'the relationship is passed through');
	is($laptop->{'grant_scope'}, 'trusted', 'the grant rung is passed through');
	ok(!exists $laptop->{'cookie'} && !exists $laptop->{'pubkey'}, 'no cookie or key field is copied');
	unlike(encode_json($json), qr/SECRET/, 'no secret value leaks into the answer');

	my ($sleepy) = grep { $_->{'uuid'} eq 'u-sleep' } @m;
	is($sleepy->{'name'}, 'sleepy.local', 'the name falls back to the fqdn');
	is($sleepy->{'reachable'}, 0, 'an inactive peer is not reachable');
}

# ---------------------------------------------------------------- peer gate
# The gate has two halves; each refusal is its own case.
sub peer_with {
	my (%opt) = @_;
	my @writes;
	my @drops;
	local *subs::db_select = sub {
		my $row = $opt{'row'} ? { %{ $opt{'row'} } } : { %$PEER_ROW };
		return DisplayTestResult->new([ $row ]);
	};
	local *subs::peer_verify = sub { return $opt{'verify'} ? 1 : 0 };
	local *subs::peer_allows = sub { return $opt{'allows'} ? 1 : 0 };
	local *subs::signatorial_designer = sub { return 'sig-me' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::setting_setter = sub { push @writes, { %{ $_[0] } }; return { ok => 1 } };
	local *subs::cache_delete = sub { push @drops, { %{ $_[0] } } };
	my $c = DisplayTestController->new(
		signatorial => 'sig-table',
		setting => $opt{'setting'} // 'ui_zoom',
		value => $opt{'value'} // '100',
	);
	Manager::action_73803($c);
	return ($c, \@writes, \@drops);
}

{
	my $c = DisplayTestController->new(setting => 'ui_zoom', value => '100');
	Manager::action_73803($c);
	is($c->rendered_status, 403, 'no signatorial is refused before any lookup');
}

{
	my ($c, $writes) = peer_with(verify => 0, allows => 1);
	is($c->rendered_status, 403, 'an unproved key is refused');
	is(scalar @$writes, 0, 'and nothing is written');
}
{
	my ($c, $writes) = peer_with(verify => 1, allows => 0);
	is($c->rendered_status, 403, 'a lower rung than Trusted is refused');
	is(scalar @$writes, 0, 'and nothing is written');
}
{
	my %nopub = (%$PEER_ROW);
	delete $nopub{'pubkey'};
	my ($c, $writes) = peer_with(verify => 1, allows => 1, row => \%nopub);
	is($c->rendered_status, 403, 'a row with no pinned key is refused');
	is(scalar @$writes, 0, 'and nothing is written');
}

# ---------------------------------------------------------------- allowlist
my @BAD = (
	[ 'evil_setting',       'x' ],
	[ 'screensaver_style',  'video' ],
	[ 'screensaver_timeout', '3;4' ],
	[ 'screensaver_timeout', '1' x 25 ],
	[ 'ui_zoom',            '10' ],
	[ 'ui_zoom',            '500' ],
	[ 'ui_zoom',            'abc' ],
	[ 'wallpaper',          'video' ],
	[ 'wallpaper',          'landscape:../secret.png' ],
	[ 'wallpaper',          'landscape:' ],
	[ 'wallpaper',          'house:' ],
	[ 'wallpaper',          'house:../etc/passwd' ],
	[ 'wallpaper_opacity',  '2' ],
	[ 'wallpaper_opacity',  '-0.1' ],
	[ 'wallpaper_opacity',  'abc' ],
	[ 'wallpaper_timeout',  '10' ],
	[ 'wallpaper_timeout',  '999999' ],
	[ 'wallpaper_timeout',  'abc' ],
);
for my $case (@BAD) {
	my ($setting, $value) = @$case;
	my ($c, $writes, $drops) = peer_with(verify => 1, allows => 1, setting => $setting, value => $value);
	is($c->rendered_json->{'ok'}, 0, "$setting='$value' is refused");
	ok(length($c->rendered_json->{'error'} // ''), "$setting='$value' names why");
	is(scalar @$writes, 0, "$setting='$value' writes nothing");
	is(scalar @$drops, 0, "$setting='$value' clears no cache");
}

my @GOOD = (
	[ 'screensaver_style',  'cartoon',              'cartoon' ],
	[ 'screensaver_style',  'art',                  'art' ],
	[ 'screensaver_style',  'slideshow',            'slideshow' ],
	[ 'screensaver_timeout', '3',                   '3' ],
	[ 'screensaver_timeout', '30s',                 '30s' ],
	[ 'screensaver_timeout', '3m',                  '3m' ],
	[ 'screensaver_timeout', '2 min',               '2 min' ],
	[ 'screensaver_timeout', '0:30',                '0:30' ],
	[ 'screensaver_timeout', '1.5',                 '1.5' ],
	[ 'ui_zoom',            '20',                   20 ],
	[ 'ui_zoom',            '200',                  200 ],
	[ 'wallpaper',          'plain',                'plain' ],
	[ 'wallpaper',          'theme',                'theme' ],
	[ 'wallpaper',          'shuffle',              'shuffle' ],
	[ 'wallpaper',          'landscape:beach.jpg',  'landscape:beach.jpg' ],
	[ 'wallpaper',          'landscape:blue sky.png', 'landscape:blue sky.png' ],
	[ 'wallpaper',          'house:abc-123',        'house:abc-123' ],
	[ 'wallpaper_opacity',  '0',                    0 ],
	[ 'wallpaper_opacity',  '1',                    1 ],
	[ 'wallpaper_opacity',  '0.5',                  0.5 ],
	[ 'wallpaper_timeout',  '300',                  300 ],
	[ 'wallpaper_timeout',  '86400',                86400 ],
);
for my $case (@GOOD) {
	my ($setting, $value, $want) = @$case;
	my ($c, $writes, $drops) = peer_with(verify => 1, allows => 1, setting => $setting, value => $value);
	is($c->rendered_json->{'ok'}, 1, "$setting='$value' is accepted");
	is($c->rendered_json->{'value'}, $want, "$setting='$value' stores the cleaned value");
	is($c->rendered_json->{'note'}, 'applies on the next load', 'the answer says when it applies');
	is(scalar @$writes, 2, "$setting='$value' writes both rows");
	is($writes->[0]{'app'}, 'misc', 'the first write is the misc setting');
	is($writes->[0]{'setting'}, $setting, 'with the requested name');
	is($writes->[0]{'value'}, $want, 'and the cleaned value');
	is($writes->[0]{'device'}, 'sig-me', 'on this machine\'s own row');
	is($writes->[1]{'device'}, 'computer', 'and on its class row');
	is_deeply($drops->[0], { app => '__president', context => 'config' }, 'the config cache is dropped once');
}

# ---------------------------------------------------------------- set_remote
sub remote_with {
	my (%opt) = @_;
	local *subs::signatorial_designer = sub { return 'sig-me' };
	local *subs::rightNow = sub { return 1234567890 };
	local *subs::db_select = sub {
		my ($table, $columns, $where) = @_;
		my $row = $opt{'signatorial_row'};
		return DisplayTestResult->new([]) unless $row;
		if ($where && ref $where eq 'HASH') {
			foreach my $key (keys %$where) {
				return DisplayTestResult->new([])
					if (($where->{$key} // '') ne ($row->{$key} // ''));
			}
		}
		return DisplayTestResult->new([ { %$row } ]);
	};
	local *subs::remote_machine_lister = sub {
		my ($data) = @_;
		return $opt{'list'} // [] if !defined $data || ref $data ne 'HASH';
		my $row = $opt{'peer'};
		return undef unless $row;
		return $row if ($data->{'uuid'} // '') eq ($row->{'uuid'} // '');
		return $row if ($data->{'signatorial'} // '') eq ($row->{'signatorial'} // '');
		return undef;
	};
	local *Manager::remote_useragent_maker = sub {
		my ($data) = @_;
		my $rm = $data->{'rm'} || {};
		$rm->{'ua'} = $opt{'ua'} if $opt{'ua'};
		delete $rm->{'ua'} if $opt{'no_ua'};
		return $rm;
	};
	my $c = DisplayTestController->new(
		machine => $opt{'machine'} // 'u-table',
		setting => $opt{'setting'} // 'ui_zoom',
		value => $opt{'value'} // '100',
	);
	Manager::action_73802($c);
	return $c;
}

{
	my $c = remote_with(machine => '');
	is($c->rendered_json->{'ok'}, 0, 'an empty machine is refused');
	is($c->rendered_json->{'error'}, 'no machine selected', 'with a clear sentence');
}
{
	my $c = remote_with(machine => 'u-table', setting => 'evil_setting', value => 'x');
	is($c->rendered_json->{'ok'}, 0, 'an unknown setting is refused before it is sent');
	like($c->rendered_json->{'error'} // '', qr/unsupported display setting/, 'and names the allowlist refusal');
}
{
	my $c = remote_with(machine => 'u-table', peer => undef);
	is($c->rendered_json->{'ok'}, 0, 'an unknown machine is refused');
	is($c->rendered_json->{'error'}, 'no such machine', 'with a clear sentence');
}
{
	my $c = remote_with(machine => 'u-table', no_ua => 1,
		peer => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table', manager => 'https://table:45545' });
	is($c->rendered_json->{'ok'}, 0, 'a peer with no agent is refused');
	is($c->rendered_json->{'error'}, 'that machine is not reachable', 'and is called unreachable');
}
{
	my $ua = DisplayFakeUA->new(403, 'Forbidden');
	my $c = remote_with(machine => 'u-table', ua => $ua,
		peer => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table', manager => 'https://table:45545' });
	is($c->rendered_json->{'ok'}, 0, 'a 403 answer is refused');
	like($c->rendered_json->{'error'} // '', qr/Trusted rung/, 'and names the missing Trusted rung');
}
{
	my $ua = DisplayFakeUA->new(500, 'boom');
	my $c = remote_with(machine => 'u-table', ua => $ua,
		peer => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table', manager => 'https://table:45545' });
	is($c->rendered_json->{'ok'}, 0, 'a server failure is refused');
	is($c->rendered_json->{'error'}, 'no reply from Table', 'and reads as no reply');
}
{
	my $ua = DisplayFakeUA->new(200, 'this is not json');
	my $c = remote_with(machine => 'u-table', ua => $ua,
		peer => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table', manager => 'https://table:45545' });
	is($c->rendered_json->{'ok'}, 0, 'a non-JSON answer is refused');
	like($c->rendered_json->{'error'} // '', qr/unexpected answer/, 'with a clear sentence');
}
{
	my $ua = DisplayFakeUA->new(200, encode_json({ ok => 1, setting => 'ui_zoom', value => 100, note => 'applies on the next load' }));
	my $c = remote_with(machine => 'sig-table', ua => $ua,
		peer => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table', manager => 'https://table:45545' });
	my $json = $c->rendered_json;
	is($json->{'ok'}, 1, 'a peer answer is passed through');
	is($json->{'machine'}, 'Table', 'and labels the machine');
	is($json->{'setting'}, 'ui_zoom', 'with the setting');
	is($json->{'value'}, 100, 'and the value');
	my $post = $ua->last_post;
	like($post->{'url'} // '', qr{/manager/display/remote_setting$}, 'the request reaches the peer writer');
	is($post->{'form'}{'signatorial'}, 'sig-me', 'it names this machine');
	is($post->{'form'}{'setting'}, 'ui_zoom', 'and carries the setting');
	is($post->{'form'}{'value'}, 100, 'and the cleaned value');
	ok(defined $post->{'form'}{'timestamp'}, 'and a timestamp');
}
{
	# A signatorial resolves through the roster row when the lister misses it.
	my $ua = DisplayFakeUA->new(200, encode_json({ ok => 1, setting => 'ui_zoom', value => 100 }));
	my $c = remote_with(machine => 'sig-table', ua => $ua,
		peer => undef,
		signatorial_row => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table',
			manager => 'https://table:45545', pubkey => 'x' });
	is($c->rendered_json->{'ok'}, 1, 'a signatorial falls back to the roster row');
	is($c->rendered_json->{'machine'}, 'Table', 'and still labels the machine');
}

{
	# A hostname resolves through the roster row when the lister misses it and
	# the dropdown carried the row's display name instead of its ids.
	my $ua = DisplayFakeUA->new(200, encode_json({ ok => 1, setting => 'ui_zoom', value => 100 }));
	my $c = remote_with(machine => 'Table', ua => $ua,
		peer => undef,
		signatorial_row => { uuid => 'u-table', signatorial => 'sig-table', hostname => 'Table',
			manager => 'https://table:45545', pubkey => 'x' });
	is($c->rendered_json->{'ok'}, 1, 'a hostname falls back to the roster row');
	is($c->rendered_json->{'machine'}, 'Table', 'and still labels the machine');
}
{
	my $ua = DisplayFakeUA->new(200, encode_json({ ok => 1, setting => 'ui_zoom', value => 100 }));
	my $c = remote_with(machine => 'table.local', ua => $ua,
		peer => undef,
		signatorial_row => { uuid => 'u-table', signatorial => 'sig-table', fqdn => 'table.local',
			manager => 'https://table:45545', pubkey => 'x' });
	is($c->rendered_json->{'ok'}, 1, 'an fqdn falls back to the roster row');
}

done_testing();
