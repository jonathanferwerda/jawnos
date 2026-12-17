# tests-for: scripts/app_build.pl scripts/app_release.pl scripts/app_publish.pl lib/JawnOS/Manager/Part08.pm lib/JawnOS/Domain/Git.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc3.pm
# covers:    Two app release channels of one applicationId: the stable APK
#           (product "app", jawnos-app-*, app_release.json) and the working one
#           (product "working", jawnos-working-*, app_release-working.json).
#           Each stage/publish/serve/sync step works on its own product, so a
#           working build can never replace, delete or be served as the stable
#           one a phone installs.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './lib/JawnOS/Manager/Part08.pm';
# Load the domain module up front: a test stubs subs::github_fetch and friends by
# replacing the glob, and a module compiled later would put its own sub back.
require JawnOS::Domain::Git;

my $root = root();
my $tmp  = tempdir('jawnos-app-channels-XXXXXX', TMPDIR => 1, CLEANUP => 1);
write_file("$tmp/build.apk", 'built bytes');

# --- the stagers and the publisher, through their real command paths --------

sub stage {
	my ($dir, @args) = @_;
	my $cmd = join ' ', map { "'$_'" } ($^X, "$root/scripts/app_release.pl", '--dir', $dir, @args, "$tmp/build.apk");
	my $out = qx{$cmd 2>&1};
	return ($out, $? >> 8);
}

sub publish {
	my ($dir, @args) = @_;
	my $cmd = join ' ', map { "'$_'" } ($^X, "$root/scripts/app_publish.pl",
		'--dir', $dir, '--repo', 'owner/name', '--app-repo', "$tmp/no-app-repo", '--no-runtime', @args);
	my $out = qx{$cmd 2>&1};
	return ($out, $? >> 8);
}

subtest 'app_release.pl stages each channel under its own prefix' => sub {
	my $dir = "$tmp/stage";
	make_path($dir);
	write_file("$dir/jawnos-app-100-0.9.9.apk", 'stable old');
	write_file("$dir/jawnos-working-100-0.9.9.apk", 'working old');

	my ($out, $rc) = stage($dir, '--product', 'working', '--version-code=101', '--version-name=0.9.10');
	is($rc, 0, 'the working channel stages') or diag($out);
	ok(-f "$dir/jawnos-working-101-0.9.10.apk", 'as jawnos-working-<vc>-<vn>.apk');
	is(read_file("$dir/jawnos-working-101-0.9.10.apk"), 'built bytes', 'with the built bytes');
	ok(!-e "$dir/jawnos-working-100-0.9.9.apk", 'the older working build is replaced');
	ok(-f "$dir/jawnos-app-100-0.9.9.apk", 'the stable APK survives a working stage');
	like($out, qr/^working v0\.9\.10/m, 'and the stage says which product it wrote');

	($out, $rc) = stage($dir, '--version-code=101', '--version-name=0.9.10');
	is($rc, 0, 'the default channel is stable') or diag($out);
	ok(-f "$dir/jawnos-app-101-0.9.10.apk", 'staged as jawnos-app-<vc>-<vn>.apk');
	ok(!-e "$dir/jawnos-app-100-0.9.9.apk", 'the older stable build is replaced');
	ok(-f "$dir/jawnos-working-101-0.9.10.apk", 'a stable stage leaves the working APK alone');
	like($out, qr/^app v0\.9\.10/m, 'and the stable stage still names the app product');

	# The "does not out-number" note is per product: the other channel's number
	# is not the one this build has to beat.
	($out, $rc) = stage($dir, '--product', 'working', '--version-code=101', '--version-name=0.9.10');
	like($out, qr/note: versionCode 101 does not out-number the staged 101/,
		'the note compares within the product');

	($out, $rc) = stage($dir, '--product', 'api');
	isnt($rc, 0, 'the retired API product is refused');
	like($out, qr/stable\|working/, 'and the refusal names the channels');
};

