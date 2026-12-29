#!/usr/bin/perl

# Inventory every direct SQLite call site for the jawnql migration
# (docs/jawnql.md slice 0 and the "Call-site breadth" risk).
#
#   perl scripts/jawnql_sites.pl                       # summary
#   perl scripts/jawnql_sites.pl --json                # full machine inventory
#   perl scripts/jawnql_sites.pl --summary             # markdown table block
#   perl scripts/jawnql_sites.pl --update-doc docs/jawnql-sites.md
#   perl scripts/jawnql_sites.pl --check-doc docs/jawnql-sites.md
#   perl scripts/jawnql_sites.pl --write-fixture t/fixtures/jawnql-sites.json
#   perl scripts/jawnql_sites.pl --root DIR [--root DIR ...]
#
# What it scans, outside tests: perl/, lib/, scripts/, desktop/ and cgi/ when
# present. A "direct SQLite" site is a file with a Perl DBI/DBD::SQLite
# connection, a Mojo::SQLite use or ->new, or a Python sqlite3 import/connect.
# The sanctioned seam - subs::database_grabber in lib/JawnOS/Domain/Key.pm - is
# marked as the helper, not a site to rewrite. Separately it records sqlite3
# CLI invocations (commands, helper variables, tool checks and paths) and the
# Minion/queue SQLite files (minion.db, coding-queue.db, Minion->new).
#
# The doc's summary table and t/fixtures/jawnql-sites.json are pinned to this
# scan: add a SQLite call site and the test asks you to re-record them.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find ();
use File::Spec;
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $ROOT = abs_path("$FindBin::Bin/..");

my @DEFAULT_ROOTS = qw(perl lib scripts desktop cgi);

# Text files we never scan: binary blobs and assets.
my %SKIP_EXT = map { $_ => 1 } qw(
	png jpg jpeg webp gif ico bmp woff woff2 ttf otf eot
	so a o dll dylib exe db sqlite sqlite3 bin dat
	pdf zip gz tgz bz2 xz zst tar rar 7z mp3 ogg wav flac mp4
	webm mov avi mkv svg map lock
);

my %DOC_EXT = map { $_ => 1 } qw(md markdown txt rst);

my %DIRECT_KINDS = map { $_ => 1 } qw(dbi mojo_sqlite python_sqlite);
my %CLI_KINDS    = map { $_ => 1 } qw(sqlite3_cli sqlite3_cli_check sqlite3_cli_path sqlite3_cli_helper);
my %MINION_KINDS = map { $_ => 1 } qw(minion);

my %LINE_RE = (
	dbi           => qr/\b(?:use\s+DBI\b|require\s+DBI\b|DBD::SQLite|DBI->connect)/,
	mojo_sqlite   => qr/Mojo::SQLite/,
	python_sqlite => qr/^\s*(?:import\s+sqlite3\b|from\s+sqlite3\s+import\b)|sqlite3\.connect/,
	minion        => qr/minion\.db|coding-queue\.db|Minion->new/,
);
my $MOJO_CONNECT_RE = qr/Mojo::SQLite(?:::\w+)?->new\b/;

my $HELPER_PATH = 'lib/JawnOS/Domain/Key.pm';
my $MAX_LINES_PER_FILE = 25;
my $MAX_TEXT = 160;

my ($opt_json, $opt_summary, $opt_update_doc, $opt_check_doc, $opt_fixture, @opt_roots, $opt_help);

GetOptions(
	'json'            => \$opt_json,
	'summary'         => \$opt_summary,
	'update-doc=s'    => \$opt_update_doc,
	'check-doc=s'     => \$opt_check_doc,
	'write-fixture=s' => \$opt_fixture,
	'root=s@'         => \@opt_roots,
	'help'            => \$opt_help,
) or usage(2);

usage(0) if $opt_help;

my $inv = scan_tree(\@opt_roots);

