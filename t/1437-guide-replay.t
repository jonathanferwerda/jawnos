# tests-for: qa/guide-replay/bench.pl qa/guide-replay/fixture.json qa/guide-replay/README.md
# covers:    the Guide replay harness: the fixture is valid, every expected verb
#           is one of the twelve, every expected app/do is named, and both the
#           offline self-test and the fixture replay pass without a database or
#           a model.

use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;
use JSON::PP ();
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $fixture = "$root/qa/guide-replay/fixture.json";
my $raw = read_file($fixture);
my $data = eval { JSON::PP->new->utf8->decode($raw) };
ok(ref $data eq 'HASH', 'the replay fixture is a JSON object');

my @rows = @{ ref $data->{'rows'} eq 'ARRAY' ? $data->{'rows'} : [] };
ok(scalar(@rows) >= 20, 'the fixture has at least 20 questions');

my %verbs = map { $_ => 1 } qw(answer ask search read act plan create update delete undo promote discard);
my @bad_verb = grep {
	ref $_ eq 'HASH' && !$verbs{ $_->{'expect'}{'verb'} // '' }
} @rows;
is(scalar(@bad_verb), 0, 'every expected verb is one of the twelve');

my @bad_record = grep {
	ref $_ eq 'HASH'
		&& do {
			my $ev = $_->{'expect'}{'verb'} // '';
			($ev eq 'create' || $ev eq 'update' || $ev eq 'delete')
				&& !length($_->{'expect'}{'app'} // '');
		}
} @rows;
is(scalar(@bad_record), 0, 'every expected create/update/delete names an app');

my @bad_shape = grep {
	ref $_ eq 'HASH'
		&& (($_->{'expect'}{'verb'} // '') eq 'act')
		&& !(length($_->{'expect'}{'app'} // '') && length($_->{'expect'}{'do'} // ''))
} @rows;
is(scalar(@bad_shape), 0, 'every expected act names an app and a do');

for my $mode (qw(--self-test --fixture)) {
	my $out = qx{$^X -I$root/lib $root/qa/guide-replay/bench.pl $mode 2>&1};
	my $rc = $? >> 8;
	is($rc, 0, "guide-replay $mode exits 0");
	if ($mode eq '--self-test') {
		like($out, qr/self-test ok/, 'and reports self-test ok');
	}
	else {
		like($out, qr/Normalize: \d+\/\d+ pass/, 'and checks the normalization');
		like($out, qr/Candidates \(memory=0\)/, 'and scores the candidates');
	}
	diag($out) unless $rc == 0;
}

done_testing();