subtest 'app_release_lister reports each channel with its own product' => sub {
	my $dir = "$tmp/lister";
	make_path($dir);
	write_file("$dir/jawnos-app-200-2.0.0.apk", 'a');
	write_file("$dir/jawnos-working-201-2.0.1.apk", 'b');
	write_file("$dir/jawnos-api-199-1.9.9.apk", 'c');
	write_file("$dir/jawnos-working-notanumber.apk", 'd');

	local *subs::releases_dir = sub { $dir };
	my $rows = Manager::app_release_lister();
	my %by = map { $_->{'filename'} => $_ } @$rows;

	is_deeply([ sort keys %by ], [ 'jawnos-app-200-2.0.0.apk', 'jawnos-working-201-2.0.1.apk' ],
		'only the two channels are listed; the retired API APK is not');
	is($by{'jawnos-app-200-2.0.0.apk'}{'product'}, 'app', 'the stable file is product app');
	is($by{'jawnos-working-201-2.0.1.apk'}{'product'}, 'working', 'the working file is product working');

	foreach my $row ( map { $by{$_} } sort keys %by ) {
		my ($vc, $vn) = $row->{'filename'} =~ /^jawnos-[a-z]+-(\d+)-(.+)\.apk$/;
		is($row->{'versionCode'}, $vc + 0, "$row->{'filename'}: versionCode");
		is($row->{'versionName'}, $vn, "$row->{'filename'}: versionName");
		is($row->{'size'}, -s "$dir/$row->{'filename'}", "$row->{'filename'}: size");
		is($row->{'sha256'}, sha256_hex(read_file("$dir/$row->{'filename'}")), "$row->{'filename'}: sha256");
	}
};

subtest 'the channel map names each product, prefix and manifest' => sub {
	is_deeply(subs::app_release_product('app'),
		{ product => 'app', prefix => 'jawnos-app', manifest => 'app_release.json' },
		'product app');
	is_deeply(subs::app_release_product('working'),
		{ product => 'working', prefix => 'jawnos-working', manifest => 'app_release-working.json' },
		'product working');
	is_deeply(subs::app_release_product('stable'),
		{ product => 'app', prefix => 'jawnos-app', manifest => 'app_release.json' },
		'the scripts\' channel word "stable" is the app product');
	ok(!defined subs::app_release_product('api'), 'no channel for the retired API app');
	ok(!defined subs::app_release_product(''), 'no channel for an empty name');
};

# --- /manager/app_download serves only the requested channel's file ---------

require './lib/JawnOS/Controller/manager_misc3.pm';

sub download {
	my (%param) = @_;
	$param{'signatorial'} = 'peer-sig' unless exists $param{'signatorial'};
	my $c = FakeDownloadController->new(param => \%param);
	Manager::action_10322($c);
	my $res = $c->{'res'};
	my $asset = $res && $res->{'content'} ? $res->{'content'}{'asset'} : undef;
	return {
		status      => $c->{'status'},
		asset       => $asset ? $asset->path : undef,
		disposition => $res && $res->{'headers'} ? $res->{'headers'}{'disposition'} : undef,
	};
}

subtest 'app_download answers with the requested channel only' => sub {
	my $dir = "$tmp/download";
	make_path($dir);
	write_file("$dir/jawnos-app-200-2.0.0.apk", 'stable');
	write_file("$dir/jawnos-working-201-2.0.1.apk", 'working');

	local *subs::releases_dir = sub { $dir };
	local *subs::db_select = sub { bless { rows => [ { signatorial => 'peer-sig', pubkey => 'key' } ] }, 'FakeRows' };
	local *subs::peer_verify = sub { 1 };
	local *subs::peer_allows = sub { 1 };

	my $stable = download(product => 'app');
	is($stable->{'status'}, 200, 'product app is served');
	is($stable->{'asset'}, "$dir/jawnos-app-200-2.0.0.apk", 'and it is the stable file');
	like($stable->{'disposition'}, qr/jawnos-app-200-2\.0\.0\.apk/, 'named as the stable file');

	my $working = download(product => 'working');
	is($working->{'status'}, 200, 'product working is served');
	is($working->{'asset'}, "$dir/jawnos-working-201-2.0.1.apk", 'and it is the working file');

	my $default = download();
	is($default->{'asset'}, "$dir/jawnos-app-200-2.0.0.apk", 'an unnamed product is the stable one');

	is(download(product => 'api')->{'status'}, 404, 'the retired API product is not served');
	is(download(product => 'app', versionCode => 201)->{'status'}, 404,
		'the working versionCode is not a stable build');
	is(download(product => 'working', versionCode => 200)->{'status'}, 404,
		'and the stable versionCode is not a working build');
};

