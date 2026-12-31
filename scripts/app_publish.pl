#!/usr/bin/perl
# Publish the newest staged JawnOS APKs to GitHub, so every device can pull
# them from github.com as well as from a peer (see subs::app_release_sync).
#
#   perl scripts/app_publish.pl [--repo OWNER/NAME] [--tag TAG]
#                               [--apk FILE] [--dry-run] [--channel stable|working]
#
# Two channels ride the one release/tag, each with its own APK and manifest:
#   stable  jawnos-app-<versionCode>-<versionName>.apk      + app_release.json
#   working jawnos-working-<versionCode>-<versionName>.apk  + app_release-working.json
# A publish uploads and prunes only its own channel's assets, so publishing the
# working build cannot replace or remove the stable one a phone installs. (The
# retired API app (com.termux.api) is not published any more; a publish also
# removes its old assets, so a release that carried them cleans itself up.)
#
# The APKs are gitignored blobs, so they ride GitHub *release assets*, not git
# history. Requires the `gh` CLI, authenticated. The repo is public, so
# devices fetch the assets with no token.

use strict;
use warnings;
use utf8;

# Release titles, notes and warnings carry arbitrary Unicode (em dashes,
# emoji). Give both output streams a UTF-8 layer; use utf8 keeps the literal
# em dashes characters so the layer encodes them once.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
use FindBin;
use Cwd qw(abs_path);
use File::Slurp qw(read_file write_file);
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(encode_json decode_json);

require "$FindBin::Bin/publish_lib.pl";

my $root = abs_path("$FindBin::Bin/..");
my $dir  = "$root/releases";
# The channel names the product and the file prefix. The stable product keeps
# its historical name, "app", so every existing manifest and updater still
# matches; working is a separate product of the same applicationId.
my %CHANNEL = (
	stable  => { product => 'app',     prefix => 'jawnos-app',     manifest => 'app_release.json' },
	working => { product => 'working', prefix => 'jawnos-working', manifest => 'app_release-working.json' },
);
my ($repo, $tag, $apk, $dry_run, $channel) = ('jonathanferwerda/jawnos', 'releases', undef, 0, 'stable');
my $app_repo = "$root/android";
my $runtime_mode = 'missing';   # missing | force | off
my $runtime_only = 0;

# The release body is the newest dated section of docs/app-release-notes.md
# (a real changelog, written when the build is made) plus the version codes
# that are actually staged below it. A release with no notes still publishes,
# but the text is then only the build list.
our $release_date = '';
sub release_notes {
	my (@current) = @_;
	my $notes_path = "$root/docs/app-release-notes.md";
	my $body = '';
	if (-f $notes_path) {
		my $text = read_file($notes_path);
		if ($text =~ /^##\s+(.+?)\n(.*?)(?=^##\s+|\z)/ms) {
			my ($heading, $section) = ($1, $2);
			($release_date) = $heading =~ /^(\d{4}-\d{2}-\d{2})/;
			$section =~ s/\s+\z//;
			$body = "## $heading\n\n$section";
		}
	}
	my $list = join("\n", map { "- $_" } @current);
	my $notes = "The newest JawnOS app builds, served as release assets.\n\n"
		. ($body ? "$body\n\n" : '')
		. "---\n\n**Builds in this release:**\n\n$list\n";
	# The build list comes from decode_json, whose ASCII strings carry the UTF-8
	# flag. Joining one to the file's bytes upgrades those bytes as Latin-1, so a
	# dash in a heading was published as three characters. Downgrading restores
	# the original bytes; a real wide character (downgrade refused) stays UTF-8,
	# which is also what gh takes.
	utf8::downgrade($notes, 1);
	return $notes;
}
while ( defined(my $arg = shift @ARGV) ) {
	if ($arg eq '--repo')    { $repo = shift @ARGV; next; }
	if ($arg eq '--tag')     { $tag = shift @ARGV; next; }
	if ($arg eq '--apk')     { $apk = shift @ARGV; next; }
	if ($arg eq '--dir')     { $dir = shift @ARGV; next; }
	if ($arg eq '--app-repo'){ $app_repo = shift @ARGV; next; }
	if ($arg eq '--runtime') { $runtime_mode = 'force'; next; }
	if ($arg eq '--no-runtime') { $runtime_mode = 'off'; next; }
	if ($arg eq '--runtime-only') { $runtime_only = 1; $runtime_mode = 'force'; next; }
	if ($arg eq '--channel') { $channel = shift @ARGV; next; }
	if ($arg eq '--dry-run') { $dry_run = 1; next; }
	die "app_publish.pl: unknown option $arg\n";
}
$channel = 'stable' if $channel eq 'app';
die "usage: app_publish.pl [--repo OWNER/NAME] [--tag TAG] [--apk FILE] [--dir DIR]\n"
	. "                      [--app-repo DIR] [--runtime] [--no-runtime] [--runtime-only] [--dry-run]\n"
	. "                      [--channel stable|working]\n"
	unless $repo =~ m{^[^/\s]+/[^/\s]+\z} && $tag && $tag =~ /^[0-9A-Za-z._-]+\z/
		&& $CHANNEL{$channel};
