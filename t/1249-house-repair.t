# tests-for: scripts/house_repair.pl scripts/systemd/jawnos.service docs/hub-repair.md
# covers:    The hub start/repair step: the systemd user unit runs jawn, restarts
#            on failure and survives a boot; the repair script stops the stale
#            checkout, installs/enables the unit, waits for the control socket,
#            and has a read-only --status/--json form; the runbook names the
#            one-step command.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/house_repair.pl";
my $unit = "$root/scripts/systemd/jawnos.service";
my $doc = "$root/docs/hub-repair.md";

my $source = read_file($script);
like($source, qr/scripts\/manager_killer\.pl/, 'the repair stops the exact stale tree');
like($source, qr/systemctl.*--user/s, 'it installs/enables the user unit');
like($source, qr/jawnos\.service/, 'it names the unit');
like($source, qr/--status/, 'it has a read-only status form');
like($source, qr/restart\.pl/, 'it asks the master control socket');
like($source, qr/11435/, 'it probes the hub-local Ollama');
like($source, qr/ollama_embed_url/, 'it fills the local embed endpoint when the row is missing');

my $unit_source = read_file($unit);
like($unit_source, qr/^ExecStart=\/usr\/bin\/perl %h\/jawnos\/jawn$/m, 'the unit runs the house launcher');
like($unit_source, qr/^Restart=on-failure$/m, 'the unit restarts on failure');
like($unit_source, qr/^WantedBy=default\.target$/m, 'the unit is a user service that starts at login/linger');
like($unit_source, qr/^WorkingDirectory=%h\/jawnos$/m, 'the unit works in the repo');

my $doc_source = read_file($doc);
like($doc_source, qr/ssh hub 'cd ~\/jawnos && perl scripts\/house_repair\.pl'/, 'the runbook has the one-step command');
like($doc_source, qr/evaluation_index\.pl --build --if-stale/, 'the runbook fills the index after the house is up');
like($doc_source, qr/loginctl enable-linger jawn/, 'the runbook names linger for a boot start');

open(my $fh, '-|', $^X, $script, '--help') or die "house_repair help: $!";
local $/;
my $help = <$fh> // '';
close $fh;
is($? >> 8, 0, '--help exits zero');
like($help, qr/check, stop and restart a stuck JawnOS house/, '--help names the job');

done_testing();