# --- app_release_sync reconciles each product against peers and GitHub ------

subtest 'a peer supplies both channels, each on its own product' => sub {
	my $dir = "$tmp/sync-peer";
	make_path($dir);
	write_file("$dir/jawnos-app-100-0.9.9.apk", 'stale stable');
	write_file("$dir/jawnos-working-150-1.0.0.apk", 'stale working');

	my %blob = ( app => 'stable-200', working => 'working-201', api => 'api-199' );
	my $release_json = encode_json({
		hostname => 'peer1',
		releases => [
			{ product => 'app', versionCode => 200, versionName => '2.0.0',
			  filename => 'jawnos-app-200-2.0.0.apk', sha256 => sha256_hex($blob{'app'}), size => length $blob{'app'} },
			{ product => 'working', versionCode => 201, versionName => '2.0.1',
			  filename => 'jawnos-working-201-2.0.1.apk', sha256 => sha256_hex($blob{'working'}) },
			# A peer still advertising the retired product must not be followed.
			{ product => 'api', versionCode => 199, versionName => '1.9.9',
			  filename => 'jawnos-api-199-1.9.9.apk' },
		],
	});
	my @downloads;

	local $subs::config = { 'github_repo' => 'owner/name' };
	local *subs::releases_dir = sub { $dir };
	local *subs::signatorial_designer = sub { 'me-sig' };
	local *subs::db_select = sub { bless { rows => [ { signatorial => 'peer-sig', hostname => 'peer1', manager => 'https://peer.example:8443' } ] }, 'FakeRows' };
	local *subs::peer_useragent = sub {
		my $ua = FakeUA->new(handler => sub {
			my ($url) = @_;
			return $release_json if $url =~ m{/manager/app_release\?};
			my ($product) = $url =~ /[?&]product=(\w+)/;
			push @downloads, $product if defined $product;
			return $blob{$product} // '';
		});
		return ($ua, { manager => 'https://peer.example:8443' });
	};
	# GitHub is the fallback, not part of this peer pass.
	local *subs::github_release_manifest = sub { undef };
	local *subs::github_fetch = sub { '' };

	subs::app_release_sync();

	is(read_file("$dir/jawnos-app-200-2.0.0.apk"), $blob{'app'}, 'the stable APK is pulled');
	is(read_file("$dir/jawnos-working-201-2.0.1.apk"), $blob{'working'}, 'the working APK is pulled');
	ok(!-e "$dir/jawnos-app-100-0.9.9.apk", 'the older stable build is replaced');
	ok(!-e "$dir/jawnos-working-150-1.0.0.apk", 'the older working build is replaced');
	ok(!-e "$dir/jawnos-api-199-1.9.9.apk", 'the retired product is never pulled');
	is_deeply([ sort @downloads ], [ 'app', 'working' ], 'one download per channel, never api');

	# A local build newer than the peer's is the authority: the peer's older
	# working number must not replace it.
	write_file("$dir/jawnos-working-260-2.6.0.apk", 'working-260');
	subs::app_release_sync();
	is(read_file("$dir/jawnos-working-260-2.6.0.apk"), 'working-260', 'a newer local working build is kept');
	is(read_file("$dir/jawnos-working-201-2.0.1.apk"), $blob{'working'}, 'and the older peer copy stays as it was');
};

