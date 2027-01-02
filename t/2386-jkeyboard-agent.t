# tests-for: scripts/jkeyboard.pl perl/gb/app_actions.jawncode perl/gb/11_voice_actions_system.pl perl/gb/app_actions_generated.pl t/fixtures/jawncode-app-actions.json docs/jawncode.md
# covers:    jkeyboard Slice 3: the agent control surface. scripts/jkeyboard.pl
#            logs in to this machine's manager with an app ticket over loopback,
#            calls GET/POST /manager/embedded/hid with bounded arguments and
#            prints JSON; the jawncode app action embedded_hid exposes the same
#            audited route to the Guide/assistant, with its fallback row, source
#            form, generated module and fixture in step (emitter --guard).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };
my $cli       = $read->('scripts/jkeyboard.pl');
my $fallback  = $read->('perl/gb/11_voice_actions_system.pl');
my $source    = $read->('perl/gb/app_actions.jawncode');
my $generated = $read->('perl/gb/app_actions_generated.pl');
my $fixture   = $read->('t/fixtures/jawncode-app-actions.json');
my $docs      = $read->('docs/jawncode.md');

# --- CLI -------------------------------------------------------------------
ok(length $cli > 2000, 'scripts/jkeyboard.pl exists');
like($cli, qr{^#!/usr/bin/env perl}m, 'the CLI has a perl shebang');
like($cli, qr/perl scripts\/app_ticket\.pl jkeyboard/, 'the CLI mints an app ticket over loopback');
like($cli, qr{/box_office/}, 'the ticket is exchanged for a session');
like($cli, qr{127\.0\.0\.1:\$dock}, 'the ticket is spent on loopback, not the public host');
like($cli, qr{/embedded/hid}, 'the CLI calls the Embedded HID route');
like($cli, qr{https://127\.0\.0\.1:\$working/manager}, 'the route base is the local manager');
like($cli, qr/sub hid_request \{.*?->get\(\$url => form => \$params\).*?->post\(\$url => form => \$params\)/s, 'state is GET and actions are POST');
unlike($cli, qr/device_ws_write_frame|device_ws_command/, 'the CLI never builds or sends raw device frames');
like($cli, qr/boards_rows/, 'the CLI lists boards from the house roster');
like($cli, qr/resolve_chip/, 'the CLI resolves a chip id or device name');
like($cli, qr/length\(\$text\) > 96/, 'the CLI caps typed text at 96');
like($cli, qr/\\x00/, 'the CLI refuses a NUL in typed text');
ok(index($cli, '\A-?\d{1,3}\z') >= 0, 'the CLI validates mouse/wheel numbers');
like($cli, qr/left\|right\|middle/, 'the CLI validates the click button');
like($cli, qr/print \$JSON->encode\(\$data\), "\\n"/, 'the CLI prints one JSON document');
like($cli, qr/return \$data->\{'ok'\} \? 0 : 1/, 'the CLI exits non-zero when the house refuses');
like($cli, qr/\$cmd eq 'arm'.*?\$cmd eq 'type'.*?\$cmd eq 'key'.*?\$cmd eq 'move'.*?\$cmd eq 'click'.*?\$cmd eq 'wheel'/s, 'all CLI commands are wired');
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, '-c', "$root/scripts/jkeyboard.pl");
	close $in;
	local $/;
	my $text = (<$out> // '') . (<$err> // '');
	waitpid($pid, 0);
	is($? >> 8, 0, 'the CLI compiles') or diag($text);
	like($text, qr/syntax OK/, 'perl -c reports syntax OK');
}

# --- jawncode app action ----------------------------------------------------
like($fallback, qr/app => 'embedded', do => 'hid', kind => 'write',\s*method => 'post', route => '\/manager\/embedded\/hid'/, 'the fallback row maps hid to the route');
like($fallback, qr/required => \{ chip_id => 'the Pico chip id', op => 'the action to run' \}/, 'the fallback requires chip_id and op');
like($fallback, qr/confirm => 'I can send that keyboard or mouse action to the board/, 'the write asks for confirmation');
like($fallback, qr/speech => sub \{.*?I sent the keyboard action to the board\..*?I could not send the keyboard action/s, 'the speech replies read ok/error');
like($source, qr/\(define-capability \(embedded_hid\)/, 'the jawncode source defines embedded_hid');
like($source, qr/\(route "\/manager\/embedded\/hid"\)/, 'the source carries the route');
like($source, qr/\(group :system\)/, 'the source carries the real group');
like($source, qr/\(slots\s+\(button string "left, right or middle, for op click"\).*?\(op string "arm, disarm, off, release_all, state, type, text, key, combo, move, wheel or click" required "the action to run"\)/s, 'the source slots match the fallback params');
like($source, qr/\(does \(app "embedded" "hid" /, 'the source calls the embedded/hid app action');
like($generated, qr/app => 'embedded',\s*do => 'hid'/, 'the generated module carries the hid row');
like($fixture, qr{/manager/embedded/hid}, 'the pinned fixture carries the route');
unlike($generated, qr/sub \w+ \{/, 'the generated module is data, not code');
like($docs, qr/All 214\s+`\@gb::app_actions` rows/, 'docs/jawncode.md records 214 app actions');
like($docs, qr/214 `\@gb::app_actions` rows/, 'the golden compile count is updated');
{
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, "$root/scripts/jawncode_emit_registry.pl", '--guard');
	close $in;
	local $/;
	my $text = (<$out> // '') . (<$err> // '');
	waitpid($pid, 0);
	is($? >> 8, 0, 'the jawncode registry guard is current') or diag($text);
	like($text, qr/current/, 'the guard says the sources, fixture and modules are current');
}

done_testing();
