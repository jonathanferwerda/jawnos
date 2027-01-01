#!/usr/bin/perl
# tests-for: lib/JawnOS/Controller/box_office_misc.pm templates/guest_layouts/box_office.html.ep
# covers:    The box-office ticket door skips the logo splash when the browser
#            already holds an approved session: a valid ticket with a held
#            session answers a direct redirect to /manager (or the ticket's
#            next path) instead of rendering the loading animation, while a
#            fresh sign-in still gets the splash and an invalid ticket still
#            lands on the denial page. The splash template is unchanged.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::HiRes qw(time);
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require(root() . '/lib/JawnOS/Controller/box_office_misc.pm');

{
	package LoginFastPathController;
	sub new {
		my ($class, %args) = @_;
		return bless {
			session => $args{'session'} || {},
			params => $args{'params'} || {},
			rendered => undef,
			redirect => undef,
		}, $class;
	}
	sub session {
		my $self = shift;
		if (@_ == 1) { return $self->{'session'}->{$_[0]} }
		my ($k, $v) = @_;
		$self->{'session'}->{$k} = $v;
		return $v;
	}
	sub param { my ($self, $k) = @_; return $self->{'params'}->{$k} }
	sub stash {
		my ($self, $k, $v) = @_;
		if (@_ == 2) { return $self->{'stash'}->{$k} }
		$self->{'stash'}->{$k} = $v;
		return $v;
	}
	sub render { my ($self, %args) = @_; $self->{'rendered'} = \%args; return 1 }
	sub redirect_to { my ($self, $url) = @_; $self->{'redirect'} = $url; return 1 }
	sub tx { return bless {}, 'LoginFastPathTx' }
	sub req { return bless {}, 'LoginFastPathReq' }
}