subtest 'GitHub supplies both manifests, and only under its own product' => sub {
	my $dir = "$tmp/sync-github";
	make_path($dir);

	my %blob = (
		'jawnos-app-300-3.0.0.apk'     => 'github-stable-300',
		'jawnos-working-301-3.0.1.apk' => 'github-working-301',
	);
	my %manifest = (
		'app_release.json' => {
			product => 'app', versionCode => 300, versionName => '3.0.0',
			filename => 'jawnos-app-300-3.0.0.apk', sha256 => sha256_hex($blob{'jawnos-app-300-3.0.0.apk'}),
			base => 'https://gh.example/releases/download/releases',
		},
		'app_release-working.json' => {
			product => 'working', versionCode => 301, versionName => '3.0.1',
			filename => 'jawnos-working-301-3.0.1.apk', sha256 => sha256_hex($blob{'jawnos-working-301-3.0.1.apk'}),
			base => 'https://gh.example/releases/download/releases',
		},
	);
	my @asked;

	local $subs::config = { 'github_repo' => 'owner/name' };
	local *subs::releases_dir = sub { $dir };
	local *subs::signatorial_designer = sub { 'me-sig' };
	local *subs::db_select = sub { bless { rows => [] }, 'FakeRows' };
	local *subs::github_release_manifest = sub {
		my ($repo, $tag, $file) = @_;
		push @asked, $file;
		my $man = $manifest{$file} or return undef;
		return { %$man, base => 'https://gh.example/releases/download/releases' };
	};
	local *subs::github_fetch = sub {
		my ($url) = @_;
		my ($file) = $url =~ m{/([^/]+)\z};
		return $blob{$file} // '';
	};

	subs::app_release_sync();

	is_deeply([ sort @asked ], [ 'app_release-working.json', 'app_release.json' ],
		'both channel manifests are consulted');
	is(read_file("$dir/jawnos-app-300-3.0.0.apk"), $blob{'jawnos-app-300-3.0.0.apk'}, 'the stable build is pulled');
	is(read_file("$dir/jawnos-working-301-3.0.1.apk"), $blob{'jawnos-working-301-3.0.1.apk'}, 'the working build is pulled');
};

subtest 'a manifest that names the other channel is ignored' => sub {
	my $dir = "$tmp/sync-mislabelled";
	make_path($dir);

	local $subs::config = { 'github_repo' => 'owner/name' };
	local *subs::releases_dir = sub { $dir };
	local *subs::signatorial_designer = sub { 'me-sig' };
	local *subs::db_select = sub { bless { rows => [] }, 'FakeRows' };
	local *subs::github_release_manifest = sub {
		my ($repo, $tag, $file) = @_;
		return undef if $file eq 'app_release.json';
		# app_release-working.json claims a stable build: the working channel
		# exists to keep that build away from the stable manifest, so it is
		# refused rather than carried.
		return {
			product => 'app', versionCode => 9, versionName => '9.9.9',
			filename => 'jawnos-app-9-9.9.9.apk',
			base => 'https://gh.example/releases/download/releases',
		};
	};
	my $fetched = 0;
	local *subs::github_fetch = sub { $fetched++; return 'wrong channel' };

	subs::app_release_sync();

	is($fetched, 0, 'nothing was downloaded from a manifest that mislabels its product');
	ok(!-e "$dir/jawnos-app-9-9.9.9.apk", 'and no APK was staged under the wrong channel');
};

# --- app_publish uploads and prunes only its own channel --------------------

subtest 'app_publish keeps each channel on its own assets and manifest' => sub {
	my $dir = "$tmp/publish";
	make_path($dir);
	write_file("$dir/jawnos-app-151-1.0.1.apk", 'stable build');
	write_file("$dir/jawnos-working-152-1.0.2.apk", 'working build');
	my $stable_manifest = encode_json({ product => 'app', versionCode => 151, versionName => '1.0.1',
		filename => 'jawnos-app-151-1.0.1.apk', sha256 => sha256_hex('stable build') }) . "\n";
	write_file("$dir/app_release.json", $stable_manifest);

	# A dry run names the file and manifest each channel would publish, without
	# touching gh or the release.
	my ($out, $rc) = publish($dir, '--dry-run');
	is($rc, 0, 'the stable dry run exits cleanly') or diag($out);
	like($out, qr{jawnos-app-151-1\.0\.1\.apk}, 'the stable channel picks the stable APK');
	like($out, qr{manifest \S*/app_release\.json}, 'and writes app_release.json');

	($out, $rc) = publish($dir, '--channel', 'working', '--dry-run');
	is($rc, 0, 'the working dry run exits cleanly') or diag($out);
	like($out, qr{jawnos-working-152-1\.0\.2\.apk}, 'the working channel picks the working APK');
	like($out, qr{manifest \S*/app_release-working\.json}, 'and writes app_release-working.json');

	# The real upload, against a gh that records every call.
	my $bin = "$tmp/bin";
	make_path($bin);
	my $calls = "$tmp/gh-calls.txt";
	write_file($calls, '');
	write_file("$bin/gh", <<'GH');
#!/bin/sh
printf '%s\n' "$*" >> "$GH_CALLS"
case "$*" in
	*--json*) printf '%s\n' $GH_ASSETS ;;
