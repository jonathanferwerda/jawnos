#!/usr/bin/perl

# Build, inspect or query the Coding agent's code index.
#
#   perl scripts/code_index.pl --build [--repo DIR] [--if-due] [--model M]
#                               [--paths a,b] [--build-timeout N] [--connect-timeout N]
#   perl scripts/code_index.pl --report [--root DIR]
#   perl scripts/code_index.pl --query "where is the home spot chosen" [--limit N]
#                               [--paths a,b] [--root DIR]
#
# The index lives at run/code_index.db (machine-local SQLite) and covers the
# coding agent's surface by default. --build embeds only changed chunks, so a
# second run after one edit is cheap. --repo indexes another checkout (the
# landing coordinator hands it the train worktree). --if-due skips unless the
# tracked commit moved and the model still matches. --root runs the script's
# own code from another checkout while the script itself lives in a worktree.

use strict;
use warnings;
use utf8;

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

# CLI text is arbitrary Unicode; layer encodes character strings on the way out
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $root = "$FindBin::Bin/..";
my ($build, $report, $query, $model, $paths, $limit, $help, $repo, $if_due, $build_timeout, $connect_timeout, $serve, $socket);
GetOptions(
	'build'             => \$build,
	'report'            => \$report,
	'query=s'           => \$query,
	'model=s'           => \$model,
	'paths=s'           => \$paths,
	'limit=i'           => \$limit,
	'repo=s'            => \$repo,
	'if-due'            => \$if_due,
	'build-timeout=i'   => \$build_timeout,
	'connect-timeout=i' => \$connect_timeout,
	'serve'             => \$serve,
	'socket=s'          => \$socket,
	'root=s'            => \$root,
	'help|h'            => \$help,
) or exit 2;

if ($help || !($build || $report || $serve || (defined $query && length $query))) {
	print "usage: $0 --build [--repo DIR] [--if-due] [--model M] [--paths a,b]\n"
		. "       [--build-timeout N] [--connect-timeout N] | --report | --query TEXT [--limit N] [--paths a,b] [--root DIR]\n"
		. "       | --serve --socket PATH (persistent query worker on a unix socket)\n";
	exit 0;
}

chdir $root or die "code_index: cannot chdir to $root: $!\n";
unshift @INC, "$root/lib";
require JawnOS;
my $app = JawnOS->new;

my $json = JSON::PP->new->canonical;

# A persistent query worker: bind a unix socket and answer one JSON line per
# connection with code_index_query, so the MCP server pays the JawnOS boot once
# instead of once per semantic/focus call. It exits when its parent server is
# gone (checked between accepts) or on SIGTERM.
if ($serve) {
	my $sock_path = defined $socket ? "$socket" : '';
	if (!length $sock_path) {
		print STDERR "code_index: --serve needs --socket PATH\n";
		exit 2;
	}
	require IO::Socket::UNIX;
	require Socket;
	require IO::Select;
	unlink $sock_path if -e $sock_path;
	my $server = IO::Socket::UNIX->new(
		Type => Socket::SOCK_STREAM(), Local => $sock_path, Listen => 8,
	) or do {
		print STDERR "code_index: cannot listen on $sock_path: $!\n";
		exit 1;
	};
	my $parent = getppid();
	my $serve_json = JSON::PP->new->utf8->canonical;
	# A repeated query (same text, limit and paths) is answered from a short
	# TTL cache instead of re-embedding it on every call; a fresh index build
	# or edit is reflected once the entry ages out.
	my %query_cache;
	my $CACHE_TTL = 30;
	my $CACHE_MAX = 64;
	$| = 1;
	while (1) {
		last if getppid() != $parent;
		my $sel = IO::Select->new($server);
		my @ready = $sel->can_read(2);
		next unless @ready;
		my $client = $server->accept();
		next unless $client;
		binmode($client, ':raw');
		my ($csel, $buf, $deadline) = (IO::Select->new($client), '', time() + 30);
		while (index($buf, "\n") < 0 && time() < $deadline) {
			my @r = $csel->can_read(0.5);
			next unless @r;
			my $n = sysread($client, my $chunk, 65536);
			last unless defined $n && $n > 0;
			$buf .= $chunk;
		}
		my ($line) = $buf =~ /^([^\n]*)/;
		my $req = eval { $serve_json->decode($line // '') };
		my $r;
		if (ref $req eq 'HASH' && defined $req->{'query'} && length $req->{'query'}) {
			my %opt;
			$opt{'limit'} = int($req->{'limit'}) if defined $req->{'limit'} && "$req->{'limit'}" =~ /^\d+$/;
			if (ref $req->{'paths'} eq 'ARRAY') {
				my @filter = grep { defined $_ && !ref $_ && length $_ } @{ $req->{'paths'} };
				$opt{'paths'} = \@filter if @filter;
			}
			my $key = join("\0", "$req->{'query'}", ($opt{'limit'} // ''),
				(ref $opt{'paths'} eq 'ARRAY' ? join(",", @{ $opt{'paths'} }) : ''));
			my $now = time();
			my $hit = $query_cache{$key};
			if ($hit && !$hit->{'bad'} && $now - $hit->{'at'} <= $CACHE_TTL) {
				$r = $hit->{'r'};
			}
			else {
				$r = eval { subs::code_index_query("$req->{'query'}", \%opt) };
				$r = { ok => 0, error => ($@ || 'the code index query failed') } unless ref $r eq 'HASH';
				$query_cache{$key} = { at => $now, r => $r, bad => ($r->{'ok'} ? 0 : 1) };
				if (keys %query_cache > $CACHE_MAX) {
					my @old = sort { $query_cache{$a}{at} <=> $query_cache{$b}{at} } keys %query_cache;
					splice(@old, $CACHE_MAX / 2);
					delete $query_cache{$_} for @old;
				}
			}
		}
		else {
			$r = { ok => 0, error => 'bad request' };
		}
		print $client $serve_json->encode($r), "\n";
		close $client;
	}
	unlink $sock_path if -e $sock_path;
	exit 0;
}


if ($build) {
	my @list = (defined $paths && length $paths) ? split(/,/, $paths) : ();
	my %opt;
	$opt{'repo'} = $repo if defined $repo && length $repo;
	$opt{'model'} = $model if defined $model && length $model;
	$opt{'paths'} = \@list if @list;
	$opt{'request_timeout'} = $build_timeout if defined $build_timeout;
	$opt{'connect_timeout'} = $connect_timeout if defined $connect_timeout;
	# A landing asks for the delta only: the tick owns the non-blocking lock and
	# the tracked-commit tree, so a slow-loop build already running is left alone
	# and a model change never starts a full re-embed. With --repo at the landed
	# tip its tree is that checkout, so no second checkout is made.
	if ($if_due) {
		my $ok = subs::code_index_tick(\%opt);
		print $json->encode({ ok => $ok ? 1 : 0, ticked => 1 }), "\n";
		exit 0;
	}
	my $r = subs::code_index_build(\%opt);
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

if ($report) {
	my $r = subs::code_index_report();
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

my %qopt;
$qopt{'limit'} = $limit if defined $limit;
if (defined $paths && length $paths) {
	my @filter = grep { length } split(/,/, $paths);
	$qopt{'paths'} = \@filter if @filter;
}
my $r = subs::code_index_query($query, \%qopt);
print $json->encode($r), "\n";
exit($r->{'ok'} ? 0 : 1);