$runtime_mode = 'off' if $runtime_only && $runtime_mode ne 'force';
my ($product, $prefix) = ($CHANNEL{$channel}{'product'}, $CHANNEL{$channel}{'prefix'});

# The app source a build came from. The app lives in this tree under android/,
# so the release names the jawnos commit and archive; the source path is
# recorded by the Android notice. A dirty android/ tree or a version mismatch
# is recorded and reported rather than hidden; the binary cannot vouch for
# uncommitted source.
sub app_source {
	return () unless defined $app_repo && -d $app_repo;
	my $commit = `git -C "$app_repo" rev-parse HEAD 2>/dev/null`;
	chomp $commit if defined $commit;
	my $dirty = `git -C "$app_repo" status --porcelain -- . 2>/dev/null`;
	my $version = '';
	my $gradle = "$app_repo/app/build.gradle";
	if (-f $gradle) {
		my $text = eval { read_file($gradle) };
		($version) = $text =~ /versionName\s+"([^"]+)"/ if defined $text;
	}
	return ($commit || '', $version || '', (defined $dirty && length $dirty) ? 1 : 0);
}

my ($source_commit, $source_version, $source_dirty) = app_source();

# The newest staged build of this channel, or the one --apk names.
my @jobs;
if (!$runtime_only) {
	my $file = $apk;
	if (!$file) {
		my @f = sort { ( ($b =~ /-(\d+)-/) )[0] <=> ( ($a =~ /-(\d+)-/) )[0] }
			glob("$dir/$prefix-*.apk");
		$file = $f[0];
	}
	unless ($file && -f $file) {
		die "no staged $product APK in $dir" . ($apk ? " ($apk)" : '') . "\n";
	}
	my ($filename) = $file =~ m{([^/]+)\z};
	my ($vc, $vn) = $filename =~ /^\Q$prefix\E-(\d+)-(.+)\.apk\z/
		or die "$file: not a $prefix-<versionCode>-<versionName>.apk\n";
	my $sha = sha256_hex(read_file($file));
	my $size = -s $file;
	my $manifest = encode_json({
		product       => $product,
		versionCode   => $vc + 0,
		versionName   => $vn,
		filename      => $filename,
		size          => $size + 0,
		sha256        => $sha,
		source        => 'https://github.com/jonathanferwerda/jawnos',
		sourceCommit  => $source_commit,
		sourceVersion => $source_version,
		sourceDirty   => $source_dirty ? 1 : 0,
		sourceArchive => $source_commit
			? "https://github.com/jonathanferwerda/jawnos/archive/$source_commit.tar.gz"
			: '',
	});
	push @jobs, {
		product  => $product,
		apk      => $file,
		filename => $filename,
		vc       => $vc,
		vn       => $vn,
		sha      => $sha,
		size     => $size,
		manifest => $manifest,
		source_commit  => $source_commit,
		source_version => $source_version,
		source_dirty   => $source_dirty,
		path     => "$dir/" . $CHANNEL{$channel}{'manifest'},
	};
}
die "app_publish.pl: no staged APKs to publish\n" unless @jobs || $runtime_only;

