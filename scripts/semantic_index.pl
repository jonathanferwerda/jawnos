#!/usr/bin/perl
# semantic_index.pl - the local vector index over the help catalogue.
#
#   perl scripts/semantic_index.pl --build [--dim N] [--path FILE]
#   perl scripts/semantic_index.pl --build --index-backend ollama [--batch N]
#       [--build-timeout SECONDS] [--no-learned] [--path FILE]
#   perl scripts/semantic_index.pl --if-stale [--dim N] [--path FILE]
#   perl scripts/semantic_index.pl --query "sold a tablet for $275" [--scope]
#   perl scripts/semantic_index.pl --report [--json]
#
# A build with no --index-backend keeps the current index's backend and model:
# a bare --build of an ollama index stays ollama instead of being silently
# replaced by a hashed one. --index-backend hashed forces a hashed rebuild.
#
# The lexical matcher in VoiceFunnel.pm is precise when the words overlap a
# topic and silent when they paraphrase. This index is the fallback: every help
# topic becomes a weighted bag of words, hashed into a fixed-width vector, and a
# query is ranked by cosine. It uses PDL for the matrix product when PDL is
# installed and the same arithmetic in pure Perl otherwise.
#
# The index is machine-local and derived (run/semantic_index.json). --build
# writes it; --if-stale rebuilds only when the catalogue text changed; the
# Guide and the voice read it lazily on a lexical miss and never build on a hot
# turn. A missing index is not an error - it just means no semantic fallback.
# A model build is incremental: it reads the index beside --path as its cache and
# re-embeds only the documents whose text (or whose backend/model) changed.
#
# Read-only except for the index file: it never opens the database, never calls
# a model, and never writes a setting.
use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use lib "$Bin/../lib";
use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $ROOT = File::Spec->rel2abs("$Bin/..");

my ($build, $if_stale, $query, $report, $scope, $json, $path, $dim, $limit, $threshold, $margin, $backend, $index_backend, $model, $batch, $build_timeout, $learned, $help);
$learned = 1;

sub _print_json {
	my ($value) = @_;
	print JSON::PP->new->canonical->pretty->encode($value);
	return;
}

