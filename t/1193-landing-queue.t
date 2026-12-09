# tests-for: lib/JawnOS/Domain/Land.pm lib/JawnOS/Controller/manager_agent_tools.pm lib/JawnOS/Routes/manager_agent_tools.pm lib/JawnOS/Domain/Loader.pm templates/configure/landing_queue.html.ep public/js/manager/configure/16_landing_queue.js
# covers:    The landing queue card reads the ticket directory on the QA nightly machine: counts, live tickets, the last few finished ones, and a history drawer of 50 at a time capped at 1,000. A ticket's binary suite excerpt must never reach the snapshot, and an unchanged queue must not be read twice.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use Encode ();

# The module is a subs-domain file; the test supplies the two clock/home
# helpers the app's domain layer would already have loaded at runtime.
BEGIN {
	no warnings 'redefine';
	*subs::rightNow = sub { time * 1000 } unless defined &subs::rightNow;
	*subs::home = sub {
		my $path = shift;
		$path =~ s{^~}{$ENV{HOME} // ''};
		return $path;
	} unless defined &subs::home;
}

require JawnOS::Domain::Land;

my $queue = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);
my $cache = "$cache_dir/land_queue.json";

sub write_ticket {
	my ($id, %extra) = @_;
	my %ticket = (
		id           => $id,
		branch       => "agent/$id",
		agent        => 'tester',
		box          => 'test',
		reason       => "reason $id",
		state        => 'queued',
		submitted_at => 1000,
		%extra,
	);
	my $raw = encode_json(\%ticket);
	# A real refusal keeps suite output in result.excerpt; put raw bytes there
	# to prove the snapshot never forwards it.
	$raw =~ s/"placeholder"/"\xEA\xD8mw\x87"/;
	open(my $fh, '>:raw', "$queue/$id.json") or die "write $queue/$id.json: $!";
	print $fh $raw;
	close $fh;
	return 1;
}

write_ticket('00000001', state => 'queued',    submitted_at => 1000, reason => 'first');
write_ticket('00000002', state => 'running',   submitted_at => 1100, started_at => 1200, pid => 4242, reason => 'second');
write_ticket('00000003', state => 'landed',    submitted_at => 900,  started_at => 950,  finished_at => 1050);
write_ticket('00000004', state => 'refused',   submitted_at => 800,  started_at => 850,  finished_at => 950,
	result => { excerpt => 'placeholder' }, reason => 'red suite');
write_ticket('00000005', state => 'superseded', submitted_at => 700, finished_at => 800);
write_ticket('00000006', state => 'blocked',   submitted_at => 600,  finished_at => 700);
for my $n (10 .. 69) {
	write_ticket(sprintf('%08d', $n), state => 'landed',
		submitted_at => 2000 + $n, started_at => 2100 + $n, finished_at => 2200 + $n);
}

my $snap = &subs::land_queue_build($queue);
ok($snap->{'ok'}, 'the snapshot builds');
ok($snap->{'generated_at'} > 1_000_000_000 && $snap->{'generated_at'} < 10_000_000_000,
  'generated_at is epoch seconds, not milliseconds');
is($snap->{'counts'}{'queued'}, 1, 'one queued ticket');
is($snap->{'counts'}{'running'}, 1, 'one running ticket');
is($snap->{'counts'}{'landed'}, 61, 'the landed history is counted');
is($snap->{'counts'}{'refused'}, 1, 'one refused ticket');
is($snap->{'counts'}{'superseded'}, 1, 'one superseded ticket');
is($snap->{'counts'}{'blocked'}, 1, 'one blocked ticket');
is($snap->{'total'}, 66, 'every ticket is in the history');

is(scalar @{ $snap->{'live'} }, 2, 'two live tickets');
is($snap->{'live'}[0]{'id'}, '00000001', 'the queue is ordered by submission');
is($snap->{'live'}[0]{'position'}, 1, 'the first live ticket is at position 1');
is($snap->{'live'}[1]{'position'}, 2, 'the running ticket is at position 2');
is($snap->{'live'}[1]{'pid'}, 4242, 'a running ticket keeps its pid');

ok(!exists $snap->{'history'}[0]{'result'}, 'no result is carried into the view');
ok(!exists $snap->{'history'}[0]{'excerpt'}, 'no excerpt is carried into the view');
my $encoded = eval { encode_json($snap) };
ok(defined $encoded && length $encoded, 'the snapshot encodes as valid JSON despite a binary excerpt')
	or diag($@);

my $page = &subs::land_queue_history($snap, limit => 50);
is(scalar @{ $page->{'history'} }, 50, 'history shows 50 at a time');
is($page->{'history_total'}, 66, 'history reports its total');
is($page->{'history_limit'}, 50, 'the page size is explicit');
is($page->{'history_offset'}, 0, 'the first page starts at zero');
is($page->{'history_next'}, 50, 'the next page starts at 50');

my $rest = &subs::land_queue_history($snap, offset => 50, limit => 50);
is(scalar @{ $rest->{'history'} }, 16, 'the last page holds the remainder');
ok(!defined $rest->{'history_next'}, 'there is no page after the last one');

my $capped = &subs::land_queue_history($snap, limit => 5000);
is($capped->{'history_limit'}, 1000, 'a request is capped at the 1,000 splice');
is(scalar @{ $capped->{'history'} }, 66, 'the splice still returns every ticket under 1,000');

my $window = &subs::land_queue_history($snap, start => 1000, end => 1100);
is($window->{'history_total'}, 1, 'a From/To range narrows by the ticket start time');
is($window->{'history'}[0]{'id'}, '00000001', 'the range keeps the ticket inside it');

my $clean = &subs::land_queue_text("\xEA\xD8mw\nline\x00");
ok(length $clean, 'a binary string becomes text');
my $bytes = eval { Encode::encode('UTF-8', $clean, Encode::FB_CROAK()) };
ok(defined $bytes, 'the cleaned text is valid UTF-8') or diag($@);
unlike($clean, qr/[\x00\n]/, 'controls and newlines are gone');

my $sig = &subs::land_queue_signature($snap);
write_ticket('00000070', state => 'queued', submitted_at => 3000);
my $sig2 = &subs::land_queue_signature(&subs::land_queue_build($queue));
isnt($sig, $sig2, 'the signature changes when a ticket arrives');

my $cached = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
ok(-e $cache, 'the snapshot is written to its cache');
my $read = &subs::land_queue_cache_read($cache);
is($read->{'signature'}, &subs::land_queue_signature($cached), 'the cache carries the signature');
ok($read->{'generated_at'} > 1_000_000_000 && $read->{'generated_at'} < 10_000_000_000,
  'the cache timestamp is epoch seconds');
is($read->{'snapshot'}{'counts'}{'queued'}, 2, 'the cache carries the snapshot');

my $again = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
is($again->{'counts'}{'queued'}, 2, 'an unchanged queue is reused from the cache');

sleep 1;
write_ticket('00000071', state => 'landed', submitted_at => 3100, finished_at => 3200);
my $moved = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
is($moved->{'counts'}{'landed'}, 62, 'a changed directory is read again');

my $routes = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_agent_tools.pm");
like($routes, qr/\[86208,\s*'get',\s*'\/manager\/agent_tools\/landing_queue',\s*'action_86208'\]/,
	'the landing queue route is registered');
my $template = read_file("$FindBin::Bin/../templates/configure/landing_queue.html.ep");
like($template, qr/id="landing_queue_live"/, 'the card has a live list');
like($template, qr/id="landing_queue_history"/, 'the card has a history drawer');

done_testing();