# --- the runtime the APK pins ----------------------------------------------
# A clean install downloads the exact files named in the APK's
# assets/jawnrt.json from this tag, so a publish that moves only the APK leaves
# the pin pointing at an asset that is not there and the first run fails on a
# fresh install. Preflight the pin against releases/, then upload what the
# release is missing (or everything with --runtime).
my @runtime;
if ($runtime_mode ne 'off') {
	my $pin_path = ($runtime_only && -f "$dir/jawnrt.json")
		? "$dir/jawnrt.json"
		: "$app_repo/app/src/main/assets/jawnrt.json";
	if (-f $pin_path) {
		my $pin_text = read_file($pin_path);
		my $pin = eval { decode_json($pin_text) };
		die "app_publish.pl: $pin_path is not valid JSON\n"
			unless $pin && ref $pin->{'abi'} eq 'HASH' && %{ $pin->{'abi'} };
		foreach my $abi (sort keys %{ $pin->{'abi'} }) {
			my $e = $pin->{'abi'}{$abi} || {};
			my $file = $e->{'file'};
			die "app_publish.pl: $pin_path names no file for $abi\n" unless $file;
			die "app_publish.pl: $file is not a bare file name\n" unless $file =~ /^[0-9A-Za-z._-]+$/;
			my $path = "$dir/$file";
			die "app_publish.pl: the APK pins $file ($abi) but $path is not staged\n" unless -f $path;
			my $sha = sha256_hex(read_file($path));
			die "app_publish.pl: $path does not match the sha256 pinned for $abi\n"
				unless lc($sha) eq lc($e->{'sha256'} || '');
			push @runtime, { abi => $abi, file => $file, path => $path, size => (-s $path) };
		}
		# Optional parts. A part is a separate download and must not make an APK
		# publish fail: a part that is not staged (a media/ocr build has not run
		# on this box) or does not match its pin is reported and skipped, while the
		# core the app needs to start is still required above.
		my $parts = $pin->{'parts'};
		if ($parts && ref $parts eq 'HASH') {
			foreach my $abi (sort keys %{ $parts }) {
				next unless ref $parts->{$abi} eq 'HASH';
				foreach my $part (sort keys %{ $parts->{$abi} }) {
					my $e = $parts->{$abi}{$part} || {};
					my $file = $e->{'file'};
					unless (defined $file && $file =~ /^[0-9A-Za-z._-]+$/) {
						warn "app_publish.pl: part $abi/$part names no usable file; skipping\n";
						next;
					}
					my $path = "$dir/$file";
					unless (-f $path) {
						print "  part $abi/$part: $file is not staged; skipping\n";
						next;
					}
					my $sha = sha256_hex(read_file($path));
					unless (lc($sha) eq lc($e->{'sha256'} || '')) {
						warn "app_publish.pl: part $abi/$part: $path does not match the pinned sha256; skipping\n";
						next;
					}
					push @runtime, {
						abi  => $abi,
						part => $part,
						file => $file,
						path => $path,
						size => (-s $path),
					};
				}
			}
		}
		push @runtime, { pin => $pin_path, file => 'jawnrt.json', path => $pin_path };
	}
	elsif ($runtime_mode eq 'force') {
		die "app_publish.pl: --runtime given but $pin_path does not exist\n";
	}
}

foreach my $j (@jobs) {
	printf "publishing %s\n  versionCode %s / %s\n  %d bytes\n  sha256 %s\n  manifest %s\n",
		$j->{'filename'}, $j->{'vc'}, $j->{'vn'}, $j->{'size'}, $j->{'sha'}, $j->{'path'};
}
foreach my $j (@jobs) {
	if (!$j->{'source_commit'}) {
		warn "app_publish.pl: the app repo is not available; this build has no recorded source commit\n";
		next;
	}
	print "  source $j->{'source_commit'}";
	print " (app version $j->{'source_version'})" if $j->{'source_version'};
	print " — WARNING: the app repo has uncommitted changes" if $j->{'source_dirty'};
	print "\n";
	print "  WARNING: the APK is $j->{'vn'} but the app repo is $j->{'source_version'}; the recorded commit may not be the built tree\n"
		if $j->{'source_version'} && $j->{'source_version'} ne $j->{'vn'};
}
print "  repo $repo, tag $tag\n";
foreach my $r (@runtime) {
	next if $r->{'pin'};
	printf "  runtime %s%s %s (%d bytes), pinned by %s\n",
		$r->{'abi'},
		(defined $r->{'part'} ? "/$r->{'part'} part" : ''),
		$r->{'file'}, $r->{'size'}, 'assets/jawnrt.json';
}
printf "  runtime mode %s%s\n", $runtime_mode, $runtime_mode eq 'off' ? ' (no runtime check)' : '';

