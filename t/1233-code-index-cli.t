# tests-for: scripts/code_index.pl
# covers:    the CLI's option parsing. A bare `$root` where GetOptions expects a
#            scalar ref made every invocation die before the help block, so
#            --help exited non-zero and a live --build was blocked.

use strict;
use warnings;

use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/code_index.pl";
ok(-f $script, 'the CLI script exists') or BAIL_OUT('missing scripts/code_index.pl');

# --help exits before chdir/require JawnOS, so this is fast and needs no lib.
my $tmp    = tempdir(CLEANUP => 1);
my $output = '';
{
	local $/;
	open my $fh, '-|', $^X, $script, '--help', '--root', $tmp
		or BAIL_OUT("cannot run $script: $!");
	$output = <$fh>;
	close $fh;
}
is($?, 0, '--help --root exits 0 (a bare --root spec died before the help block)');
like($output // '', qr/usage:/i, 'and prints the usage line');

# --- the serve worker caches a repeated query for its TTL -------------------
{
	require IO::Socket::UNIX;
	require POSIX;
	my $repo = tempdir(CLEANUP => 1);
	make_path("$repo/scripts", "$repo/lib");
	copy($script, "$repo/scripts/code_index.pl") or die "copy code_index.pl: $!";
	chmod(0755, "$repo/scripts/code_index.pl");
	open(my $pm, '>', "$repo/lib/JawnOS.pm") or die $!;
	print $pm <<'PM';
package JawnOS;
sub new { return bless {}, shift }
package subs;
sub code_index_query {
	my ($q, $opt) = @_;
	if (my $log = $ENV{CIC_CALL_LOG}) {
		open my $fh, '>>', $log or die $!;
		print $fh $q, "\n";
		close $fh;
	}
	return { ok => 1, model => 'fake', query => $q, matches => [] };
}
1;
PM
	close $pm;
	my $sock = "$repo/ci.sock";
	my $log = "$repo/calls.log";
	local $ENV{CIC_CALL_LOG} = $log;
	my $pid = fork();
	if (!defined $pid) {
		fail('fork for the code_index serve worker');
	}
	elsif (!$pid) {
		exec($^X, "$repo/scripts/code_index.pl", '--serve', '--socket', $sock, '--root', $repo) or POSIX::_exit(127);
	}
	if (defined $pid && $pid) {
		my $deadline = time() + 20;
		while (time() < $deadline) {
			last if -S $sock;
			select(undef, undef, undef, 0.05);
		}
		ok(-S $sock, 'code_index --serve binds its socket');
		my $json = JSON::PP->new->utf8->canonical;
		my $ask = sub {
			my ($q) = @_;
			my $fh = IO::Socket::UNIX->new(Peer => $sock) or return {};
			binmode($fh, ':raw');
			print $fh $json->encode({ query => $q, limit => 3 }), "\n";
			my $line = <$fh>;
			close $fh;
			return eval { $json->decode($line // '') } || {};
		};
		my $r1 = $ask->('where is the thing');
		is($r1->{query}, 'where is the thing', 'the worker answers a query');
		my $r2 = $ask->('where is the thing');
		is($r2->{query}, 'where is the thing', 'a repeated query answers from the cache');
		my $asked = 0;
		if (open my $lfh, '<', $log) {
			$asked = () = grep { /\S/ } <$lfh>;
			close $lfh;
		}
		is($asked, 1, 'the repeated query embedded only once');
		my $r3 = $ask->('where is another thing');
		is($r3->{query}, 'where is another thing', 'a new query answers too');
		$asked = 0;
		if (open my $lfh, '<', $log) {
			$asked = () = grep { /\S/ } <$lfh>;
			close $lfh;
		}
		is($asked, 2, 'and is not served from another query entry');
		kill 'TERM', $pid;
		waitpid($pid, 0);
	}
}

done_testing();
