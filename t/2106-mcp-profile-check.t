#!/usr/bin/perl
# tests-for: scripts/mcp_profile_check.pl docs/agent-write-mcp.md
# covers:    the Zed profile MCP tool check - a stub MCP server pins the
#           diagnostics: a profile missing a tool from its tools map and its
#           mcp:jawnos-write permission entry is drift (exit 1, --json lists
#           both), a complete profile is clean (exit 0), a disabled tool and a
#           stale map entry are reported, enable_all_context_servers true
#           needs no map, --profile selects another profile, unreadable
#           settings are exit 2, --fix inserts the missing map and permission
#           entries in place after a backup while keeping comments and
#           re-checks clean, and --fix flips a disabled tool to true. The real
#           scripts/agent_write_mcp.pl is asked once for its tools/list: the
#           profile and permissions snippets in docs/agent-write-mcp.md must
#           name every advertised tool, and a profile enabling all of them
#           passes the check.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/mcp_profile_check.pl";
my $tmp = tempdir(CLEANUP => 1);

sub put_file {
	my ($path, $content) = @_;
	open my $fh, '>:raw', $path or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_file {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "open $path: $!";
	local $/;
	my $t = <$fh>;
	close $fh;
	return $t;
}

sub run_check {
	my (@args) = @_;
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, $script, @args);
	close $in;
	binmode $out, ':raw';
	binmode $err, ':raw';
	my ($fo, $fe) = (fileno($out), fileno($err));
	my $sel = IO::Select->new($out, $err);
	my %buf = ($fo => '', $fe => '');
	my $deadline = time() + 60;
	while ($sel->count && time() < $deadline) {
		for my $fh ($sel->can_read(1)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next }
			$buf{fileno($fh)} .= $chunk;
		}
	}
	kill 'KILL', $pid if $sel->count;
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	return ($code, $buf{$fo}, $buf{$fe});
}

sub decode_jsonc {
	my ($t) = @_;
	my $out = '';
	my $in_str = 0;
	my $esc = 0;
	my $i = 0;
	my $n = length $t;
	while ($i < $n) {
		my $c = substr($t, $i, 1);
		my $d = substr($t, $i, 2);
		if ($in_str) {
			$out .= $c;
			if ($esc) { $esc = 0 }
			elsif ($c eq '\\') { $esc = 1 }
			elsif ($c eq '"') { $in_str = 0 }
			$i++;
			next;
		}
		if ($d eq '//') {
			while ($i < $n && substr($t, $i, 1) ne "\n") { $out .= ' '; $i++ }
			next;
		}
		if ($d eq '/*') {
			$out .= '  ';
			$i += 2;
			while ($i < $n && substr($t, $i, 2) ne '*/') {
				my $cc = substr($t, $i, 1);
				$out .= $cc eq "\n" ? "\n" : ' ';
				$i++;
			}
			if ($i < $n) { $out .= '  '; $i += 2 }
			next;
		}
		$out .= $c;
		$in_str = 1 if $c eq '"';
		$i++;
	}
	return JSON::PP->new->utf8->decode($out);
}

# A stub MCP server with a fixed three-tool list, so the check logic is pinned
# without booting the real JawnOS server.
my $stub = "$tmp/stub_mcp.pl";
put_file($stub, <<'PERL');
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP ();
my $J = JSON::PP->new->utf8->canonical;
binmode STDIN, ':raw';
binmode STDOUT, ':raw';
$| = 1;
my @tools = qw(jawnos_read jawnos_write jawnos_privacy_scope);
my @rows;
for my $name (@tools) {
	push @rows, {
		name => $name,
		description => 'stub',
		inputSchema => { type => 'object', properties => {} },
	};
}
while (my $line = <STDIN>) {
	next unless $line =~ /\S/;
	my $req = eval { $J->decode($line) };
	next unless ref $req eq 'HASH' && defined $req->{id};
	my $method = $req->{method} // '';
	my $result;
	if ($method eq 'initialize') {
		$result = { protocolVersion => '2024-11-05', capabilities => { tools => {} },
			serverInfo => { name => 'stub', version => '1' } };
	}
	elsif ($method eq 'tools/list') {
		$result = { tools => \@rows };
	}
	else { next }
	print STDOUT $J->encode({ jsonrpc => '2.0', id => $req->{id}, result => $result }), "\n";
}
PERL

my $clean = <<'JSON';
// Zed settings
{
  "context_servers": {
    "jawnos-write": {
      "command": "perl",
      "args": ["/x/scripts/agent_write_mcp.pl"]
    }
  },
  "agent": {
    "profiles": {
      "jawnos-write": {
        "name": "JawnOS Write",
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": {
            "tools": {
              "jawnos_read": true,
              "jawnos_write": true,
              "jawnos_privacy_scope": true
            }
          }
        }
      }
    },
    "default_profile": "jawnos-write",
    "tool_permissions": {
      "tools": {
        "mcp:jawnos-write:jawnos_read": { "default": "allow" },
        "mcp:jawnos-write:jawnos_write": { "default": "allow" },
        "mcp:jawnos-write:jawnos_privacy_scope": { "default": "allow" }
      }
    }
  }
}
JSON
put_file("$tmp/clean.json", $clean);

