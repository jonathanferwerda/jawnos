# tests-for: lib/JawnOS/Platform/Toolchain.pm jawn perl/President.pl scripts/agent_write_mcp.pl scripts/run_tests.pl scripts/run_tests_fork.pl
# covers:    a service unit, a GUI launch or an SSH-launched editor starts an
#            agent with a minimal PATH; JawnOS::Platform::Toolchain puts the
#            dev toolchain (cargo, java, Android SDK/NDK, node, go, cmake,
#            ninja, ~/.local/bin and ~/perl5) on PATH and PERL5LIB for the
#            jawn master, the test runners and the MCP server's jawnos_run.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";

use Test::More;
use Cwd ();
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

use JawnOS::Platform::Toolchain qw(augment_env dev_toolchain_dirs);

my $root = "$FindBin::Bin/..";

sub touch_exe {
	my ($path) = @_;
	open(my $fh, '>', $path) or die "open $path: $!";
	close $fh;
	chmod 0755, $path or die "chmod $path: $!";
}

# A fake home with every dev toolchain directory the helper knows.
my $tmp = tempdir(CLEANUP => 1);
my $home = "$tmp/devhome"; # not .../home: a tempdir ending in '_' would look like a home path to the filter
my @dirs = (
	"$home/.local/bin",
	"$home/.local/opt/node/bin",
	"$home/.local/opt/jdk-21/bin",
	"$home/.cargo/bin",
	"$home/.local/opt/go/bin",
	"$home/.local/opt/cmake/bin",
	"$home/.local/opt/ninja/bin",
	"$home/android-sdk/cmdline-tools/latest/bin",
	"$home/android-sdk/platform-tools",
	"$home/android-sdk/build-tools/35.0.0",
	"$home/android-sdk/build-tools/36.0.0",
	"$home/android-sdk/ndk/29.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin",
	"$home/android-sdk/ndk/30.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin",
	"$home/.platformio/penv/bin",
	"$home/perl5/bin",
	"$home/perl5/lib/perl5",
	"$home/perl5/lib/perl5/5.40.1",
	"$home/perl5/lib/perl5/x86_64-linux-gnu-thread-multi",
);
make_path(@dirs);
touch_exe("$home/.local/opt/jdk-21/bin/java");
touch_exe("$home/.cargo/bin/cargo");

my %env = (HOME => $home, PATH => '/usr/bin:/bin', PERL5LIB => '/existing/perl');
my $ret = augment_env(\%env);
is($ret, \%env, 'augment_env edits the hash in place and returns it');

