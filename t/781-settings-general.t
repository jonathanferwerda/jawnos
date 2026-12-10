# tests-for: lib/JawnOS/Domain/Name.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm perl/help.pl perl/gb/11_voice_actions_system.pl perl/gb/app_actions.jawncode t/fixtures/jawncode-app-actions.json
# covers:    the general settings surface for every app and panel, not just
#           Misc. subs::setting_read_cascade (Domain/Name.pm) reads any app's
#           setting through the misc_setting cascade (signatorial, then
#           device class, then 'all') and says which row answered; an explicit
#           device narrows it. GET /manager/settings/read (action_1268)
#           exposes that as JSON, refuses credential-shaped settings, caps
#           long values, and answers unset as value null. Writes ride the
#           existing generic /manager/setting_setter route. The
#           configure/setting_read and configure/setting_write capabilities
#           (perl/gb/11_voice_actions_system.pl, emitted to app_actions) carry
#           the pair to the Guide and voice executors. help::inventory names
#           the settings a topic's own template files write, parsed from the
#           code at prompt time, so the roster of what a panel contains cannot
#           drift from the panel.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

require './perl/help.pl';
subs::preload($_) for qw(setting_read_cascade update_database);
require(root() . '/lib/JawnOS/Controller/manager_misc13.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'settings-general-test' });
subs::update_database({});

# ---- the cascade reader -------------------------------------------------------
{
	local *subs::signatorial_designer = sub { 'sigtest' };
	local *subs::device_setter = sub { 'computer' };
	my %rows = (
		sigtest => 'from-sig',
		computer => 'from-class',
		all => 'from-all',
	);
	my @asked;
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		push @asked, $p->{'device'};
		return $rows{ $p->{'device'} };
	};

	my $got = subs::setting_read_cascade({ app => 'music', setting => 'volume' });
	is($got->{'value'}, 'from-sig', 'the signatorial row wins the cascade');
	is($got->{'device'}, 'sigtest', 'and says which row answered');
	is_deeply(\@asked, ['sigtest'], '...without asking further rows');

	@asked = ();
	%rows = (computer => 'from-class', all => 'from-all');
	$got = subs::setting_read_cascade({ app => 'music', setting => 'volume' });
	is($got->{'value'}, 'from-class', 'the device class row answers next');
	is($got->{'device'}, 'computer', 'with its device named');
	is_deeply(\@asked, ['sigtest', 'computer'], 'signatorial was asked first');

	@asked = ();
	%rows = (all => 'from-all');
	$got = subs::setting_read_cascade({ app => 'misc', setting => 'language' });
	is($got->{'value'}, 'from-all', 'the house row answers last');
	is_deeply(\@asked, ['sigtest', 'computer', 'all'], 'the full cascade in order');

	@asked = ();
	%rows = ();
	is(subs::setting_read_cascade({ app => 'music', setting => 'volume' }), undef,
		'unset everywhere is undef, never a guess');

	@asked = ();
	%rows = (sigtest => 'from-sig', all => 'from-all');
	$got = subs::setting_read_cascade({ app => 'music', setting => 'volume', device => 'all' });
	is($got->{'value'}, 'from-all', 'an explicit device narrows the cascade');
	is_deeply(\@asked, ['all'], '...to that row only');
}

# ---- the read route -------------------------------------------------------------
{
	package SettingsReadTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub run_read_route {
	my ($params) = @_;
	my $c = SettingsReadTestController->new(param => $params);
	{
		local *subs::setting_read_cascade = sub {
			my ($opts) = @_;
			return { value => 'loud', device => 'all' }
				if ($opts->{'app'} // '') eq 'music' && ($opts->{'setting'} // '') eq 'volume';
			return undef;
		};
		Manager::action_1268($c);
	}
	return $c->{'rendered'} || {};
}

{
	my $out = run_read_route({ app => 'music', setting => 'volume' });
	is($out->{'ok'}, 1, 'the read route answers');
	is($out->{'value'}, 'loud', 'with the cascade value');
	is($out->{'device'}, 'all', 'and the row it came from');
}
{
	my $out = run_read_route({ app => 'music', setting => 'api_token' });
	is($out->{'ok'}, 0, 'a credential-shaped setting is refused');
	like($out->{'error'} // '', qr/credential/, '...as a credential, not a value');
}
{
	my $out = run_read_route({ setting => 'volume' });
	is($out->{'ok'}, 0, 'app is required');
}
{
	my $out = run_read_route({ app => 'music', setting => 'nosuchsetting' });
	is($out->{'ok'}, 1, 'an unset setting still answers');
	ok(!defined $out->{'value'}, 'with a null value, not a guess');
}

# ---- the inventory names a topic's settings from its own files -----------------
{
	my $inv = help::inventory('configure');
	like($inv, qr/settings \(from the code\):/, 'the inventory names panel settings');
	like($inv, qr/agenda_types/, '...including agenda_types from the Misc template');
}

# ---- the capabilities are in the fixture ---------------------------------------
{
	my $fixture_bytes = read_file(root() . '/t/fixtures/jawncode-app-actions.json');
	my $fixture = eval { JSON::PP->new->decode($fixture_bytes) };
	ok(ref $fixture eq 'HASH', 'the app-action fixture decodes') or diag("fixture error: $@");
	my @records = @{ ref $fixture eq 'HASH' ? ($fixture->{'app_actions'} || []) : [] };
	my ($read) = grep { ($_->{'name'} // '') eq 'configure_setting_read' } @records;
	ok($read, 'the fixture holds configure_setting_read');
	like($read->{'source'} // '', qr{/manager/settings/read}, '...over the cascade read route');
	my ($write_cap) = grep { ($_->{'name'} // '') eq 'configure_setting_write' } @records;
	ok($write_cap, 'the fixture holds configure_setting_write');
	like($write_cap->{'source'} // '', qr{/manager/setting_setter}, '...over the generic setter route');
}

done_testing();