if ($dry_run) {
	print "dry run: would create/update release '$tag' with the assets above\n";
	exit 0;
}

# Create the release once (empty on first use), then upload each product's APK
# and manifest. A fixed tag means the download URLs never move.
my @initial = map { "$_->{'product'} $_->{'vn'} (versionCode $_->{'vc'})" } @jobs;
my $initial_notes = release_notes(@initial);
my $exists = system('gh', 'release', 'view', $tag, '--repo', $repo) == 0;
unless ($exists) {
	system('gh', 'release', 'create', $tag, '--repo', $repo,
		'--title', 'JawnOS app releases' . ($release_date ? " — $release_date" : ''), '--notes', $initial_notes, '--latest') == 0
		or die "publish failed: could not create release $tag\n";
}

foreach my $j (@jobs) {
	write_file($j->{'path'}, $j->{'manifest'});
	system('gh', 'release', 'upload', $tag, $j->{'apk'}, $j->{'path'}, '--clobber', '--repo', $repo) == 0
		or die "publish failed: could not upload $j->{'filename'}\n";

	# One build per product: the asset name carries the version, so --clobber
	# alone leaves older ones behind. Drop this product's stale APK assets.
	my $assets = `gh release view $tag --repo $repo --json assets -q '.assets[].name' 2>/dev/null`;
	foreach my $name ( split /\s+/, $assets ) {
		next unless $name =~ /^jawnos-\Q$j->{'product'}\E-\d+-/ && $name ne $j->{'filename'};
		system('gh', 'release', 'delete-asset', $tag, $name, '--repo', $repo, '--yes') == 0
			and print "removed stale asset $name\n";
	}
}

# Upload only what the release is missing, so a normal APK publish never
# re-sends 200 MB of runtime. Old runtime files are left alone: a device still
# on an older APK pins its own file and must keep finding it.
if (@runtime) {
my $assets = `gh release view $tag --repo $repo --json assets -q '.assets[] | "\\(.name) \\(.size)"' 2>/dev/null`;
my (%have, %remote_size);
foreach my $line ( split /\n/, ($assets || '') ) {
	my ($name, $size) = split /\s+/, $line, 2;
	next unless defined $name && length $name;
	$have{$name} = 1;
	$remote_size{$name} = $size;
}
# A part rebuilt under the same file name changes its bytes, not its name; the
# missing-only rule would leave the old archive on the release and every device
# that already has the pin would keep the broken copy. Size is cheap to read and
# changed whenever the archive is rebuilt here.
my @up = grep {
	$runtime_mode eq 'force'
		|| $_->{'pin'}
		|| !$have{ $_->{'file'} }
		|| (defined $remote_size{ $_->{'file'} } && $remote_size{ $_->{'file'} } != $_->{'size'})
} @runtime;
foreach my $r (@up) {
	print "uploading runtime asset $r->{'file'}\n";
	system('gh', 'release', 'upload', $tag, $r->{'path'}, '--clobber', '--repo', $repo) == 0
		or die "publish failed: could not upload $r->{'file'}\n";
}
print "runtimes already on the release\n" unless @up;
}

