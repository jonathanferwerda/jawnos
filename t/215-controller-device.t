# tests-for: perl/President.pl perl/jobs.pl lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Folders.pm
# covers:    A `controller` device (a 1.8 GB handheld launcher and call gateway) rests
#           at two main workers with no autoscale growth, starts no alarm/watch/
#           teletype server, and runs none of the resident background loops that
#           would otherwise add another ~16 MB PSS copy of the ~76 MB tree each.
#           Because it runs no Minion worker, it keeps one rotation reseal loop
#           instead: the loop follows the rotation_pending marker through the
#           database sweep, the sealed-file walk and the key push, and clears it
#           only when all three finish.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

# Every resident loop is a full copy of the ~76 MB Perl app (~16 MB PSS), and
# seventeen of them cost a controller ~273 MB of its 1.8 GB. The loops skipped
# here are passes a launcher/call gateway never runs, so leaving them off buys
# back the memory without changing what the device is for.

my $src = read_file(repo_root() . '/perl/President.pl');
my $workers = read_file(repo_root() . '/lib/JawnOS/Domain/Workers.pm');

# main worker pool: two resting workers, and no +2 growth for a controller
like($workers, qr/\$device eq 'controller' \? 2/,
	'a controller rests at two main workers');

my ($autoscale) = $src =~ /(&server_process\('\.\/perl\/Manager\.pl'.*?&worker_pool_options\('main'\)\).*?;)/s;
ok($autoscale, 'the main pool still takes its range through one call');
like($autoscale, qr/&worker_pool_options\('main'\)/,
	'the pool range is the configured or default one');
my ($max_rule) = $workers =~ /(sub worker_pool_defaults \{.*?return \(\$min, \$max\);)/s;
ok($max_rule, 'the ceiling rule is declared in the worker-pool helper');
like($max_rule, qr/\$device eq 'mobile' \|\| \$device eq 'controller'/,
	'the default ceiling consults the controller and mobile device');
like($max_rule, qr/\$min : \$min \+ 2/,
	'a controller rests at its count; a desktop grows by two');

# A controller gate is `unless ($device eq 'controller') { ... }` indented one
# level out from what it wraps, and its closer is a lone tab + brace. Read a
# registration as gated only if that opener reaches it without crossing a closer.
sub gated_by_controller {
	my ($name) = @_;
	return $src =~ /unless \(\$device eq 'controller'\) \{(?:(?!\n\t\}\n).)*?name => '\Q$name\E'/s;
}

my @skipped = (
	'app release sync',
	'slow loops',
	'house levels',
	'ble adopt scan',
	'chirp listener',
	'chirp beacon',
	'ollama serve',
	'Minion Worker',
	'evaluation schedules',
	'evaluation dispatch',
);

for my $name ( @skipped ) {
	ok(gated_by_controller($name), "$name is skipped inside a controller gate");
}

# The alarm pre-fork server is not a named loop but the same memory rule applies.
ok(gated_by_controller('Pro Alarm Server'), 'the alarm pre-fork server is skipped for a controller');

# The loops a controller keeps must not have slipped inside a gate.
ok(!gated_by_controller('whisper server'), 'the whisper server loop still runs on every device');
ok(!gated_by_controller('device mdns sync'), 'the mDNS loop still runs on every device');

my $gates = () = $src =~ /unless \(\$device eq 'controller'\) \{/g;
is($gates, 10, 'ten controller gates: nine loops plus the alarm pool');

# --- a controller finishes a rotation without the Minion worker -------------
# Its queue has no worker, so the re-seal jobs a rotation queues would sit. One
# resident loop reads the rotation_pending marker, sweeps the database, walks the
# files resumably and pushes the new key - and only then clears the marker.
my $jobs    = read_file(repo_root() . '/perl/jobs.pl');
my $crypt   = read_file(repo_root() . '/lib/JawnOS/Domain/Crypt.pm');
my $house   = read_file(repo_root() . '/lib/JawnOS/Domain/House2.pm');
my $folders = read_file(repo_root() . '/lib/JawnOS/Domain/Folders.pm');

like($src, qr/if \(\$device eq 'controller'\) \{(?:(?!\n\t\}\n).)*?name => 'rotation reseal'/s,
	'a controller starts the rotation reseal loop');
like($jobs, qr/^sub job_rotation_reseal\b/m, 'the rotation reseal job exists');
like($jobs, qr/'rotation reseal' => \\&job_rotation_reseal/,
	'and is registered by name for a box without fork');
for my $method (qw(note info finish fail)) {
	like($jobs, qr/^sub \Q$method\E\b/m, "the shim carries $method for the job bodies");
}
like($jobs, qr/sub info \{[^}]*notes/s, 'info answers the notes the job bodies read');
like($jobs, qr/rotation_sweep_job\(\$shim[^\n]*keep_marker/,
	'the loop sweeps the database without clearing the marker');
like($jobs, qr/folders_reseal_job\(\$shim[^\n]*nofollow => 1/,
	'the file walk stays in the loop instead of re-enqueueing');
like($jobs, qr/key_push_job\(\$shim/, 'a push marker runs the push here');

# The marker carries the rotation's start and, on a controller, whether the
# push is this loop's to do. A local rotation keeps the marker for the loop; an
# offline pull sweeps its database at once and leaves the files to the loop.
like($crypt, qr/encode_json\(\{ before => \$now, push => \$controller \? 1 : 0 \}\)/,
	'a local rotation marks the push on a controller');
like($crypt, qr/rotation_marker_update\(\{ phase => 'files'/,
	'and names the files phase in the marker');
like($crypt, qr/rotation_progress_write\(\{ phase => 'files'/,
	'and writes the live progress row');
# The one exception is a marker the sync handed back: it predates the last
# completed rotation, so it is cleared where it is first read rather than
# starting the whole walk again.
like($crypt, qr/rotation_marker_stale\(\$marker, &rotation_last_read\(\)\)[\s\S]{0,200}?&db_delete\([^\n]*rotation_pending/,
	'Crypt clears only a stale marker, not the one a running rotation owns');
like($house, qr/encode_json\(\{ before => \$now, push => 0, phase => 'sweeping' \}\)/,
	'an offline pull leaves the push off while it sweeps');
like($house, qr/&rotation_sweep\(\$suds, \$now, \{\}\)/,
	'a controller sweeps its database on the pull');
like($crypt, qr/rotation_files_job_ensure\(\$before\)/,
	'the sweep job hands the file walk to the queue');
unlike($crypt, qr/&db_delete\([^\n]*rotation_pending[^\n]*unless \$keep_marker/,
	'and no longer clears the marker itself');
like($folders, qr/!\$data->\{'nofollow'\}/,
	'the file walk only re-enqueues when it may follow');

done_testing();
