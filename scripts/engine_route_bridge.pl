#!/usr/bin/perl
# Dispatch typed route requests for the jawn-web route bridge.
#
# One JSON request line arrives on stdin:
#     {"name":"email.count","params":{"folder":"inbox"},"cookie":"..."}
# and one line is written back:
#     ok<TAB><route JSON>
#     error<TAB><single-line message>
#
#   perl scripts/engine_route_bridge.pl [--resolve]
#
# The route comes from the generated app-action registry (app/do -> method and
# path) and the server's own route table (JawnOS::Routes). --resolve answers
# with the resolved route metadata without running its handler, so tests and
# callers can check the bridge without a live Manager. Otherwise the handler
# runs through a synthetic Mojo transaction, the same way
# Manager::app_action_execute reaches an app route.
use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use JSON::PP ();

# Bridge output is arbitrary Unicode; layer encodes character strings on the way out.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

$SIG{'PIPE'} = 'IGNORE';

my %opt;
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg eq '--resolve') {
		$opt{'resolve'} = 1;
	} elsif ($arg =~ m{^--h(elp)?$}) {
		print "usage: perl scripts/engine_route_bridge.pl [--resolve]\n";
		exit 0;
	} else {
		die "engine_route_bridge: unknown argument: $arg\n";
	}
}

my $root = $ENV{'JAWNOS_ROOT'} || abs_path("$FindBin::Bin/..");
unshift @INC, "$root/lib" if -d "$root/lib";
chdir $root or die "engine_route_bridge: no jawnos tree at $root: $!\n";

require JawnOS::Domain::Loader;
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require './perl/gb/14_app_actions_registry.pl';
require JawnOS::Routes;

if (!$opt{'resolve'}) {
	# A bare script is not a Manager worker; Manager.pl returns the app object.
	$ENV{PURPOSE} = '';
	require './perl/Manager.pl';
	require Mojo::Transaction::HTTP;
	require Mojo::Util;
}

my $json = JSON::PP->new->canonical;    # encoder for characters printed to STDOUT
my $json_in = JSON::PP->new->utf8;       # decoder for raw byte input (stdin)

sub reply_ok {
	my ($data) = @_;
	print STDOUT "ok\t" . $json->encode($data) . "\n";
	STDOUT->flush();
}

sub reply_error {
	my ($message) = @_;
	$message = 'route bridge error' unless defined $message && length $message;
	$message =~ s/[\r\n\t]+/ /g;
	print STDOUT "error\t" . $message . "\n";
	STDOUT->flush();
}

sub resolve_request {
	my ($message) = @_;
	return (undef, 'request must be a JSON object')
		unless ref $message eq 'HASH';
	my $name = defined $message->{'name'} ? $message->{'name'} : '';
	return (undef, 'request needs a route name')
		unless !ref $name && length $name;
	my ($app, $do) = split /\./, $name, 2;
	return (undef, 'route names are app.do')
		unless defined $app && length $app && defined $do && length $do;
	my $entry = eval { &help::app_action_find($app, lc $do) };
	return (undef, "unknown route: $name") unless ref $entry eq 'HASH';
	my $given = ref $message->{'params'} eq 'HASH' ? $message->{'params'} : {};
	my %allowed = map { $_ => 1 } keys %{ ref $entry->{'params'} eq 'HASH' ? $entry->{'params'} : {} };
	my %vals;
	foreach my $key (sort keys %{$given}) {
		if (!$allowed{$key}) {
			my $known = join(', ', sort keys %allowed);
			return (undef, 'route ' . $name . ' does not take parameter "' . $key . '"'
				. (length $known ? ' (takes ' . $known . ')' : ' (takes no parameters)'));
		}
		my $value = $given->{$key};
		return (undef, 'route ' . $name . ' parameter "' . $key . '" must be text')
			if ref $value;
		$value = '' unless defined $value;
		$vals{$key} = "$value";
	}
	foreach my $required (sort keys %{ ref $entry->{'required'} eq 'HASH' ? $entry->{'required'} : {} }) {
		return (undef, 'route ' . $name . ' needs the "' . $required . '" parameter')
			unless length($vals{$required} // '');
	}
	my $route = eval { JawnOS::Routes->lookup($entry->{'method'}, $entry->{'route'}) };
	return (undef, 'route ' . $name . ' has no declared Manager route')
		unless ref $route eq 'HASH';
	return ({
		name => $name,
		app => $entry->{'app'},
		do => $entry->{'do'},
		kind => ($entry->{'kind'} // 'read'),
		method => lc($entry->{'method'} // 'get'),
		path => $entry->{'route'},
		action => $route->{'action'},
		params => \%vals,
		confirm => $entry->{'confirm'},
	}, undef);
}

sub dispatch_route {
	my ($resolved, $request) = @_;
	my $handler = 'main::Manager::' . $resolved->{'action'};
	return (undef, 'route ' . $resolved->{'name'} . ' has no handler')
		unless defined &{$handler};
	my $app_obj = eval { Manager::app() };
	return (undef, 'the Manager app is not ready') unless $app_obj;
	my $method = uc($resolved->{'method'} // 'get');
	my $tx = Mojo::Transaction::HTTP->new;
	my $req = $tx->req;
	$req->method($method);
	$req->url->path($resolved->{'path'});
	my $vals = $resolved->{'params'} || {};
	if ($method eq 'GET') {
		$req->url->query({ %$vals });
	} else {
		$req->headers->content_type('application/x-www-form-urlencoded');
		$req->body(join('&', map {
			Mojo::Util::url_escape($_) . '=' . Mojo::Util::url_escape($vals->{$_})
		} sort keys %$vals));
	}
	my $cookie = ref $request eq 'HASH' && defined $request->{'cookie'} ? $request->{'cookie'} : '';
	$req->headers->cookie($cookie) if !ref $cookie && length $cookie;
	my $sub_c = eval { $app_obj->build_controller($tx) };
	return (undef, 'could not build the route controller') unless $sub_c;
	my $code = do { no strict 'refs'; \&{$handler} };
	my $ran = eval { $code->($sub_c); 1 };
	if (!$ran) {
		my $err = $@;
		$err =~ s/[\r\n\t]+/ /g if defined $err;
		return (undef, 'route handler failed' . (defined $err && length $err ? ": $err" : ''));
	}
	my $response = $sub_c->res;
	my $type = $response->headers->content_type || '';
	return (undef, 'route did not answer with JSON')
		unless $type =~ m{json}i;
	my $data = eval { $response->json };
	return (undef, 'route answer could not be read')
		unless defined $data;
	return ($data, undef);
}

while (defined(my $line = <STDIN>)) {
	$line =~ s/[\r\n]+$//;
	next if $line =~ /^\s*$/;
	my $message = eval { $json_in->decode($line) };
	if ($@ || ref $message ne 'HASH') {
		reply_error('request must be a JSON object');
		next;
	}
	my ($resolved, $error) = resolve_request($message);
	if (!defined $resolved) {
		reply_error($error);
		next;
	}
	if ($opt{'resolve'}) {
		reply_ok($resolved);
		next;
	}
	my ($data, $dispatch_error) = dispatch_route($resolved, $message);
	if (defined $dispatch_error) {
		reply_error($dispatch_error);
		next;
	}
	reply_ok($data);
}

exit 0;