# The site is static and its host has no outbound network, so it reads this one
# small file from raw.githubusercontent (the only cross-origin place a browser
# can read). Update it after a real upload; the manifest is committed on a
# branch from origin/working and queued for the landing coordinator, so the
# primary stays clean and jawnos.ca sees the build after the next promotion. A
# rerun for the build the trunk already names changes nothing, so it cannot
# make an empty commit. If the queue cannot be reached the file is written in
# the checkout instead, for a human to commit — a release is never lost.
sub update_downloads_json {
	my ($j) = @_;
	return unless ($j->{'product'} || '') eq 'app';
	my $rel = 'server/downloads.json';
	my $payload = {
		'app' => {
			'ok' => Mojo::JSON::true,
			'url' => "https://github.com/$repo/releases/download/$tag/" . $j->{'filename'},
			'filename' => $j->{'filename'},
			'versionName' => $j->{'vn'},
			'versionCode' => $j->{'vc'} + 0,
			'size' => $j->{'size'} + 0,
			'sha256' => $j->{'sha'},
			'source' => $j->{'source_commit'}
				? "https://github.com/jonathanferwerda/jawnos/tree/$j->{'source_commit'}/android"
				: 'https://github.com/jonathanferwerda/jawnos/tree/main/android',
			'sourceCommit' => $j->{'source_commit'} || '',
			'sourceVersion' => $j->{'source_version'} || '',
			'license' => 'BSD-2-Clause',
		},
	};
	my $encode = sub { encode_json($_[0]) };
	my $decode = sub { decode_json($_[0]) };

	my ($json, $changed) = PublishManifest::update_text(
		PublishManifest::trunk_text($root, 'working', $rel), $payload, $encode, $decode,
	);
	return unless $changed;

	my $subject = "downloads: the app release names $j->{'vn'} ($j->{'filename'})";
	my ($landed, $what) = PublishManifest::land($root, 'working', $rel, $json, $decode, $subject);
	if ($landed) {
		print "queued $what for the working trunk; jawnos.ca sees this build after promotion\n";
		return;
	}
	if (PublishManifest::update("$root/$rel", $payload, $encode, $decode)) {
		print "updated downloads.json ($what); commit it so jawnos.ca sees this build\n";
	}
}

foreach my $j (@jobs) {
	update_downloads_json($j);
}

# Keep the release notes naming every build that is actually on the release.
# The notes used to be written only when the release was first created, so a
# later publish left the body advertising an old versionCode while the assets
# (and the manifests) were current. Both channels are read, so publishing one
# never drops the other from the list; the builds this run just published are
# always folded in, so a stale or missing manifest on disk cannot leave the
# body naming the previous build. A refused edit fails the publish instead of
# warning and still printing success.
my (%by_product, @order);
foreach my $path ( map { "$dir/$_" } 'app_release.json', 'app_release-working.json' ) {
	next unless -f $path;
	my $text = read_file($path);
	my $m = eval { decode_json($text) } || {};
	next unless $m->{'product'} && $m->{'versionName'};
	$by_product{ $m->{'product'} } = "$m->{'product'} $m->{'versionName'} (versionCode $m->{'versionCode'})";
}
foreach my $j (@jobs) {
	$by_product{ $j->{'product'} } = "$j->{'product'} $j->{'vn'} (versionCode $j->{'vc'})";
}
my @current = map { $by_product{$_} } grep { exists $by_product{$_} } qw(app working);
if (@current) {
	my $notes = release_notes(@current);
	my @title = $release_date ? ('--title', "JawnOS app releases — $release_date") : ();
	my $ok = 0;
	for my $try (1, 2) {
		$ok = system('gh', 'release', 'edit', $tag, '--repo', $repo, @title, '--notes', $notes) == 0;
		last if $ok;
	}
	die "publish failed: could not update the release notes for $tag\n" unless $ok;
	print "release body updated for $tag\n";
}

# The API app is retired (M1): its APK and manifest must not linger on the
# release, or a device on an older tree would still be told an "api" update
# exists. Deleting an absent asset is not an error, so this stays quiet.
my $assets = `gh release view $tag --repo $repo --json assets -q '.assets[].name' 2>/dev/null`;
foreach my $name ( split /\s+/, $assets ) {
	next unless $name eq 'api_release.json' || $name =~ /^jawnos-api-\d+-/;
	system('gh', 'release', 'delete-asset', $tag, $name, '--repo', $repo, '--yes') == 0
		and print "removed retired API asset $name\n";
}

print "published https://github.com/$repo/releases/tag/$tag\n";