esac
exit 0
GH
	chmod 0755, "$bin/gh" or die "chmod gh: $!";

	local $ENV{'PATH'} = "$bin:$ENV{'PATH'}";
	local $ENV{'GH_CALLS'} = $calls;
	local $ENV{'GH_ASSETS'} = 'jawnos-app-120-0.9.0.apk jawnos-app-151-1.0.1.apk '
		. 'jawnos-working-150-1.0.0.apk jawnos-working-152-1.0.2.apk app_release.json app_release-working.json';

	($out, $rc) = publish($dir, '--channel', 'working');
	is($rc, 0, 'the working publish completes') or diag($out);

	my $log = read_file($calls);
	like($log, qr{^release upload releases \S*jawnos-working-152-1\.0\.2\.apk \S*app_release-working\.json }m,
		'the working APK and its manifest are uploaded');
	like($log, qr{^release delete-asset releases jawnos-working-150-1\.0\.0\.apk }m,
		'the stale working asset is removed');
	unlike($log, qr{delete-asset releases jawnos-app-}, 'no stable asset is removed');
	unlike($log, qr{upload \S*jawnos-app-}, 'and no stable APK is uploaded by a working publish');

	my $working_manifest = decode_json(read_file("$dir/app_release-working.json"));
	is($working_manifest->{'product'}, 'working', 'the working manifest names its product');
	is($working_manifest->{'filename'}, 'jawnos-working-152-1.0.2.apk', 'and its file');
	is($working_manifest->{'versionCode'}, 152, 'with the staged versionCode');
	is(read_file("$dir/app_release.json"), $stable_manifest,
		'the stable manifest is untouched by a working publish');
	is(read_file("$dir/jawnos-app-151-1.0.1.apk"), 'stable build', 'and the staged stable APK too');
};

# A peer proves itself in the download route; these fakes stand in for the
# verified row and the Mojo response the route would write.
package FakeRows;
sub hashes { return $_[0]->{'rows'} }

package FakeUA;
sub new { my ($class, %a) = @_; return bless { handler => $a{'handler'} }, $class }
sub inactivity_timeout { return $_[0] }
sub get { my ($self, $url) = @_; return FakeTx->new($self->{'handler'}->($url)) }

package FakeTx;
sub new { return bless { body => $_[1] }, $_[0] }
sub result { return FakeRes->new($_[0]{body}) }

package FakeRes;
sub new { return bless { body => $_[1] }, $_[0] }
sub is_success { return 1 }
sub body { return $_[0]{body} }

package FakeDownloadController;
sub new { my ($class, %a) = @_; return bless { param => $a{'param'} || {}, status => undef }, $class }
sub param { return $_[0]{'param'}{ $_[1] } }
sub res { return $_[0]{'res'} ||= FakeDownloadRes->new }
sub rendered { $_[0]{'status'} = $_[1]; return 1 }

package FakeDownloadRes;
sub new { return bless {}, $_[0] }
sub headers { return $_[0]{'headers'} ||= FakeHeaders->new }
sub content { return $_[0]{'content'} ||= FakeContent->new }

package FakeHeaders;
sub new { return bless {}, $_[0] }
sub content_type { $_[0]{'content_type'} = $_[1]; return 1 }
sub content_disposition { $_[0]{'disposition'} = $_[1]; return 1 }

package FakeContent;
sub new { return bless {}, $_[0] }
sub asset { $_[0]{'asset'} = $_[1]; return 1 }

package main;

done_testing();
