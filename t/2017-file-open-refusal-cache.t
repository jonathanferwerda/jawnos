# tests-for: lib/JawnOS/Manager/Part04.pm
# covers:    A /file_open refusal is not a picture. The 200 "no"/"none" the route
#            answers while a session is momentarily unreadable (or a private app
#            is locked) used to carry no cache header, so the phone's WebView kept
#            the blank icon for that same URL after the session (or the file) came
#            back. Every refusal now answers no-store; a success path keeps its own
#            cache header.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;

# --- the request/response pieces rock_and_roll touches ------------------------
{
	package FakeHeaders;
	sub new { return bless {}, shift }
	sub cache_control {
		my ($self, $value) = @_;
		$self->{'cache_control'} = $value if @_ > 1;
		return $self->{'cache_control'};
	}
	package FakeRes;
	sub new { return bless {}, shift }
	sub headers { return $_[0]->{'headers'} ||= FakeHeaders->new }
	sub code {
		my ($self, $value) = @_;
		$self->{'code'} = $value if @_ > 1;
		return $self->{'code'};
	}
	package FakeRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
	package FakeCtx;
	sub new {
		my ($class, %a) = @_;
		return bless {
			params  => $a{'params'} || {},
			session => $a{'session'} || {},
		}, $class;
	}
	sub param { return $_[0]->{'params'}{$_[1]} }
	sub session {
		my ($self, $name) = @_;
		return $self->{'session'}{$name};
	}
	sub res { return $_[0]->{'res'} ||= FakeRes->new }
	sub render {
		my ($self, @args) = @_;
		while (@args) {
			my ($name, $value) = splice @args, 0, 2;
			$self->{$name} = $value;
		}
	}
}

require "$FindBin::Bin/../lib/JawnOS/Manager/Part04.pm";

# The route's boundary: the stubs answer the few checks the refusal path makes.
sub Manager::app_peer_ok { return 0 }
sub Manager::folders_owning_app { return '' }
sub Manager::media_grant_open { return 0 }
sub subs::unformat_name { my $name = shift; return defined $name ? $name : '' }
sub subs::app_private_now { return 0 }
sub subs::private_reachable_now { return 1 }
sub subs::database_grabber { return (undef, undef, undef) }
sub subs::db_query { return FakeRows->new([ { status => '' } ]) }

my $params = { file => '/sdcard/DCIM/pee/pic.jpg.enc', app => 'pee', thumb => 'ya' };

# --- a lapsed session is refused, and the refusal is never cached -------------
{
	my $c = FakeCtx->new(params => $params, session => { authentication => 'revoked' });
	Manager::rock_and_roll($c);
	is($c->{'text'}, 'no', 'a lapsed session answers the route\'s "no"');
	is($c->{'res'}{'headers'}{'cache_control'}, 'no-store, max-age=0',
		'so the WebView does not keep the blank icon after the session returns');
}

# --- a private app's locked picture is refused the same way ------------------
{
	local *subs::app_private_now = sub { return 1 };
	local *Manager::media_grant_open = sub { return 0 };
	my $c = FakeCtx->new(params => $params, session => { authentication => 'approved', privilege => 'resident' });
	Manager::rock_and_roll($c);
	is($c->{'text'}, 'none', 'a locked private picture answers "none"');
	is($c->{'res'}{'headers'}{'cache_control'}, 'no-store, max-age=0',
		'and that refusal is not cached either');
}

# --- the route never grows a cacheable bare refusal again --------------------
{
	my $root = "$FindBin::Bin/..";
	open(my $fh, '<', "$root/lib/JawnOS/Manager/Part04.pm") or die $!;
	my $source = do { local $/; <$fh> };
	close $fh;
	like($source, qr/my \$refuse = sub \{/, 'the route defines one refusal helper');
	like($source, qr/\$refuse->\('no'\)/, 'the lapsed-session answer goes through it');
	unlike($source, qr/\$c->render\('text' => 'no'\)/, 'no bare, cacheable "no" render remains');
	like($source, qr/\$refuse->\('none'\)/, 'the private/relay refusals go through it too');
}

done_testing();