# Same profile as a device before the privacy-scope tool was added: the map
# and the permission block both lack it.
my $missing = $clean;
$missing =~ s/,\n\s*"jawnos_privacy_scope": true// or die "fixture tools edit failed";
$missing =~ s/,\n\s*"mcp:jawnos-write:jawnos_privacy_scope": \{ "default": "allow" \}// or die "fixture perm edit failed";
put_file("$tmp/missing.json", $missing);

my $disabled = <<'JSON';
{
  "agent": {
    "profiles": {
      "jawnos-write": {
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": {
            "tools": {
              "jawnos_read": true,
              "jawnos_write": false,
              "jawnos_privacy_scope": true,
              "old_tool": true
            }
          }
        }
      }
    },
    "default_profile": "jawnos-write",
    "tool_permissions": {
      "tools": {
        "mcp:jawnos-write:jawnos_read": { "default": "allow" },
        "mcp:jawnos-write:jawnos_write": { "default": "allow" },
        "mcp:jawnos-write:jawnos_privacy_scope": { "default": "allow" }
      }
    }
  }
}
JSON
put_file("$tmp/disabled.json", $disabled);

my $enable_all = <<'JSON';
{
  "agent": {
    "profiles": {
      "jawnos-write": {
        "enable_all_context_servers": true
      }
    },
    "default_profile": "jawnos-write"
  }
}
JSON
put_file("$tmp/enable-all.json", $enable_all);

my $two_profiles = <<'JSON';
{
  "agent": {
    "profiles": {
      "jawnos-write": {
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": { "tools": { "jawnos_read": true } }
        }
      },
      "other": {
        "enable_all_context_servers": false,
        "context_servers": {
          "jawnos-write": {
            "tools": {
              "jawnos_read": true,
              "jawnos_write": true,
              "jawnos_privacy_scope": true
            }
          }
        }
      }
    },
    "default_profile": "jawnos-write"
  }
}
JSON
put_file("$tmp/two-profiles.json", $two_profiles);

# 1. Clean profile.
my ($code, $so, $se) = run_check('--settings', "$tmp/clean.json", '--server', $stub);
is($code, 0, 'clean profile exits 0');
like($so, qr/OK - profile jawnos-write enables all 3 tools/, 'clean profile says OK');
is($se, '', 'clean profile writes no stderr');

# 2. Missing tool and permission entry.
($code, $so, $se) = run_check('--settings', "$tmp/missing.json", '--server', $stub);
is($code, 1, 'missing tool exits 1');
like($so, qr/missing from context_servers\.jawnos-write\.tools: jawnos_privacy_scope/,
	'reports the missing profile tool');
like($so, qr/missing from agent\.tool_permissions\.tools: mcp:jawnos-write:jawnos_privacy_scope/,
	'reports the missing permission entry');

($code, $so, $se) = run_check('--settings', "$tmp/missing.json", '--server', $stub, '--json');
is($code, 1, 'missing tool in --json exits 1');
my $j = eval { JSON::PP->new->utf8->decode($so) };
ok(ref $j eq 'HASH', '--json returns one JSON object')
	or diag("bad json: $so $@");
is($j->{ok}, JSON::PP::false(), 'json ok is false');
is_deeply($j->{missing}, ['jawnos_privacy_scope'], 'json names the missing tool');
is_deeply($j->{missing_permissions}, ['mcp:jawnos-write:jawnos_privacy_scope'],
	'json names the missing permission');
is_deeply($j->{tools}, [qw(jawnos_privacy_scope jawnos_read jawnos_write)],
	'json lists the server tools');

# 3. --fix inserts both entries in place, keeps the comment header, and re-checks clean.
copy("$tmp/missing.json", "$tmp/fix.json") or die "copy fix fixture: $!";
($code, $so, $se) = run_check('--settings', "$tmp/fix.json", '--server', $stub, '--fix');
is($code, 0, '--fix exits 0 when it repairs all drift');
like($so, qr/fixed added tools: jawnos_privacy_scope/, '--fix reports the tool insertion');
like($so, qr/added permissions: mcp:jawnos-write:jawnos_privacy_scope/,
	'--fix reports the permission insertion');
my @baks = glob("$tmp/fix.json.bak-mcp-profile-check-*");
is(scalar(@baks), 1, '--fix keeps one backup beside the settings file');
is(read_file($baks[0]), $missing, 'backup holds the original settings');
my $fixed_text = read_file("$tmp/fix.json");
like($fixed_text, qr/^\/\/ Zed settings/m, '--fix keeps the comment header');
my $decoded = eval { decode_jsonc($fixed_text) };
ok(ref $decoded eq 'HASH', 'fixed file is valid JSONC') or diag("bad fixed json: $@");
is($decoded->{agent}{profiles}{'jawnos-write'}{context_servers}{'jawnos-write'}{tools}{jawnos_privacy_scope},
	JSON::PP::true(), 'fixed file enables jawnos_privacy_scope in the profile map');
