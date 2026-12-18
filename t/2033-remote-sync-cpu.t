# tests-for: lib/JawnOS/Domain/Sync.pm
# covers:    the sync_seen baseline stores the per-table digest and band map.
#            The big tables carry thousands of hourly bands, so the blob is
#            ~1 MB and the reconnector reads one per peer on every pass. Storing
#            it as base64-wrapped Sereal (not JSON) keeps the decode cheap while
#            still holding no NULs for an older DBD to truncate at, and rows
#            written as JSON or raw Sereal by older builds still read.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw(encode_json);
use Sereal::Encoder qw(encode_sereal);
use Time::HiRes ();

require "$FindBin::Bin/../lib/JawnOS/Domain/Sync.pm";

{
	package SeenRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
	sub hashes { return $_[0]->{'rows'} }
	sub hash { return $_[0]->{'rows'}->[0] }
}

my $now = 1_700_000_000_000;
my %stored;

{
	local *subs::db_query = sub {
		my ($query, @params) = @_;
		if (($query || '') =~ /^select data from cache/) {
			my $data = $stored{$params[1]};
			return SeenRows->new(defined $data ? [ { data => $data } ] : []);
		}
		return SeenRows->new([]);
	};
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		if (($table || '') eq 'cache' && (($data->{'context'} || '') eq 'sync_seen')) {
			$stored{$data->{'subcontext'}} = $data->{'data'};
		}
		return 1;
	};
	local *subs::device_setter = sub { 'computer' };
	local *subs::rightNow = sub { $now };
	local *subs::ago_calc = sub { 0 };
	local *subs::random_string_creator = sub { 'seen-uuid' };

	# --- the stored baseline round-trips, compact and NUL-free ----------------
	my %buckets;
	foreach my $b (1 .. 3000) {
		$buckets{$b} = { count => $b, sum => $b * 1000, max => $now - $b * 3_600_000 };
	}
	my $digest = {
		appointments => {
			count => 3000, sum => 4_501_500, max => $now,
			full => 1, band => 3_600_000, buckets => \%buckets,
		},
		settings_durable => {
			count => 1, sum => 2, max => 3,
			full => 1, band => 3_600_000,
			buckets => { 1 => { count => 1, sum => 2, max => 3 } },
		},
		mailbox => { count => 4, sum => 5, max => 6, full => 1 },
	};
	subs::sync_seen_set('peer-a', $digest);
	my $blob = $stored{'peer-a'} || '';
	like($blob, qr/^S1:/, 'the baseline is stored in the compact S1 format');
	ok(index($blob, "\0") < 0, 'and the stored text has no NUL for an older DBD to truncate at');

	my $json = encode_json({
		map { $_ => { %{ $digest->{$_} }, seen_at => $now } } keys %{$digest}
	});
	cmp_ok(length($blob), '<', length($json), 'the stored baseline is smaller than its JSON form');
	diag('stored bytes=' . length($blob) . ' json bytes=' . length($json));

	my $got = subs::sync_seen_get('peer-a');
	is_deeply($got, {
		map { $_ => { %{ $digest->{$_} }, seen_at => $now } } keys %{$digest}
	}, 'every table, digest and band bucket survives the round trip');

	# --- decode cost: the reconnector does this per peer per pass -------------
	$stored{'peer-json'} = $json;
	my $reps = 3;
	my $t0 = Time::HiRes::time();
	subs::sync_seen_get('peer-a') for 1 .. $reps;
	my $s1_cost = Time::HiRes::time() - $t0;
	$t0 = Time::HiRes::time();
	subs::sync_seen_get('peer-json') for 1 .. $reps;
	my $json_cost = Time::HiRes::time() - $t0;
	cmp_ok($s1_cost, '<', $json_cost * 0.5, 'decoding the S1 baseline is far cheaper than JSON');
	diag(sprintf('decode %d reps: S1=%.4fs JSON=%.4fs', $reps, $s1_cost, $json_cost));

	# --- older rows still read -------------------------------------------------
	my $legacy_json = encode_json({
		mailbox => { count => 1, sum => 2, max => 3, full => 1 },
	});
	$stored{'peer-json-old'} = $legacy_json;
	is_deeply(subs::sync_seen_get('peer-json-old'), {
		mailbox => { count => 1, sum => 2, max => 3, full => 1 },
	}, 'a baseline written as JSON by an older build still reads');

	$stored{'peer-sereal-old'} = encode_sereal({
		notes => { count => 7, sum => 8, max => 9 },
	});
	is_deeply(subs::sync_seen_get('peer-sereal-old'), {
		notes => { count => 7, sum => 8, max => 9 },
	}, 'a baseline written as raw Sereal by an older build still reads');

	$stored{'peer-bad'} = 'not-a-map';
	is_deeply(subs::sync_seen_get('peer-bad'), {}, 'an unreadable baseline is an empty picture');
}

done_testing();
