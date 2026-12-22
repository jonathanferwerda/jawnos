#!/usr/bin/perl
# Render docs/supporters.md from .github/supporters.json.
#
# The JSON is the single source for the public thank-you list:
#   { "sponsors": [ { "login": "name", "url": "https://github.com/name",
#                     "monthly_usd": 5 }, ... ] }
# With --fetch (and SPONSORS_TOKEN set to a token for the sponsored
# account) the list is refreshed from the GitHub Sponsors GraphQL API
# first; without a token --fetch refuses rather than writing an empty
# page over a good one. Rendering itself is offline and deterministic.
#
#   perl scripts/supporters_page.pl [--input FILE] [--out FILE]
#       [--fetch] [--goal-usd N] [--sponsor-url URL] [--stdout] [--force]
#
# Defaults: .github/supporters.json -> docs/supporters.md, goal from
# scripts/sponsors_goal.pl's current bill (~$375/month; override when
# the bill changes). See docs/marketing.md.

use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use JSON::PP qw(decode_json encode_json);
use HTTP::Tiny;
use File::Basename qw(dirname);

my $root = dirname(__FILE__) . '/..';
my %opt = (
	input       => "$root/.github/supporters.json",
	out         => "$root/docs/supporters.md",
	goal_usd    => 375,
	sponsor_url => 'https://github.com/sponsors/jonathanferwerda',
	login       => 'jonathanferwerda',
);
GetOptions(
	'input=s'       => \$opt{input},
	'out=s'         => \$opt{out},
	'fetch'         => \$opt{fetch},
	'goal-usd=i'    => \$opt{goal_usd},
	'sponsor-url=s' => \$opt{sponsor_url},
	'login=s'       => \$opt{login},
	'stdout'        => \$opt{stdout},
	'force'         => \$opt{force},
	'help|?'        => \$opt{help},
) or usage(1);
usage(0) if $opt{help};

my $data = $opt{fetch} ? fetch_sponsors(\%opt) : read_input($opt{input});
my $page = render($data, \%opt);

if ($opt{stdout}) {
	print $page;
	exit 0;
}
if (-e $opt{out}) {
	my $current = slurp($opt{out});
	exit 0 if $current eq $page;    # already up to date
	die "$opt{out} exists and differs; use --force to overwrite\n"
		unless $opt{force};
}
open my $fh, '>', $opt{out} or die "cannot write $opt{out}: $!\n";
print {$fh} $page;
close $fh or die "cannot close $opt{out}: $!\n";
print "supporters_page: wrote $opt{out}\n";

# --- helpers ---------------------------------------------------------------

sub usage {
	my ($code) = @_;
	print <<"USAGE";
Usage: perl scripts/supporters_page.pl [options]
  --input FILE     sponsors JSON (default .github/supporters.json)
  --out FILE       page to write (default docs/supporters.md)
  --fetch          refresh the JSON from GitHub Sponsors (needs SPONSORS_TOKEN)
  --goal-usd N     monthly goal shown on the page (default 375)
  --sponsor-url URL
  --login NAME     sponsored account for --fetch (default jonathanferwerda)
  --stdout         print instead of writing
  --force          overwrite a differing --out
USAGE
	exit $code;
}

sub slurp {
	my ($file) = @_;
	open my $fh, '<', $file or die "cannot read $file: $!\n";
	local $/;
	my $content = <$fh>;
	close $fh;
	return defined $content ? $content : '';
}

sub read_input {
	my ($file) = @_;
	my $json = decode_json(slurp($file));
	my $list = ref($json) eq 'HASH' ? $json->{sponsors} : $json;
	die "$file: expected {\"sponsors\":[...]} or a bare array\n"
		unless ref($list) eq 'ARRAY';
	return validate($list, $file);
}