my @path = split /:/, $env{'PATH'};
my %pos;
for my $i (0 .. $#path) { $pos{$path[$i]} //= $i; }
for my $dir (
	"$home/.local/bin",
	"$home/.local/opt/node/bin",
	"$home/.local/opt/jdk-21/bin",
	"$home/.cargo/bin",
	"$home/.local/opt/go/bin",
	"$home/.local/opt/cmake/bin",
	"$home/.local/opt/ninja/bin",
	"$home/android-sdk/cmdline-tools/latest/bin",
	"$home/android-sdk/platform-tools",
	"$home/android-sdk/build-tools/36.0.0",
	"$home/android-sdk/ndk/30.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin",
	"$home/.platformio/penv/bin",
	"$home/perl5/bin",
) {
	ok(defined $pos{$dir}, "PATH has $dir");
}
ok(!exists $pos{"$home/android-sdk/build-tools/35.0.0"}, 'only the newest build-tools version is added');
ok(!exists $pos{"$home/android-sdk/ndk/29.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin"},
	'only the newest NDK is added');
cmp_ok($pos{"$home/.local/bin"}, '<', $pos{'/usr/bin'}, 'dev dirs come ahead of the existing PATH');
cmp_ok($pos{'/usr/bin'}, '<', $pos{'/bin'}, 'the existing PATH order is kept');
is(scalar(grep { $_ eq "$home/.cargo/bin" } @path), 1, 'no duplicate PATH entries');

is($env{'JAVA_HOME'}, "$home/.local/opt/jdk-21", 'JAVA_HOME comes from the dev JDK');
is($env{'ANDROID_SDK_ROOT'}, "$home/android-sdk", 'ANDROID_SDK_ROOT is seeded');
is($env{'ANDROID_HOME'}, "$home/android-sdk", 'ANDROID_HOME is seeded too');
is($env{'ANDROID_NDK_HOME'}, "$home/android-sdk/ndk/30.0.16248370", 'ANDROID_NDK_HOME is the newest NDK');
is($env{'ANDROID_NDK_ROOT'}, "$home/android-sdk/ndk/30.0.16248370", 'ANDROID_NDK_ROOT is the newest NDK');

my @perl5 = split /:/, $env{'PERL5LIB'};
is($perl5[0], "$home/perl5/lib/perl5", 'PERL5LIB starts with local::lib');
is($perl5[-1], '/existing/perl', 'an existing PERL5LIB entry is kept after it');
ok((grep { $_ eq "$home/perl5/lib/perl5/5.40.1" } @perl5), 'a version subdir is included');
ok((grep { $_ eq "$home/perl5/lib/perl5/x86_64-linux-gnu-thread-multi" } @perl5), 'an arch subdir is included');

# A caller's own valid values win and trailing slashes do not duplicate.
my %keep = (
	HOME => $home,
	PATH => "$home/.local/bin/:/opt/elsewhere",
	JAVA_HOME => "$tmp/other-jdk",
);
make_path("$tmp/other-jdk/bin");
touch_exe("$tmp/other-jdk/bin/java");
augment_env(\%keep);
is($keep{'JAVA_HOME'}, "$tmp/other-jdk", 'a valid JAVA_HOME is kept');
my @keep_path = split /:/, $keep{'PATH'};
is(scalar(grep { $_ eq "$home/.local/bin" } @keep_path), 1,
	'a trailing-slash duplicate is folded into one entry');
is($keep_path[-1], '/opt/elsewhere', 'the caller PATH tail is kept');

# No directory, no PATH entry.
my $bare = tempdir(CLEANUP => 1);
my @bare_dirs = dev_toolchain_dirs({ HOME => $bare, PATH => '/usr/bin' }, home => $bare);
ok(!(grep { $_ eq "$bare/.local/bin" } @bare_dirs), 'a missing dev directory is not added');
ok(!(grep { $_ eq "$bare/.cargo/bin" } @bare_dirs), 'nor a missing cargo directory');

# The entry points apply the helper.
for my $file ('jawn', 'perl/President.pl', 'scripts/run_tests.pl', 'scripts/run_tests_fork.pl', 'scripts/agent_write_mcp.pl') {
	open(my $fh, '<', "$root/$file") or die "open $file: $!";
	local $/;
	my $body = <$fh>;
	close $fh;
	like($body, qr/JawnOS::Platform::Toolchain::augment_env/, "$file applies the toolchain env");
}

# The MCP server's jawnos_run child gets the dev toolchain even when the
# server itself was started with a minimal PATH (an SSH-launched editor).
{
	my $repo = "$tmp/mcp-repo";
	make_path("$repo/scripts", "$repo/lib/JawnOS/Domain", "$repo/lib/JawnOS/Platform");
	copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
		or die "copy agent_write_mcp.pl: $!";
	copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
		or die "copy PrivacyFilter.pm: $!";
	copy("$root/lib/JawnOS/Platform/Toolchain.pm", "$repo/lib/JawnOS/Platform/Toolchain.pm")
		or die "copy Toolchain.pm: $!";
	chmod(0755, "$repo/scripts/agent_write_mcp.pl");

	my $mcp_env = {
		HOME => $home,
		PATH => '/usr/bin:/bin',
		JAWNOS_MCP_LOG_OFF => 1,
		XDG_STATE_HOME => "$tmp/state",
	};
	my $cmd = 'printf "%s|%s|%s|%s" "$(command -v cargo)" "$ANDROID_SDK_ROOT" "$JAVA_HOME" "$PERL5LIB"';
	my ($code, $msgs, $stderr) = run_mcp($repo, $mcp_env, [
		{ jsonrpc => '2.0', id => 1, method => 'initialize',
		  params => { protocolVersion => '2024-11-05', clientInfo => { name => 'Zed', version => '1' } } },
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
		  params => { name => 'jawnos_run', arguments => { command => $cmd } } },
	]);
	is($code, 0, 'MCP session exits 0') or diag("stderr: $stderr");
	my $text = $msgs->[1]{result}{content}[0]{text} // '';
	$text =~ s/^\s+|\s+$//g;
	like($text, qr/\Q$home\E\/\.cargo\/bin\/cargo/, 'jawnos_run finds cargo from the dev toolchain');
	like($text, qr/\Q$home\E\/android-sdk/, 'jawnos_run sees ANDROID_SDK_ROOT');
	like($text, qr/\Q$home\E\/\.local\/opt\/jdk-21/, 'jawnos_run sees JAVA_HOME');
	like($text, qr/\Q$home\E\/perl5\/lib\/perl5/, 'jawnos_run sees the local::lib PERL5LIB');
}

done_testing();

sub run_mcp {
	my ($repo, $env, $requests) = @_;
	my %saved;
	for my $k (qw(HOME PATH JAWNOS_AGENT OPENCODE OPENCODE_CLIENT COMMAND_CODE ZED_HOME ZED_TERM JAVA_HOME ANDROID_HOME ANDROID_SDK_ROOT ANDROID_NDK_HOME ANDROID_NDK_ROOT PERL5LIB)) {
		$saved{$k} = $ENV{$k} if exists $ENV{$k};
		delete $ENV{$k};
	}
	for my $k (keys %{$env}) { $ENV{$k} = $env->{$k} }
	my $old = Cwd::getcwd();
	chdir($repo) or die "chdir $repo: $!";
	my ($in, $out, $err) = (undef, gensym(), gensym());
	my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw'); binmode($out, ':raw'); binmode($err, ':raw');
	my @msgs;
	my $se = '';
	for my $req (@{$requests}) {
		my $line = JSON::PP->new->utf8->canonical->encode($req) . "\n";
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			last unless defined $n && $n > 0;
			$off += $n;
		}
		my $buf = '';
		my $sel = IO::Select->new($out, $err);
		while ($buf !~ /\n/) {
			my @ready = $sel->can_read(20);
			last unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next }
				$buf .= $chunk if fileno($fh) == fileno($out);
				$se .= $chunk if fileno($fh) == fileno($err);
			}
		}
		push @msgs, (eval { JSON::PP->new->utf8->decode($buf) } // {});
	}
	close $in;
	waitpid($pid, 0);
	my $code = $? >> 8;
	close $out; close $err;
	for my $k (keys %saved) { $ENV{$k} = $saved{$k} }
	for my $k (keys %{$env}) { delete $ENV{$k} unless exists $saved{$k} }
	return ($code, \@msgs, $se);
}