if ($opt_update_doc || $opt_check_doc) {
	my $file = $opt_update_doc // $opt_check_doc;
	my @blocks = (
		[ summary => summary_markdown($inv) ],
		[ details => details_markdown($inv) ],
	);
	my $path = File::Spec->rel2abs($file);
	my $text = read_text($path);
	die "jawnql_sites.pl: $file does not exist\n" unless defined $text;
	my $stale = 0;
	for my $spec (@blocks) {
		my ($name, $block) = @$spec;
		$block =~ s/\n\z//;
		my $re = qr/(<!-- jawnql-sites:$name:start -->\n)(.*?)(<!-- jawnql-sites:$name:end -->)/s;
		die "jawnql_sites.pl: $file has no jawnql-sites:$name markers\n" unless $text =~ $re;
		if ($opt_update_doc) {
			$text =~ s/$re/$1 . $block . "\n" . $3/e;
			next;
		}
		$stale = 1 if $2 ne "$block\n";
	}
	if ($opt_update_doc) {
		write_text($path, $text);
		print "updated $file\n";
		exit 0;
	}
	if (!$stale) {
		print "$file matches the inventory\n";
		exit 0;
	}
	print STDERR "jawnql_sites.pl: $file inventory blocks are stale; run perl scripts/jawnql_sites.pl --update-doc $file\n";
	exit 1;
}

if ($opt_fixture) {
	my $path = File::Spec->rel2abs($opt_fixture);
	write_text($path, encode_json_canonical($inv));
	print "wrote $opt_fixture\n";
	exit 0;
}

if ($opt_json) {
	print encode_json_canonical($inv);
	exit 0;
}

if ($opt_summary) {
	print summary_markdown($inv);
	exit 0;
}

print human_summary($inv);
exit 0;

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print $fh <<'USAGE';
usage: perl scripts/jawnql_sites.pl [--json] [--summary] [--root DIR ...]
       perl scripts/jawnql_sites.pl --update-doc docs/jawnql-sites.md
       perl scripts/jawnql_sites.pl --check-doc docs/jawnql-sites.md
       perl scripts/jawnql_sites.pl --write-fixture t/fixtures/jawnql-sites.json

  --json              print the full inventory as JSON
  --summary           print the markdown summary table
  --update-doc FILE   rewrite the summary block inside FILE
  --check-doc FILE    exit 1 when FILE's summary block is stale
  --write-fixture F   write the JSON inventory to F
  --root DIR          scan DIR instead of the default repo roots (repeatable)
USAGE
	exit $code;
}