{
	package LoginFastPathURLBase;
	sub host { return 'test.local' }
	sub port { return 443 }

	package LoginFastPathURL;
	sub base { return bless {}, 'LoginFastPathURLBase' }

	package LoginFastPathReq;
	sub url { return bless {}, 'LoginFastPathURL' }

	package LoginFastPathTx;
	sub remote_address { return '127.0.0.1' }
	sub local_address { return '127.0.0.1' }

	package LoginFastPathRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

my $ticket;
my $decrypted;

local $ENV{PORT_AHOY} = 443;
local $Manager::config = { domain => 'test.local' };
local $Manager::device = '';
$gb::known_appts{'citizen'} = { icon => 'crown' };

my $ticket_json = encode_json({ p => 'pass' });

local *subs::database_grabber = sub { return ('DB', 'jawnos.db', 'SQL') };
local *subs::rightNow = sub { return 1700000000000 };
local *subs::public_origin_host = sub { return '' };
local *subs::local_domain = sub { return 'test.local' };
local *subs::db_query = sub { return LoginFastPathRows->new([ $ticket ]) };
local *subs::db_select = sub { return LoginFastPathRows->new([]) };
local *subs::note_decrypter = sub { return $decrypted };
local *subs::suds_grabber = sub { return 'SUDS' };
local *subs::suds_current = sub { return 1 };
local *subs::format_name = sub { return 'Citizen' };
local *subs::setting_grabber = sub { return undef };
local *subs::ago_calc = sub { return 1 };
local *subs::vault_seed = sub { return 1 };
local *subs::suds_id = sub { return 'sid' };
local *subs::person_for_ticket = sub { return { uuid => 'person-1' } };
local *subs::icon_drawn = sub { return '/x.png' };
local *Manager::update_database = sub { return 1 };
local *Manager::ws_url_for = sub { return '/mail/ws' };
local *Manager::manager_file_maker = sub { return 'manager-file' };
local *Manager::window_share_next_ok = sub { my $p = shift; return ($p =~ m{^/manager/}) ? 1 : 0 };
local *Manager::notification_sender = sub { return 1 };
my @db_updates;
local *subs::db_update = sub { my ($table, $row, $where) = @_; push @db_updates, { table => $table, row => $row, where => $where }; return 1 };

sub fresh_ticket {
	return {
		uuid => 'uuid-1',
		verification => 'sealed',
		password => 'pass',
		privilege => 'citizen',
		status => 'active',
		name => 'desktop',
		warranty => 1,
		project => 'app-ticket',
		debriefer => '',
		access_log => '[]',
		suds => '',
		app => '',
	};
}

sub run_action {
	my (%opts) = @_;
	$ticket = $opts{'ticket'} || fresh_ticket();
	$decrypted = defined $opts{'decrypted'} ? $opts{'decrypted'} : $ticket_json;
	my $c = LoginFastPathController->new(
		session => $opts{'session'} || {},
		params => { s => 'secret', %{ $opts{'params'} || {} } },
	);
	$c->{'stash'}->{'uuid'} = $opts{'uuid'} // 'uuid-1';
	Manager::action_14382($c);
	return $c;
}

# ---- an already-holding browser goes straight to the desk -------------------
{
	my $c = run_action(session => { authentication => 'approved' });
	is($c->{'redirect'}, 'https://test.local:443/manager',
		'a held session redirects straight to /manager');
	is($c->{'rendered'}, undef,
		'and no splash is rendered (no loading animation)');
}

# ---- the ticket's next path is kept on the fast path ------------------------
{
	my $c = run_action(
		session => { authentication => 'approved' },
		params => { next => '/manager/window_share' },
	);
	is($c->{'redirect'}, 'https://test.local:443/manager/window_share',
		'a held session lands on the ticket next path');
	is($c->{'rendered'}, undef, 'still without the splash');
}

# ---- the fast path still records the visit in the access log --------------
{
	@db_updates = ();
	my $c = run_action(session => { authentication => 'approved' });
	ok($c->{'redirect'}, 'redirected');
	is(scalar @db_updates, 1, 'the held-session redirect still writes the ticket row');
	is($db_updates[0]->{'table'}, 'tickets', 'and it is the tickets table');
	my $logged = decode_json($db_updates[0]->{'row'}->{'access_log'});
	is($logged->[0]->{'status'}, 'approved', 'an approved access_log entry is recorded');
	is($db_updates[0]->{'row'}->{'server_time'}, 1700000000000, 'server_time is refreshed');
}

# ---- a fresh sign-in keeps the splash animation -----------------------------
{
	my $c = run_action(session => {});
	is($c->{'redirect'}, undef, 'a fresh sign-in is not redirected before the splash');
	is($c->{'rendered'}->{'template'}, 'guest_layouts/box_office',
		'a fresh sign-in gets the box-office splash');
	is($c->{'rendered'}->{'redirector'}, 'https://test.local:443/manager',
		'and the splash still points at /manager');
	like($c->{'rendered'}->{'js'}, qr/redirector/,
		'the splash carries its redirector for the client timer');
}

# ---- an invalid ticket still denies even with a held session ----------------
{
	my $bad = fresh_ticket();
	$bad->{'status'} = 'suspended';
	my $c = run_action(session => { authentication => 'approved' }, ticket => $bad);
	is($c->{'redirect'}, undef, 'a suspended ticket still gets no redirect');
	is($c->{'rendered'}->{'template'}, 'guest_layouts/denial',
		'and the denial page answers, not the desk');
}

# ---- the login view is still the animation for a new browser ----------------
{
	my $tpl = read_file(root() . '/templates/guest_layouts/box_office.html.ep');
	like($tpl, qr/\@keyframes jawn_in/, 'the splash animation is still in the template');
	like($tpl, qr/setTimeout\([^\n]*350\)/, 'and the 350 ms redirect timer is still there');
}

# ---- landing time -----------------------------------------------------------
{
	my $loops = 500;
	my $start = time();
	for my $i (1 .. $loops) {
		my $c = run_action(session => { authentication => 'approved' });
		die "not redirected at call $i (rendered: " . ($c->{'rendered'}->{'template'} // 'none') . ")" unless $c->{'redirect'};
	}
	my $ms = (time() - $start) * 1000 / $loops;
	diag(sprintf('fast-path redirect action averages %.3f ms per call over %d calls', $ms, $loops));
	cmp_ok($ms, '<', 1000, 'the held-session landing is far under the one second target');
}

done_testing();