sub validate {
	my ($list, $src) = @_;
	my @clean;
	for my $i (0 .. $#$list) {
		my $s = $list->[$i];
		die "$src: sponsor " . ($i + 1) . " is not an object\n"
			unless ref($s) eq 'HASH';
		my $login = $s->{login} // '';
		die "$src: sponsor " . ($i + 1) . " has no valid login\n"
			unless $login =~ /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/;
		my $usd = $s->{monthly_usd} // 0;
		die "$src: sponsor $login has a bad monthly_usd\n"
			unless $usd =~ /^\d+(?:\.\d+)?$/;
		my $url = $s->{url} // "https://github.com/$login";
		die "$src: sponsor $login has a bad url\n"
			unless $url =~ m{^https://[^\s]+$};
		push @clean, { login => $login, url => $url, monthly_usd => $usd + 0 };
	}
	return \@clean;
}

sub fetch_sponsors {
	my ($opt) = @_;
	my $token = $ENV{SPONSORS_TOKEN} // '';
	die "--fetch needs SPONSORS_TOKEN (a token for the sponsored account); "
		. "refusing to guess the sponsor list\n"
		unless length $token;
	my $query = 'query($login:String!){ user(login:$login){ '
		. 'sponsorshipsAsMaintainer(first:100){ nodes{ '
		. 'tier{ monthlyPriceInUsd } '
		. 'sponsorEntity{ login ... on User{ url } ... on Organization{ url } } '
		. '} } } }';
	my $res = HTTP::Tiny->new->post(
		'https://api.github.com/graphql',
		encode_json({ query => $query, variables => { login => $opt->{login} } }),
		{ headers => {
			Authorization  => "Bearer $token",
			Accept         => 'application/vnd.github+json',
			'Content-Type' => 'application/json',
		} },
	);
	die "GitHub GraphQL sponsors fetch failed: $res->{status} $res->{reason}\n"
		unless $res->{success};
	my $data  = decode_json($res->{content});
	my $nodes = $data->{data}{user}{sponsorshipsAsMaintainer}{nodes};
	die "unexpected GitHub GraphQL response (no sponsorshipsAsMaintainer nodes)\n"
		unless ref($nodes) eq 'ARRAY';
	my $list = [
		map {
			{ login       => $_->{sponsorEntity}{login},
			  url         => $_->{sponsorEntity}{url},
			  monthly_usd => $_->{tier}{monthlyPriceInUsd} }
		} grep { $_->{sponsorEntity} } @$nodes
	];
	open my $fh, '>', $opt->{input} or die "cannot write $opt->{input}: $!\n";
	print {$fh} encode_json({ sponsors => $list }) . "\n";
	close $fh or die "cannot close $opt->{input}: $!\n";
	return validate($list, $opt->{input});
}

sub tier_of {
	my ($usd) = @_;
	return 'Patron'             if $usd >= 50;
	return 'Backer'             if $usd >= 15;
	return 'Supporter'          if $usd > 0;
	return 'One-time supporter';
}

sub money {
	my ($n) = @_;
	return $n == int($n) ? int($n) : sprintf('%.2f', $n);
}

sub render {
	my ($list, $opt) = @_;
	my @sorted = sort { $b->{monthly_usd} <=> $a->{monthly_usd}
		|| lc($a->{login}) cmp lc($b->{login}) } @$list;
	my $total = 0;
	$total += $_->{monthly_usd} for @sorted;

	my $out = '';
	$out .= "<!-- GENERATED by scripts/supporters_page.pl from "
		. ".github/supporters.json -- edit the JSON, not this page. -->\n\n";
	$out .= "# JawnOS supporters\n\n";
	$out .= "JawnOS is free and BSD-licensed. Sponsorship pays its running "
		. "costs — AI tokens, the VPS and the phone that runs it — directly: "
		. "[$opt->{sponsor_url}]($opt->{sponsor_url}). "
		. "The current goal is \$" . $opt->{goal_usd} . " USD a month "
		. "(see `scripts/sponsors_goal.pl`).\n\n";
	if (!@sorted) {
		$out .= "No sponsors yet. The first names on this page are its "
			. "**founding supporters** — they opened the accounts that keep "
			. "JawnOS developed, and they stay at the top. "
			. "[Become a founding supporter]($opt->{sponsor_url}).\n";
		return $out;
	}
	$out .= '$' . money($total) . " a month pledged so far (goal \$"
		. $opt->{goal_usd} . ").\n\n";
	$out .= "| Sponsor | Tier | Monthly |\n|---|---|---|\n";
	for my $s (@sorted) {
		$out .= '| [' . $s->{login} . '](' . $s->{url} . ') | '
			. tier_of($s->{monthly_usd}) . ' | $' . money($s->{monthly_usd}) . " |\n";
	}
	$out .= "\nThank you — the code stays free for everyone.\n";
	return $out;
}

1;