sub read_text {
	my ($path) = @_;
	return undef unless -f $path;
	open my $fh, '<', $path or return undef;
	binmode $fh;
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

sub read_bytes_text {
	my ($path) = @_;
	my $size = -s $path;
	return undef if !defined $size || $size > 5_000_000;
	my $text = read_text($path);
	return undef unless defined $text;
	return undef if index($text, "\0") >= 0;
	return $text;
}

sub write_text {
	my ($path, $text) = @_;
	open my $fh, '>', $path or die "jawnql_sites.pl: cannot write $path: $!\n";
	binmode $fh;
	print $fh $text;
	close $fh or die "jawnql_sites.pl: cannot close $path: $!\n";
}

sub encode_json_canonical {
	my ($data) = @_;
	return JSON::PP->new->canonical->pretty->utf8->encode($data) . "\n";
}

sub scan_tree {
	my ($root_args) = @_;

	my @roots;
	if ($root_args && @$root_args) {
		for my $given (@$root_args) {
			my $dir = abs_path($given) // $given;
			next unless -d $dir;
			my @parts = grep { length } File::Spec->splitdir($dir);
			my $name = $parts[-1] // $given;
			push @roots, { name => $name, dir => $dir };
		}
	}
	else {
		for my $name (@DEFAULT_ROOTS) {
			my $dir = "$ROOT/$name";
			push @roots, { name => $name, dir => $dir } if -d $dir;
		}
	}

	my ($total_scanned, $cli_total, $cli_files_total, $minion_files_total, $direct_total, $actual_direct_total) = (0, 0, 0, 0, 0, 0);
	my (%files, %kind_files, %kind_lines, %area_out, %direct_by_area, @cli, @minion);

	for my $root (@roots) {
		my $area = $root->{name};
		my $dir  = $root->{dir};
		my @paths;
		File::Find::find({
			no_chdir => 1,
			wanted   => sub {
				my $path = $File::Find::name;
				return unless -f $path;
				my $rel = File::Spec->abs2rel($path, $dir);
				$rel =~ s{\\}{/}g;
				return if $rel eq 'jawnql_sites.pl';
				return if $area eq 'scripts' && $rel =~ m{^jawnql_.*\.pl$};
				return if $rel =~ m{(?:^|/)(?:\.git|node_modules|tests?|__pycache__|\.pio)(?:/|$)};
				return if $rel =~ m{\.(?:db|sqlite|sqlite3)(?:-wal|-shm)?$}i;
				return if ($rel =~ /\.([A-Za-z0-9]+)$/) && $SKIP_EXT{ lc $1 };
				push @paths, [ $path, $rel ];
			},
		}, $dir);

		my $stats = {
			files_scanned       => 0,
			site_files          => 0,
			direct_files        => 0,
			actual_direct_files => 0,
			cli_files           => 0,
			cli_sites           => 0,
			minion_files        => 0,
			kinds               => {},
		};

		for my $pair (sort { $a->[1] cmp $b->[1] } @paths) {
			my ($path, $rel_in) = @$pair;
			my $ext = ($rel_in =~ /\.([A-Za-z0-9]+)$/) ? lc $1 : '';
			my $rel = "$area/$rel_in";
			my $text = read_bytes_text($path);
			next unless defined $text;
			$total_scanned++;
			$stats->{files_scanned}++;

			# Quick literal gate: the per-line matcher only sees files that could hold
			# any of the tokens (DBI, SQLite/Mojo::SQLite, sqlite3, Minion).
			next unless index($text, 'DBI') >= 0
				|| index($text, 'SQLite') >= 0
				|| index($text, 'sqlite') >= 0
				|| index($text, 'Minion') >= 0
				|| index($text, 'minion') >= 0
				|| index($text, 'coding-queue') >= 0;

			my $is_doc       = $DOC_EXT{$ext} ? 1 : 0;
			my $is_help      = ($area eq 'perl' && $rel_in =~ m{^help/}) ? 1 : 0;
			my $is_generated = ($ext eq 'jawncode' || ($area eq 'perl' && $rel_in =~ m{^gb/})) ? 1 : 0;
			my $is_helper    = ($rel eq $HELPER_PATH) ? 1 : 0;
			my $is_source    = ($ext =~ m{^(?:pl|pm|t|py|p6|raku)$} || $text =~ m{\A#!.*(?:perl|python)}i) ? 1 : 0;

			my @lines = split /\n/, $text, -1;
			my %file_kind_lines;
			my %actual_kinds;
			my %actual_direct;
			my %actual_line_counts;
			my @records;
			my ($file_cli, $file_minion) = (0, 0);

			for my $i (0 .. $#lines) {
				my $raw = $lines[$i];
				my $dash = $raw;
				$dash =~ s/^\s+//;
				$dash =~ s/\s+$//;
				next unless length $dash;
				my $comment = ($dash =~ m{^(?:#|//|--|\*|<!--)}) ? 1 : 0;

				my @kinds;
				for my $kind (qw(dbi mojo_sqlite python_sqlite minion)) {
					if ($raw =~ $LINE_RE{$kind}) {
						push @kinds, $kind;
						push @kinds, 'mojo_sqlite_connect' if $kind eq 'mojo_sqlite' && $raw =~ $MOJO_CONNECT_RE;
					}
				}

				my $cli_kind;
				if (!$comment && !$is_doc && !$is_help && !$is_generated) {
					if ($raw =~ qr/(?:\$\(\s*|(?:^|[`'"\$;&|])\s*)sqlite3\s/) {
						$cli_kind = 'sqlite3_cli';
					}
					elsif ($raw =~ qr/\bcommand\s+-v\s+sqlite3\b/) {
						$cli_kind = 'sqlite3_cli_check';
					}
					elsif ($raw =~ qr{files/usr/bin/sqlite3\b}) {
						$cli_kind = 'sqlite3_cli_path';
					}
					elsif ($raw =~ qr/\b(?:host_sqlite3|\$sqlite3)\b/) {
						$cli_kind = 'sqlite3_cli_helper';
					}
				}
				push @kinds, $cli_kind if $cli_kind;
				push @kinds, 'sqlite3_mention' if !$cli_kind && $raw =~ /\bsqlite3\b/;

				next unless @kinds;

				my %seen;
				my @ukinds = grep { !$seen{$_}++ } @kinds;
				for my $kind (@ukinds) {
					$file_kind_lines{$kind}++;
				}
				if (!$comment) {
					$actual_kinds{$_} = 1 for @ukinds;
					$actual_line_counts{$_}++ for @ukinds;
					$actual_direct{$_} = 1 for grep { $DIRECT_KINDS{$_} } @ukinds;
				}
				$file_cli = 1 if $cli_kind;
				$file_minion = 1 if grep { $MINION_KINDS{$_} } @ukinds;

				if (@records < $MAX_LINES_PER_FILE) {
					push @records, {
						line    => $i + 1,
						kind    => join(',', @ukinds),
						comment => $comment ? 1 : 0,
						text    => substr($dash, 0, $MAX_TEXT),
					};
				}

				if ($cli_kind) {
					$stats->{cli_sites}++;
					$cli_total++;
					push @cli, {
						path => $rel, area => $area, line => $i + 1,
						kind => $cli_kind, text => substr($dash, 0, $MAX_TEXT),
					};
				}
				if (grep { $MINION_KINDS{$_} } @ukinds) {
					push @minion, {
						path => $rel, area => $area, line => $i + 1,
						text => substr($dash, 0, $MAX_TEXT),
					};
				}
			}

			next unless %file_kind_lines;

			my @fk = sort keys %file_kind_lines;
			for my $k (@fk) {
				$kind_files{$k} = ($kind_files{$k} // 0) + 1;
				$kind_lines{$k} = ($kind_lines{$k} // 0) + $file_kind_lines{$k};
				$stats->{kinds}{$k} = ($stats->{kinds}{$k} // 0) + 1;
			}

			my $has_direct = grep { $DIRECT_KINDS{$_} } @fk;
			my $has_actual_direct = scalar keys %actual_direct;
			$stats->{site_files}++;
			if ($has_direct && !$is_doc && $is_source) {
				$stats->{direct_files}++;
				$direct_by_area{$area}++;
				$direct_total++;
			}
			if ($has_actual_direct) {
				$stats->{actual_direct_files}++;
				$actual_direct_total++;
			}
			if ($file_cli) {
				$stats->{cli_files}++;
				$cli_files_total++;
			}
			if ($file_minion) {
				$stats->{minion_files}++;
				$minion_files_total++;
			}

			$files{$rel} = {
				path       => $rel,
				area       => $area,
				doc        => $is_doc,
				help       => $is_help,
				generated  => $is_generated,
				helper     => $is_helper,
				source     => $is_source,
				kinds      => \@fk,
				actual_kinds => [ sort keys %actual_kinds ],
				line_counts => \%file_kind_lines,
				actual_line_counts => \%actual_line_counts,
				lines      => \@records,
			};
		}

		$area_out{$area} = $stats;
	}

	my %by_area_sorted;
	$by_area_sorted{$_} = $area_out{$_} for sort { area_order($a) <=> area_order($b) || $a cmp $b } keys %area_out;
	my %direct_sorted;
	for my $area (keys %area_out) {
		$direct_sorted{$area} = $direct_by_area{$area} // 0;
	}
	my %direct_by_order;
	$direct_by_order{$_} = $direct_sorted{$_} for sort { area_order($a) <=> area_order($b) || $a cmp $b } keys %direct_sorted;

	return {
		schema => 1,
		tool   => 'scripts/jawnql_sites.pl',
		roots  => [ map { $_->{name} } @roots ],
		summary => {
			files_scanned       => $total_scanned,
			site_files          => scalar(keys %files),
			direct_total        => $direct_total,
			actual_direct_files => $actual_direct_total,
			direct_by_area      => \%direct_by_order,
			cli_sites           => $cli_total,
			cli_files           => $cli_files_total,
			minion_files        => $minion_files_total,
			kinds               => {
				map {
					$_ => {
						files => $kind_files{$_} // 0,
						lines => $kind_lines{$_} // 0,
					}
				} sort keys %kind_files
			},
			by_area           => \%by_area_sorted,
			sanctioned_helper => "$HELPER_PATH (subs::database_grabber)",
		},
		files  => [ map { $files{$_} } sort keys %files ],
		cli    => [ sort { $a->{path} cmp $b->{path} || $a->{line} <=> $b->{line} || $a->{kind} cmp $b->{kind} } @cli ],
		minion => [ sort { $a->{path} cmp $b->{path} || $a->{line} <=> $b->{line} } @minion ],
	};
}

sub area_order {
	my ($name) = @_;
	my %idx;
	$idx{$DEFAULT_ROOTS[$_]} = $_ for 0 .. $#DEFAULT_ROOTS;
	return $idx{$name} // 99;
}

sub summary_markdown {
	my ($inv) = @_;
	my @areas = @{ $inv->{roots} };
	my $s = $inv->{summary};
	my $out = '';

	$out .= "| Area | Scanned | Direct SQLite files | DBI / DBD::SQLite | Mojo::SQLite | Python sqlite3 | `sqlite3` CLI sites | Minion/queue |\n";
	$out .= "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n";
	my %tot;
	for my $area (@areas) {
		my $a = $s->{by_area}{$area} or next;
		my $k = $a->{kinds} || {};
		for my $kind (keys %$k) { $tot{$kind} += $k->{$kind} // 0; }
		$out .= '| ' . join(' | ',
			$area,
			$a->{files_scanned} // 0,
			$a->{direct_files} // 0,
			$k->{dbi} // 0,
			$k->{mojo_sqlite} // 0,
			$k->{python_sqlite} // 0,
			$a->{cli_sites} // 0,
			$a->{minion_files} // 0,
		) . " |\n";
	}
	$out .= '| ' . join(' | ',
		'**total**',
		'**' . ($s->{files_scanned} // 0) . '**',
		'**' . ($s->{direct_total} // 0) . '**',
		'**' . ($tot{dbi} // 0) . '**',
		'**' . ($tot{mojo_sqlite} // 0) . '**',
		'**' . ($tot{python_sqlite} // 0) . '**',
		'**' . ($s->{cli_sites} // 0) . '**',
		'**' . ($s->{minion_files} // 0) . '**',
	) . " |\n";
	return $out;
}

sub md_escape {
	my ($s) = @_;
	$s =~ s/\|/\\|/g;
	return $s;
}

sub details_markdown {
	my ($inv) = @_;
	my @files = grep { $_->{source} && !$_->{doc} } @{ $inv->{files} };
	my @direct = grep {
		my $f = $_;
		grep { $DIRECT_KINDS{$_} } @{ $f->{kinds} }
	} @files;
	my $out = '';

	$out .= "### Direct SQLite files (per file)\n\n";
	$out .= "The keyword inventory reproduces the roadmap baseline: "
		. scalar(@direct) . " Perl/Python source files. A file marked "
		. "`(mention only)` carries the name in a comment; `scripts/jawnql_*.pl` "
		. "is the migration tooling itself and is not counted.\n\n";
	$out .= "| Area | File | Kinds | Direct code lines |\n| --- | --- | --- | ---: |\n";
	for my $f (sort { area_order($a->{area}) <=> area_order($b->{area}) || $a->{path} cmp $b->{path} } @direct) {
		my $count = 0;
		$count += ($f->{actual_line_counts}{$_} // 0) for grep { $DIRECT_KINDS{$_} } keys %{ $f->{actual_line_counts} || {} };
		my $lines = $count ? $count : '(mention only)';
		$out .= '| ' . join(' | ',
			$f->{area},
			md_escape($f->{path}),
			join(', ', map { md_escape($_) } @{ $f->{kinds} }),
			$lines,
		) . " |\n";
	}

	my %cli;
	for my $c (@{ $inv->{cli} }) {
		$cli{ $c->{path} }{area} = $c->{area};
		$cli{ $c->{path} }{sites}++;
		$cli{ $c->{path} }{kinds}{ $c->{kind} }++;
	}
	$out .= "\n### `sqlite3` CLI sites (per file)\n\n";
	$out .= "| Area | File | Sites | Kinds |\n| --- | --- | ---: | --- |\n";
	for my $path (sort {
		area_order($cli{$a}{area}) <=> area_order($cli{$b}{area}) || $a cmp $b
	} keys %cli) {
		my $x = $cli{$path};
		$out .= '| ' . join(' | ',
			$x->{area},
			md_escape($path),
			$x->{sites},
			join(', ', map { "$_ x$x->{kinds}{$_}" } sort keys %{ $x->{kinds} }),
		) . " |\n";
	}

	my %minion;
	for my $m (@{ $inv->{minion} }) {
		$minion{ $m->{path} }{area} = $m->{area};
		$minion{ $m->{path} }{lines}++;
	}
	$out .= "\n### Minion / queue databases (per file)\n\n";
	$out .= "| Area | File | Lines |\n| --- | --- | ---: |\n";
	for my $path (sort {
		area_order($minion{$a}{area}) <=> area_order($minion{$b}{area}) || $a cmp $b
	} keys %minion) {
		my $x = $minion{$path};
		$out .= '| ' . join(' | ',
			$x->{area},
			md_escape($path),
			$x->{lines},
		) . " |\n";
	}

	$out =~ s/\n\z//;
	return $out;
}

sub human_summary {
	my ($inv) = @_;
	my $s = $inv->{summary};
	my @out;
	push @out, 'jawnql SQLite call-site inventory (roots: ' . join(', ', @{ $inv->{roots} }) . ')';
	push @out, sprintf('%-10s %8s %8s %8s %8s', 'area', 'scanned', 'direct', 'cli', 'minion');
	for my $area (@{ $inv->{roots} }) {
		my $a = $s->{by_area}{$area} or next;
		push @out, sprintf('%-10s %8d %8d %8d %8d',
			$area, $a->{files_scanned}, $a->{direct_files}, $a->{cli_sites}, $a->{minion_files});
	}
	push @out, '';
	push @out, sprintf('total: %d files scanned, %d with sites, %d direct SQLite files (%s), %d sqlite3 CLI sites in %d files, %d Minion/queue files',
		$s->{files_scanned}, $s->{site_files}, $s->{direct_total},
		join(', ', map { "$_=$s->{direct_by_area}{$_}" } grep { $s->{direct_by_area}{$_} } @{ $inv->{roots} }),
		$s->{cli_sites}, $s->{cli_files}, $s->{minion_files});
	push @out, "sanctioned seam: $s->{sanctioned_helper}";
	push @out, 'machine inventory: perl scripts/jawnql_sites.pl --json';
	return join("\n", @out) . "\n";
}