is_deeply($decoded->{agent}{tool_permissions}{tools}{'mcp:jawnos-write:jawnos_privacy_scope'},
	{ default => 'allow' }, 'fixed file adds the permissions entry');
($code, $so, $se) = run_check('--settings', "$tmp/fix.json", '--server', $stub);
is($code, 0, 'fixed file re-checks clean');

# 4. Disabled and stale entries; --fix flips disabled only.
($code, $so, $se) = run_check('--settings', "$tmp/disabled.json", '--server', $stub);
is($code, 1, 'disabled and stale entries exit 1');
like($so, qr/disabled in context_servers\.jawnos-write\.tools: jawnos_write/,
	'reports the disabled tool');
like($so, qr/stale \(not advertised by the server\): old_tool/, 'reports the stale tool');
copy("$tmp/disabled.json", "$tmp/disabled-fix.json") or die "copy disabled fixture: $!";
($code, $so, $se) = run_check('--settings', "$tmp/disabled-fix.json", '--server', $stub, '--fix');
is($code, 1, '--fix leaves stale drift so it still exits 1');
like($so, qr/fixed enabled jawnos_write/, '--fix reports the enabled tool');
my $dtext = read_file("$tmp/disabled-fix.json");
like($dtext, qr/"jawnos_write": true/, '--fix flips the disabled tool to true');
like($dtext, qr/"old_tool": true/, '--fix keeps the stale entry');
($code, $so, $se) = run_check('--settings', "$tmp/disabled-fix.json", '--server', $stub);
is($code, 1, 'stale entry still exits 1');
like($so, qr/stale \(not advertised by the server\): old_tool/, 'only stale remains');
unlike($so, qr/disabled in/, 'no disabled tool remains after fix');

# 5. enable_all_context_servers true skips the map check.
($code, $so, $se) = run_check('--settings', "$tmp/enable-all.json", '--server', $stub);
is($code, 0, 'enable_all_context_servers true is clean');
like($so, qr/enables all 3 tools/, 'still counts the server tools');

# 6. --profile selection and unreadable settings.
($code, $so, $se) = run_check('--settings', "$tmp/two-profiles.json", '--server', $stub);
is($code, 1, 'default profile with one tool is drift');
($code, $so, $se) = run_check('--settings', "$tmp/two-profiles.json", '--server', $stub, '--profile', 'other');
is($code, 0, '--profile other is clean');
($code, $so, $se) = run_check('--settings', "$tmp/two-profiles.json", '--server', $stub, '--profile', 'nope');
is($code, 2, 'unknown profile exits 2');
($code, $so, $se) = run_check('--settings', "$tmp/no-such-file.json", '--server', $stub);
is($code, 2, 'missing settings file exits 2');
like($se, qr/settings file not found/, 'names the missing settings file');
($code, $so, $se) = run_check('--settings', "$tmp/clean.json", '--server', "$tmp/no-such-server.pl");
is($code, 2, 'missing server script exits 2');

# 7. The real MCP server's tool list against the doc snippets and a full profile.
($code, $so, $se) = run_check('--settings', "$tmp/enable-all.json",
	'--server', "$root/scripts/agent_write_mcp.pl", '--json');
is($code, 0, 'real server check runs') or diag($se);
$j = eval { JSON::PP->new->utf8->decode($so) };
my $tools = ref $j eq 'HASH' && ref $j->{tools} eq 'ARRAY' ? $j->{tools} : [];
ok(scalar(@$tools) >= 10, 'real server advertises its tools')
	or diag('tools: ' . join(',', @$tools));
ok(scalar(grep { $_ eq 'jawnos_privacy_scope' } @$tools), 'real server advertises jawnos_privacy_scope');
my $doc = read_file("$root/docs/agent-write-mcp.md");
for my $t (@$tools) {
	like($doc, qr/"\Q$t\E":\s*true/, "docs/agent-write-mcp.md profile enables $t");
	like($doc, qr/"mcp:jawnos-write:\Q$t\E"/, "docs/agent-write-mcp.md permissions list $t");
}
my (%tool_map, %perm_map);
for my $t (@$tools) {
	$tool_map{$t} = JSON::PP::true();
	$perm_map{"mcp:jawnos-write:$t"} = { default => 'allow' };
}
my $full = JSON::PP->new->canonical->encode({
	agent => {
		profiles => {
			'jawnos-write' => {
				enable_all_context_servers => JSON::PP::false(),
				context_servers => {
					'jawnos-write' => { tools => \%tool_map },
				},
			},
		},
	},
	tool_permissions => { tools => \%perm_map },
});
put_file("$tmp/full-real.json", $full);
($code, $so, $se) = run_check('--settings', "$tmp/full-real.json",
	'--server', "$root/scripts/agent_write_mcp.pl");
is($code, 0, 'profile enabling every real server tool is clean');
like($so, qr/enables all \d+ tools/, 'real server count reported');

done_testing;