# A build with no --index-backend keeps the current index's kind rather than
# silently replacing a model index with a hashed one. An explicit
# --index-backend wins, so --index-backend hashed is the way to force it.
sub _inherit_index_kind {
	my ($current, $wanted_backend, $wanted_model) = @_;
	my ($backend, $model) = ($wanted_backend, $wanted_model);
	if (!defined $backend || !length $backend) {
		my $b = ref $current eq 'HASH' ? ($current->{'backend'} // '') : '';
		$backend = $b if length $b;
	}
	if (!defined $model || !length $model) {
		my $m = ref $current eq 'HASH' ? ($current->{'model'} // '') : '';
		$model = $m if length $m;
	}
	return ($backend, $model);
}

# The index file's own backend/model, even when semantic_load ignores it
# because its version is older. A version bump must not downgrade a model index.
sub _read_index_kind {
	my ($path) = @_;
	my $file = subs::semantic_index_path($path);
	return undef unless defined $file && length $file && -f $file;
	my $raw = eval {
		open(my $fh, '<', $file) or die "read $file: $!";
		local $/;
		my $text = <$fh>;
		close $fh;
		$text;
	};
	return undef unless defined $raw;
	my $index = eval { JSON::PP->new->utf8->decode($raw) };
	return ref $index eq 'HASH'
		? { backend => ($index->{'backend'} // ''), model => ($index->{'model'} // '') }
		: undef;
}

sub _build_index {
	my %opts;
	$opts{'path'} = $path if defined $path && length $path;
	$opts{'dim'} = $dim if defined $dim && $dim > 0;
	# Read the index before it is replaced, so a build that names no backend
	# keeps the backend and model it already has. An older-version file is
	# still read for its kind, even though it cannot be reused as a cache.
	my $current = subs::semantic_load($path);
	$current = _read_index_kind($path) unless ref $current eq 'HASH';
	my ($build_backend, $build_model) = _inherit_index_kind(
		$current, $index_backend, $model);
	$opts{'backend'} = $build_backend if defined $build_backend && length $build_backend;
	$opts{'model'} = $build_model if defined $build_model && length $build_model;
	$opts{'batch'} = $batch if defined $batch && $batch > 0;
	$opts{'request_timeout'} = $build_timeout if defined $build_timeout && $build_timeout > 0;
	$opts{'learned'} = $learned ? 1 : 0;
	my $result = subs::semantic_build(\%opts);
	if ($json) { _print_json($result); return $result; }
	if (!$result->{'ok'}) {
		print STDERR 'semantic_index: build failed: ' . ($result->{'error'} // 'unknown') . "\n";
		return $result;
	}
	printf "built %d topics x %d dims at %s (%s%s, %.1f KB, pdl %s)\n",
		$result->{'count'}, $result->{'dim'}, $result->{'path'},
		$result->{'backend'}, (defined $result->{'model'} && length $result->{'model'} ? ':' . $result->{'model'} : ''),
		($result->{'bytes'} // 0) / 1024,
		$result->{'pdl'} ? 'yes' : 'no';
	return $result;
}

sub main {
	chdir $ROOT or die "semantic_index: cannot enter $ROOT: $!\n";

	GetOptions(
		'build'     => \$build,
		'if-stale'  => \$if_stale,
		'query=s'   => \$query,
		'report'    => \$report,
		'scope'     => \$scope,
		'json'      => \$json,
		'path=s'    => \$path,
		'dim=i'     => \$dim,
		'limit=i'   => \$limit,
		'threshold=f' => \$threshold,
		'margin=f'  => \$margin,
		'backend=s' => \$backend,
		'index-backend=s' => \$index_backend,
		'model=s'   => \$model,
		'batch=i'   => \$batch,
		'build-timeout=i' => \$build_timeout,
		'learned!'  => \$learned,
		'help|h'    => \$help,
	) or die "semantic_index: bad options\n";

	if ($help || !($build || $if_stale || defined $query || $report)) {
		print <<'USAGE';
semantic_index.pl - build and query the local help vector index

  --build            build the index from the help catalogue
  --if-stale         build only when the catalogue's text changed
  --query TEXT       rank the topics for TEXT
  --scope            with --query, print the scope the Guide would use
  --report           print the index metadata
  --json             machine-readable output
  --path FILE        a different index file (default run/semantic_index.json)
  --dim N            vector width for a hashed build (default 512, 64..4096)
  --index-backend N  hashed or ollama for a build; absent keeps the current
                     index's backend (a bare --build of an ollama index stays
                     ollama). Use --index-backend hashed to force hashed.
  --model NAME       the embedding model for ollama; absent keeps the current
                     index's model (default nomic-embed-text)
  --batch N          texts per embedding request for a model build (default 32)
  --build-timeout N  seconds one embedding request may take (default 300)
  --learned          fold successful Guide turns in (default); --no-learned out
  --limit N          how many query matches to print (default 5)
  --threshold F      minimum cosine for --scope (default 0.04)
  --margin F         minimum lead over second place for --scope (default 0.005)
  --backend NAME     pdl or pure for a hashed query (default: the best available)
USAGE
		return $help ? 0 : 2;
	}

	# Load the same modules the app uses. help.pl wants the tool registry first;
	# the Key module supplies the machine-local runtime_dir for the default path.
	$subs::install_dir = $ROOT;
	require "$ROOT/perl/gb/03_engines_and_tools.pl";
	require "$ROOT/perl/help.pl";
	require "$ROOT/lib/JawnOS/Domain/Key.pm";
	require "$ROOT/lib/JawnOS/Domain/VoiceFunnel.pm";
	require "$ROOT/lib/JawnOS/Domain/Semantic.pm";
	# The model backend calls the AI domain's embedding helper. It lives behind
	# the domain loader, so preload it (and the helpers it calls) here; a hashed
	# build never touches Ai2.pm.
	require "$ROOT/lib/JawnOS/Domain/Loader.pm";
	subs::preload($_) for qw(ai_embedding_texts ai_key_settings settings_grabber suds_grabber note_decrypter);

	if ($build || $if_stale) {
		if ($if_stale && !$build) {
			my %opts;
			$opts{'path'} = $path if defined $path && length $path;
			$opts{'learned'} = $learned ? 1 : 0;
			if (!subs::semantic_index_stale(\%opts)) {
				if ($json) { _print_json({ ok => 1, stale => 0, path => subs::semantic_index_path($path) }); }
				else { print 'semantic index is current' . "\n"; }
				return 0;
			}
		}
		my $result = _build_index();
		return $result->{'ok'} ? 0 : 1;
	}

	if ($report) {
		my $index = subs::semantic_load($path);
		my $pdl = subs::semantic_pdl_available();
		if (!$index) {
			my $missing = { ok => 0, error => 'no semantic index', path => subs::semantic_index_path($path), pdl => $pdl ? 1 : 0 };
			if ($json) { _print_json($missing); }
			else { print 'no semantic index at ' . $missing->{'path'} . ' (build it with --build)' . "\n"; }
			return 1;
		}
		my $report = {
			ok => 1,
			path => subs::semantic_index_path($path),
			version => $index->{'version'},
			dim => $index->{'dim'},
			count => scalar @{ $index->{'docs'} || [] },
			backend => $index->{'backend'},
			model => $index->{'model'},
			pdl_built => $index->{'pdl'} ? 1 : 0,
			pdl_available => $pdl ? 1 : 0,
			source_hash => $index->{'source_hash'},
			built_at => $index->{'built_at'},
			stale => subs::semantic_index_stale({ path => $path, learned => $learned }) ? 1 : 0,
		};
		if ($json) { _print_json($report); }
		else {
			printf "path: %s\nversion: %s\ndim: %s\ntopics: %s\nbuilt by: %s%s (pdl %s; pdl now %s)\nsource: %s\nbuilt: %s\nstale: %s\n",
				$report->{'path'}, $report->{'version'}, $report->{'dim'},
				$report->{'count'}, $report->{'backend'},
				(defined $report->{'model'} && length $report->{'model'} ? ':' . $report->{'model'} : ''),
				$report->{'pdl_built'} ? 'yes' : 'no',
				$report->{'pdl_available'} ? 'yes' : 'no',
				$report->{'source_hash'} // '',
				$report->{'built_at'} // '',
				$report->{'stale'} ? 'yes' : 'no';
		}
		return 0;
	}

	if (defined $query) {
		my %opts;
		$opts{'path'} = $path if defined $path && length $path;
		$opts{'limit'} = $limit if defined $limit && $limit > 0;
		$opts{'backend'} = $backend if defined $backend && length $backend;
		$opts{'threshold'} = $threshold if defined $threshold;
		$opts{'margin'} = $margin if defined $margin;
		my $result = $scope ? subs::semantic_scope($query, \%opts) : subs::semantic_query($query, \%opts);
		if ($json) { _print_json($result); return $result->{'ok'} ? 0 : 1; }
		if (!$result->{'ok'}) {
			if ($result->{'ambiguous'}) { print "ambiguous; no semantic scope\n"; return 2; }
			print STDERR 'semantic_index: ' . ($result->{'error'} // 'no match') . "\n";
			return 1;
		}
		if ($scope) {
			printf "scope: %s (app %s) by %s, score %.3f\n",
				$result->{'title'} // $result->{'id'} // '?', $result->{'app'} // '?',
				$result->{'why'} // 'semantic', $result->{'score'} // 0;
			return 0;
		}
		printf "backend: %s, dim %d\n", $result->{'backend'} // '?', $result->{'dim'} // 0;
		foreach my $match (@{ $result->{'matches'} || [] }) {
			printf "  %.3f  %-24s %-20s %s\n",
				$match->{'score'} // 0, $match->{'id'} // '', $match->{'app'} // '',
				$match->{'title'} // '';
		}
		return 0;
	}

	return 0;
}

exit(main()) unless caller;

1;
