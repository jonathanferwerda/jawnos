#!/usr/bin/perl
package subs;

# Ai2: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $ai_last_model;
our $ai_tokens;
our $device;
# Whether this machine can actually carry an evaluation now. The configured
# model is only half the answer: the Crew may place the call on a peer's Ollama
# (or step down to a free model), and a local :cloud model is useless without
# the daemon that serves it. The heartbeat publishes this, and a job consults it
# before it claims a run, so only a working agent is ever asked.
our $evaluation_agent_ready_memo;
our $log;
our %m;

# A provider's own answer to "when may I call again". The stand-down above is
# for a bucket that has run dry; a rate limit is not that - it clears in
# seconds or at a stated clock time, and pausing the bucket for 30 minutes over
# a 20-second per-minute limit both loses the model and misstates the cause.
# Returns ($milliseconds, $why) when this response is a limit, () when it is
# not. Every duration is clamped to 5s..24h, so a malformed hint can neither
# lose a model for a week nor retry it in a hot loop.
sub ai_limit_pause {
	my ($code, $retry_after, $body, $now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my $text = defined $body ? $body : '';
	my $limit = ($code == 429 || $code == 529) ? 1 : 0;
	$limit = 1 if !$limit && $text =~ /\b(?:rate.?limit|too many requests|try again in)\b/i;
	return () unless $limit;

	my ($ms, $why);
	$retry_after = '' unless defined $retry_after;

	# Retry-After: seconds, or an HTTP date (RFC 7231 allows both)
	if ($retry_after =~ /^\s*(\d+(?:\.\d+)?)\s*$/ && $1 > 0) {
		$ms = int($1 * 1000);
		$why = 'retry-after ' . $1 . 's';
	}
	elsif ($retry_after =~ /^\s*[A-Za-z]{3},\s*(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+GMT\s*$/) {
		my %month = (jan => 0, feb => 1, mar => 2, apr => 3, may => 4, jun => 5,
			jul => 6, aug => 7, sep => 8, oct => 9, nov => 10, dec => 11);
		my $at = eval { Time::Local::timegm($6, $5, $4, $1, $month{lc $2}, $3) };
		if (defined $at && $at > 0) {
			$ms = $at * 1000 - $now;
			$why = 'retry-after ' . substr($retry_after, 0, 40);
		}
	}

	if (!defined $ms) {
		if ($text =~ /try again in\s+(\d+(?:\.\d+)?)\s*(ms|milliseconds?|s|secs?|seconds?|m|mins?|minutes?)?/i) {
			my ($n, $unit) = ($1, lc($2 || 's'));
			$ms = $unit =~ /^ms|^milli/ ? $n : $unit =~ /^m/ ? $n * 60000 : $n * 1000;
			$why = 'the provider asked to be retried in ' . $n . ' ' . ($2 || 's');
		}
		elsif ($text =~ /retry after\s+(\d+)\s*(ms|milliseconds?|s|secs?|seconds?|m|mins?|minutes?)?/i) {
			my ($n, $unit) = ($1, lc($2 || 's'));
			$ms = $unit =~ /^ms|^milli/ ? $n : $unit =~ /^m/ ? $n * 60000 : $n * 1000;
			$why = 'the provider asked to be retried after ' . $n . ' ' . ($2 || 's');
		}
		elsif ($text =~ /resets?\s+(?:at\s+)?(\d{1,2}):(\d{2})\s*(am|pm)?/i) {
			my ($hour, $minute, $meridiem) = (int($1), int($2), $3);
			$hour = 0 if $meridiem && $hour == 12;
			$hour += 12 if $meridiem && $meridiem =~ /^p/i;
			my @lt = localtime(int($now / 1000));
			my $at = eval { Time::Local::timelocal(0, $minute, $hour, $lt[3], $lt[4], $lt[5]) };
			if (defined $at && $at > 0) {
				# a clock time already past today is tomorrow's reset
				$at += 86400 if $at * 1000 <= $now;
				$ms = $at * 1000 - $now;
				$why = 'the limit resets at ' . sprintf('%02d:%02d', $hour, $minute);
			}
		}
	}

	$ms = 60000 unless defined $ms && $ms > 0;
	$why = 'the provider is rate limiting' unless $why;
	$ms = 5000 if $ms < 5000;
	$ms = 24 * 60 * 60 * 1000 if $ms > 24 * 60 * 60 * 1000;
	return ($ms, $why);
}

# The cheapest thing that still answers: a local Ollama chat model, else a
# Cloudflare text model (its plan is included).
sub ai_free_model {
	foreach my $m ( @{ &subs::pen_model_list() } ) {
		my $name = $m->{'model'} || $m->{'name'};
		next if $name =~ /:cloud\b/i;
		next unless grep { $_ eq 'chat' } &ai_model_caps('ollama', $name, $m);
		return $name;
	}
	foreach my $m ( @{ &subs::cloudflare_model_list() } ) {
		my $name = $m->{'model'} || $m->{'name'};
		next unless grep { $_ eq 'chat' } &ai_model_caps('cloudflare', $name, $m);
		return $name;
	}
	return '';
}

# A short signature of the providers and the fixed lists they offer. A picker's
# cached model list is keyed by it, so adding a provider or changing one
# provider's models (Alibaba's trial list, say) invalidates the cache at once
# instead of leaving the old names up for the cache's ten minutes.
sub ai_catalogue_signature {
	my $text = join '|', map {
		my $p = $_;
		join(':', ($p->{'id'} || ''), ($p->{'label'} || ''),
			join(',', @{ $p->{'models'} || [] }),
			join(',', @{ $p->{'trial_models'} || [] }),
			join(',', @{ $p->{'free_models'} || [] }),
			(ref $p->{'model_specs'} eq 'HASH' ? encode_json($p->{'model_specs'}) : ''));
	} @{ &subs::ai_providers() };
	my $blocked = eval { &ai_model_blocked() };
	$text .= '|blocked:' . join(',', @{$blocked}) if ref $blocked eq 'ARRAY' && @{$blocked};
	return md5_sum($text);
}

# The part of a catalogue this house can actually reach: a provider whose key is
# entered, and the local Ollama and its peers (their groups only carry models when
# the daemon answered or a peer advertised them). A picker offers these, so it
# never presents a provider that would fail the moment it was chosen.
sub ai_catalogue_available {
	my ($catalogue) = @_;
	return [] unless ref $catalogue eq 'ARRAY';
	my @out;
	foreach my $group ( @{$catalogue} ) {
		next unless ref $group eq 'HASH';
		my $id = $group->{'id'} || '';
		next unless scalar @{ $group->{'models'} || [] };
		# Ollama and Cloudflare can only list models if they answered, so their
		# rows are proof enough; the other providers need their key entered.
		if ($id eq 'ollama' || $id =~ /^ollama:/ || $id eq 'cloudflare') {
			push @out, $group;
		}
		elsif (&ai_provider_ready($id)) {
			push @out, $group;
		}
	}
	return \@out;
}

# The one display shape every model list uses: the model's name, the
# capabilities it serves (minus the catch-all "other"), and its price in the
# same words Configure -> Plat -> AI uses. A grouped select can pass its own
# short name, or leave it to the row's short/name/value.
sub ai_model_choice_suffix {
	my ($m) = @_;
	return '' unless ref $m eq 'HASH';
	my @caps = grep { defined $_ && !ref $_ && length $_ && $_ ne 'other' }
		@{ ref $m->{'caps'} eq 'ARRAY' ? $m->{'caps'} : [] };
	my $price = $m->{'trial'} ? &subs::ui('free trial')
		: ($m->{'paid'} ? &subs::ui('paid') : &subs::ui('free'));
	my @parts = (@caps ? join('+', @caps) : (), $price);
	return @parts ? ' · ' . join(' · ', @parts) : '';
}

sub ai_model_choice_label {
	my ($m, $name) = @_;
	return '' unless ref $m eq 'HASH';
	$name = $m->{'short'} if !defined $name;
	$name = $m->{'name'} if !defined $name || !length $name;
	$name = $m->{'value'} if !defined $name || !length $name;
	$name = '' unless defined $name;
	return $name . &ai_model_choice_suffix($m);
}

# The LLMs a person has starred, house-wide on the `all` settings row so every
# device and every model picker sees the same list. The value is a JSON array of
# model ids; older/generic settings writes may wrap it one level deeper, so the
# same normalisation accepts an array, a JSON string or a comma list. Passing a
# raw value cleans it instead of reading the setting, which the setter uses.
sub ai_model_favourites {
	my ($raw) = @_;
	if (!defined $raw) {
		$raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_favourites', device => 'all' }) };
		if (!defined $raw || (!ref $raw && !length $raw)) {
			my $local = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_favourites' }) };
			$raw = $local if defined $local && length $local;
		}
	}
	my @names;
	if (ref $raw eq 'ARRAY') { @names = @{$raw} }
	elsif (defined $raw && length $raw) {
		my $list = eval { decode_json($raw) };
		if (defined $list && !ref $list && $list =~ /^\s*\[/) {
			my $again = eval { decode_json($list) };
			$list = $again if ref $again eq 'ARRAY';
		}
		if (ref $list eq 'ARRAY') { @names = @{$list} }
		elsif (defined $list && !ref $list) { @names = split /[\s,]+/, $list }
		else { @names = split /[\s,]+/, $raw }
	}
	my (%seen, @out);
	foreach my $n ( @names ) {
		next if !defined $n || ref $n;
		$n =~ s/^\s+|\s+$//g;
		next unless $n =~ /^[A-Za-z0-9@][A-Za-z0-9._:+\/@-]{0,159}$/;
		next if $seen{$n}++;
		push @out, $n;
		last if @out >= 500;
	}
	return \@out;
}

sub ai_model_favourites_set {
	my ($list) = @_;
	my $names = &ai_model_favourites(ref $list eq 'ARRAY' ? $list : (defined $list ? $list : []));
	&subs::setting_setter({
		app => 'mail',
		setting => 'ai_model_favourites',
		value => encode_json($names),
		device => 'all',
	});
	return $names;
}

# Models hidden from every picker, so an expensive model cannot be chosen by
# accident. House-wide on the `all` row like the favourites; each entry is a
# model id (provider:model), a bare model name, or a prefix ending in `*`.
sub ai_model_blocked {
	my ($raw) = @_;
	if (!defined $raw) {
		$raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_blocked', device => 'all' }) };
		if (!defined $raw || (!ref $raw && !length $raw)) {
			my $local = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_blocked' }) };
			$raw = $local if defined $local && length $local;
		}
	}
	my @names;
	if (ref $raw eq 'ARRAY') { @names = @{$raw} }
	elsif (defined $raw && length $raw) {
		my $list = eval { decode_json($raw) };
		if (defined $list && !ref $list && $list =~ /^\s*\[/) {
			my $again = eval { decode_json($list) };
			$list = $again if ref $again eq 'ARRAY';
		}
		if (ref $list eq 'ARRAY') { @names = @{$list} }
		elsif (defined $list && !ref $list) { @names = split /[\s,]+/, $list }
		else { @names = split /[\s,]+/, $raw }
	}
	my (%seen, @out);
	foreach my $n ( @names ) {
		next if !defined $n || ref $n;
		$n =~ s/^\s+|\s+$//g;
		next unless $n =~ /^[A-Za-z0-9@][A-Za-z0-9._:+\/@*-]{0,159}$/;
		next if $seen{lc $n}++;
		push @out, $n;
		last if @out >= 500;
	}
	return \@out;
}

sub ai_model_blocked_set {
	my ($list) = @_;
	my $names = &ai_model_blocked(ref $list eq 'ARRAY' ? $list : (defined $list ? $list : []));
	&subs::setting_setter({
		app => 'mail',
		setting => 'ai_model_blocked',
		value => encode_json($names),
		device => 'all',
	});
	return $names;
}

# Whether one catalogue row (its value or bare name) matches a blocked entry.
sub ai_model_blocked_match {
	my ($value, $name, $blocked) = @_;
	$blocked = &ai_model_blocked() unless ref $blocked eq 'ARRAY';
	return 0 unless ref $blocked eq 'ARRAY' && scalar @{$blocked};
	my @probe;
	foreach my $p ( $value, $name ) {
		next unless defined $p && !ref $p && length $p;
		my $lc = lc $p;
		push @probe, $lc unless grep { $_ eq $lc } @probe;
	}
	return 0 unless @probe;
	foreach my $rule ( @{$blocked} ) {
		next unless defined $rule && !ref $rule && length $rule;
		my $r = lc $rule;
		if ($r =~ /^(.*)\*\z/s) {
			my $prefix = $1;
			next unless length $prefix;
			return 1 if grep { index($_, $prefix) == 0 } @probe;
		}
		else {
			return 1 if grep { $_ eq $r } @probe;
		}
	}
	return 0;
}

# The house NSFW models list: one model id per line (provider:model, a bare
# name, or a prefix ending in *), read the way the blocked list is. Models
# named here are treated as allowing adult content.
sub ai_model_nsfw {
	my ($raw) = @_;
	if (!defined $raw) {
		$raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_nsfw', device => 'all' }) };
		if (!defined $raw || (!ref $raw && !length $raw)) {
			my $local = eval { &subs::setting_grabber({ app => 'mail', setting => 'ai_model_nsfw' }) };
			$raw = $local if defined $local && length $local;
		}
	}
	my @names;
	if (ref $raw eq 'ARRAY') { @names = @{$raw} }
	elsif (defined $raw && length $raw) {
		my $list = eval { decode_json($raw) };
		if (defined $list && !ref $list && $list =~ /^\s*\[/) {
			my $again = eval { decode_json($list) };
			$list = $again if ref $again eq 'ARRAY';
		}
		if (ref $list eq 'ARRAY') { @names = @{$list} }
		elsif (defined $list && !ref $list) { @names = split /[\s,]+/, $list }
		else { @names = split /[\s,]+/, $raw }
	}
	my (%seen, @out);
	foreach my $n ( @names ) {
		next if !defined $n || ref $n;
		$n =~ s/^\s+|\s+$//g;
		next unless $n =~ /^[A-Za-z0-9@][A-Za-z0-9._:+\/@*-]{0,159}$/;
		next if $seen{lc $n}++;
		push @out, $n;
		last if @out >= 500;
	}
	return \@out;
}

# Whether a model is marked as allowing adult content: an uncensored name
# (dolphin, abliterated, ...), a custom endpoint that declares the capability,
# or the house NSFW models list (Configure -> Plat -> AI -> NSFW models).
sub ai_model_nsfw_allowed {
	my ($model, $name) = @_;
	my $m = defined $model && !ref $model ? "$model" : '';
	my $n = defined $name && !ref $name && length $name ? "$name" : $m;
	my $real = $m;
	$real =~ s/\A[a-z][a-z0-9_]*:(.+)\z/$1/;
	$real = $n unless length $real;
	return 0 unless length $m || length $real;
	my $list = eval { &ai_model_nsfw() } || [];
	return 1 if scalar @{$list} && &ai_model_blocked_match($m, $real, $list);
	my @caps;
	foreach my $cand ( $m, $real ) {
		next unless defined $cand && length $cand;
		my @c = eval { &subs::ai_model_caps_by_name($cand) };
		push @caps, @c if @c;
	}
	return 1 if grep { $_ eq 'nsfw' } @caps;
	my ($provider) = $m =~ /\A([a-z][a-z0-9_]*):/;
	if (defined $provider && eval { &subs::ai_provider_is_custom($provider) }) {
		my $spec = eval { &subs::ai_custom_model_spec($m) };
		if (ref $spec eq 'HASH' && ref $spec->{'capabilities'} eq 'HASH') {
			my $c = $spec->{'capabilities'};
			return 1 if $c->{'nsfw'} || $c->{'adult'} || $c->{'uncensored'};
		}
	}
	return 0;
}

# Mark catalogue rows whose model the house NSFW models list names: they carry
# the nsfw cap so Marker's NSFW box offers them.
sub ai_model_nsfw_mark {
	my ($groups, $list) = @_;
	$groups = [] unless ref $groups eq 'ARRAY';
	$list = &ai_model_nsfw() unless ref $list eq 'ARRAY';
	return $groups unless scalar @{$list};
	foreach my $group ( @{$groups} ) {
		next unless ref $group eq 'HASH' && ref $group->{'models'} eq 'ARRAY';
		foreach my $m ( @{ $group->{'models'} } ) {
			next unless ref $m eq 'HASH';
			my $caps = ref $m->{'caps'} eq 'ARRAY' ? $m->{'caps'} : [];
			next if grep { $_ eq 'nsfw' } @{$caps};
			push @{$caps}, 'nsfw' if &ai_model_blocked_match($m->{'value'}, $m->{'name'}, $list);
			$m->{'caps'} = $caps;
		}
	}
	return $groups;
}

# Ollama's public cloud catalogue, as the rows a picker can offer. The endpoint
# needs no key: it is the same list the cloud model library shows
# (https://ollama.com/search?c=cloud) and each row already states its
# capabilities, so a cloud model whose name says nothing still reaches the right
# role. Only the shapes we use are kept.
sub ai_ollama_cloud_catalogue_from_doc {
	my ($doc) = @_;
	my @out;
	my %seen;
	my $models = (ref $doc eq 'HASH' && ref $doc->{'models'} eq 'ARRAY') ? $doc->{'models'} : [];
	foreach my $m ( @{$models} ) {
		next unless ref $m eq 'HASH';
		my $name = $m->{'name'};
		$name = $m->{'model'} unless defined $name && length $name;
		next unless defined $name && !ref $name
			&& $name =~ /^[A-Za-z0-9][A-Za-z0-9._:+\/-]{0,119}$/;
		next if $seen{$name}++;
		my @caps = grep { defined $_ && !ref $_ && length $_ }
			@{ ref $m->{'capabilities'} eq 'ARRAY' ? $m->{'capabilities'} : [] };
		my %row = ( name => $name, model => $name, capabilities => \@caps );
		$row{'size'} = $m->{'size'} + 0
			if defined $m->{'size'} && $m->{'size'} =~ /^\d+$/;
		$row{'modified_at'} = $m->{'modified_at'}
			if defined $m->{'modified_at'} && !ref $m->{'modified_at'};
		push @out, \%row;
	}
	return \@out;
}

# The catalogue, cached for ten minutes. A network miss keeps the last good
# list rather than blanking the panel; an empty cached answer is remembered too,
# so a house with no route to ollama.com does not probe on every open.
sub ai_ollama_cloud_catalogue {
	my ($opt) = @_;
	$opt ||= {};
	my $now = &subs::rightNow();
	my $cached = eval { &subs::cache_get({ app => 'mail', context => 'ollama_cloud_catalogue' }) };
	return $cached->{'models'} || []
		if !$opt->{'refresh'}
		&& ref $cached eq 'HASH'
		&& defined $cached->{'at'}
		&& $now - $cached->{'at'} < 600000
		&& ref $cached->{'models'} eq 'ARRAY';
	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 8, request_timeout => 12);
	my $tx = eval { $ua->get('https://ollama.com/api/tags') };
	my $doc = ($tx && !$tx->error && $tx->res->is_success)
		? eval { decode_json($tx->res->body) } : undef;
	if (ref $doc eq 'HASH') {
		my $models = &ai_ollama_cloud_catalogue_from_doc($doc);
		eval { &subs::cache_set({ app => 'mail', context => 'ollama_cloud_catalogue', warranty => '-10m' },
			{ at => $now, models => $models }) };
		return $models;
	}
	return $cached->{'models'}
		if ref $cached eq 'HASH' && ref $cached->{'models'} eq 'ARRAY';
	eval { &subs::cache_set({ app => 'mail', context => 'ollama_cloud_catalogue', warranty => '-10m' },
		{ at => $now, models => [] }) };
	return [];
}

# OpenCode publishes every model it serves at a public endpoint, with the type
# and the price, so its catalogue does not have to be hand-maintained. Only chat
# models reach the pickers; a text price of 0 both ways is free, the same rule
# OpenCode documents for OPENCODE_DISABLE_FREE_MODELS. A row with no price stays
# paid, so an unreported model is never mistaken for a free one.
sub ai_opencode_catalogue_from_doc {
	my ($doc) = @_;
	my (@models, @free);
	my %seen;
	my $rows = (ref $doc eq 'HASH' && ref $doc->{'data'} eq 'ARRAY') ? $doc->{'data'} : [];
	foreach my $m ( @{$rows} ) {
		next unless ref $m eq 'HASH';
		next unless (($m->{'type'} // '') eq 'chat');
		my $id = $m->{'id'};
		next unless defined $id && !ref $id
			&& $id =~ /^[A-Za-z0-9][A-Za-z0-9._:+-]{0,119}$/;
		next if $seen{$id}++;
		push @models, $id;
		my $text = (ref $m->{'cost'} eq 'HASH' && ref $m->{'cost'}{'text'} eq 'HASH')
			? $m->{'cost'}{'text'} : {};
		my $in = (ref $text->{'input'} eq 'HASH') ? $text->{'input'}{'price'} : undef;
		my $out = (ref $text->{'output'} eq 'HASH') ? $text->{'output'}{'price'} : undef;
		push @free, $id
			if defined $in && defined $out && $in == 0 && $out == 0;
	}
	return { models => \@models, free_models => \@free };
}

# The cached OpenCode catalogue, read once per process so a picker that asks for
# every model does not hit the cache row a hundred times. ai_opencode_catalogue
# replaces the memo when it refreshes.
our $ai_opencode_catalogue_memo;
sub ai_opencode_catalogue_cached {
	return $ai_opencode_catalogue_memo
		if ref $ai_opencode_catalogue_memo eq 'HASH'
		&& ref $ai_opencode_catalogue_memo->{'models'} eq 'ARRAY';
	my $cached = eval { &subs::cache_get({ app => 'mail', context => 'opencode_catalogue' }) };
	$ai_opencode_catalogue_memo = $cached
		if ref $cached eq 'HASH' && ref $cached->{'models'} eq 'ARRAY';
	return $ai_opencode_catalogue_memo;
}

# Fetch the catalogue when the cached copy is older than six hours. A network
# miss keeps the last good copy rather than blanking the picker. The fetch is
# only reached when the provider's key is entered (see ai_model_catalogue), so
# an unconfigured house and the test suite never touch the network.
sub ai_opencode_catalogue {
	my ($opt) = @_;
	$opt ||= {};
	my $now = &subs::rightNow();
	my $cached = &ai_opencode_catalogue_cached();
	return $cached
		if !$opt->{'refresh'}
		&& ref $cached eq 'HASH'
		&& defined $cached->{'at'}
		&& $now - $cached->{'at'} < 6 * 60 * 60 * 1000;
	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 8, request_timeout => 12);
	my $tx = eval { $ua->get('https://opencode.ai/inference/v1/models') };
	my $doc = ($tx && !$tx->error && $tx->res->is_success)
		? eval { decode_json($tx->res->body) } : undef;
	if (ref $doc eq 'HASH' && ref $doc->{'data'} eq 'ARRAY') {
		my $cat = &ai_opencode_catalogue_from_doc($doc);
		$cat->{'at'} = $now;
		$ai_opencode_catalogue_memo = $cat;
		eval { &subs::cache_set({ app => 'mail', context => 'opencode_catalogue', warranty => '-6h' }, $cat) };
		return $cat;
	}
	return $cached if ref $cached eq 'HASH';
	return undef;
}

# The house's enabled cloud models, normalised: JSON array, a bare JSON string,
# or a comma list all read the same. A name is a model id, never a path, so a
# value that is not one is dropped instead of reaching a request.
sub ai_ollama_cloud_names {
	my ($raw) = @_;
	my @names;
	if (ref $raw eq 'ARRAY') { @names = @{$raw} }
	elsif (defined $raw && length $raw) {
		my $list = eval { decode_json($raw) };
		# A generic settings write JSON-quotes its value, so a saved list can
		# arrive one level deeper than the array itself.
		if (defined $list && !ref $list && $list =~ /^\s*\[/) {
			my $again = eval { decode_json($list) };
			$list = $again if ref $again eq 'ARRAY';
		}
		if (ref $list eq 'ARRAY') { @names = @{$list} }
		elsif (defined $list && !ref $list) { @names = split /[\s,]+/, $list }
		else { @names = split /[\s,]+/, $raw }
	}
	my (%seen, @out);
	foreach my $n ( @names ) {
		next unless defined $n && !ref $n;
		$n =~ s/^\s+|\s+$//g;
		next unless $n =~ /^[A-Za-z0-9][A-Za-z0-9._:+\/-]{0,119}$/;
		next if $seen{$n}++;
		push @out, $n;
	}
	return \@out;
}

# The local daemon's name for a catalogue model. Direct names are the upstream
# ids (gemma4:31b); the app, CLI and local API use the model's cloud form, which
# keeps the tag and adds -cloud, or adds :cloud to an untagged name. Idempotent,
# so a name already in cloud form is returned unchanged.
sub ai_ollama_cloud_alias {
	my ($name) = @_;
	return '' unless defined $name && !ref $name
		&& $name =~ /^[A-Za-z0-9][A-Za-z0-9._:+\/-]{0,119}$/;
	return $name if $name =~ /:[\w.-]*cloud\b/i;
	return $1 . ':' . $2 . '-cloud' if $name =~ /^(.+):([^:]+)$/;
	return $name . ':cloud';
}

# One list for the whole house, on the `all` settings row: a model enabled on
# the laptop is enabled on every device, exactly like the key it calls with. A
# list saved before it was house-wide can sit on one device (the phone's was on
# `mobile`), so the house row answers first and the device row only when the
# house row is absent. An empty house row is a deliberate "none", so it is not
# overridden by an old device row.
sub ai_ollama_cloud_models {
	my $raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_cloud_models', device => 'all' }) };
	unless (defined $raw && length $raw) {
		$raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_cloud_models' }) };
	}
	return &ai_ollama_cloud_names($raw);
}

# Replace the house's list. The pickers cache a catalogue for ten minutes keyed
# by ai_catalogue_signature, which does not move for a setting, so the two
# cached lists are dropped here: a model added in Plat is offered at once.
sub ai_ollama_cloud_set {
	my ($list) = @_;
	my $names = &ai_ollama_cloud_names($list);
	&subs::setting_setter({
		app    => 'mail',
		setting => 'ollama_cloud_models',
		value  => encode_json($names),
		device => 'all',
	});
	my $sig = &ai_catalogue_signature();
	eval { &subs::cache_delete({ app => 'mail', context => 'help_models_' . $sig }) };
	eval { &subs::cache_delete({ app => 'search', context => 'ai_models_' . $sig }) };
	return $names;
}

# The upstream catalogue id for one model row from Ollama's /api/tags. A cloud
# model carries `remote_model`, the id ollama.com serves; a daemon that omits it
# names the local alias (`gpt-oss:20b-cloud`, `gemma4:cloud`), which strips back
# to the id. A local model answers '' and is not a cloud model.
sub ai_ollama_cloud_upstream {
	my ($m) = @_;
	return '' unless ref $m eq 'HASH';
	my $name = $m->{'model'};
	$name = $m->{'name'} unless defined $name && !ref $name && length $name;
	return '' unless defined $name && !ref $name && length $name;
	my $remote = $m->{'remote_model'};
	return $remote if defined $remote && !ref $remote && length $remote;
	return '' unless $name =~ /(?::[\w.-]*cloud|-cloud)\b/i;
	my $upstream = $name;
	$upstream =~ s/:cloud\b//i;
	$upstream =~ s/-cloud\b//i;
	return $upstream;
}

# Every cloud model this house already holds, as the upstream ids the direct
# transport calls. The local daemon speaks for itself; each peer's cached advert
# covers the machines that pulled a model. A machine with no daemon (the phone)
# still gets the laptop's models this way, with nothing to install.
sub ai_ollama_cloud_installed {
	my @rows;
	my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 3, request_timeout => 4);
	my $tx = eval { $ua->get('http://localhost:11434/api/tags') };
	if ($tx && !$tx->error && $tx->res->is_success) {
		my $doc = eval { decode_json($tx->res->body) };
		push @rows, @{ $doc->{'models'} } if ref $doc eq 'HASH' && ref $doc->{'models'} eq 'ARRAY';
	}
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes || [] } ) {
		my $cached = eval { decode_json($rm->{'ollama_models'} || '') };
		push @rows, @{$cached} if ref $cached eq 'ARRAY';
	}
	my @names;
	foreach my $m ( @rows ) {
		my $upstream = &ai_ollama_cloud_upstream($m);
		push @names, $upstream if length $upstream;
	}
	return &ai_ollama_cloud_names(\@names);
}

# Add every cloud model the house already holds to the shared list, so a machine
# that cannot pull one (a phone with no Ollama) can still call it directly.
sub ai_ollama_cloud_share_installed {
	my @list = @{ &ai_ollama_cloud_models() };
	my %seen = map { $_ => 1 } @list;
	foreach my $name ( @{ &ai_ollama_cloud_installed() } ) {
		push @list, $name unless $seen{$name}++;
	}
	return &ai_ollama_cloud_set(\@list);
}

# Pass a capability (chat, vision, image, audio) to keep only models that serve it.
sub ai_model_catalogue {
	my ($cap) = @_;
	# OpenCode publishes its catalogue; refresh the cached copy so the pickers show
	# the models the gateway serves today. Only when its key is entered, so an
	# unconfigured house (and the test suite) never reaches the network.
	eval {
		if (&subs::ai_provider_ready('opencode')) { &subs::ai_opencode_catalogue() }
	};
	my @out;
	foreach my $p ( @{ &subs::ai_providers() } ) {
		my @models;
		if ($p->{'id'} eq 'ollama') {
			foreach my $mi ( @{ &subs::pen_model_list() } ) {
				my $name = $mi->{'model'} || $mi->{'name'};
				push @models, { value => $name, name => ($mi->{'name'} || $name), caps => [ &ai_model_caps('ollama', $name, $mi) ], paid => &ai_model_paid($name), trial => 0, bucket => &ai_model_bucket($name) };
			}
		}
		elsif ($p->{'id'} eq 'cloudflare') {
			foreach my $mi ( @{ &subs::cloudflare_model_list() } ) {
				my $name = $mi->{'model'} || $mi->{'name'};
				push @models, { value => $name, name => ($mi->{'name'} || $name), caps => [ &ai_model_caps('cloudflare', $name, $mi) ], paid => &ai_model_paid($name), trial => 0, bucket => &ai_model_bucket($name) };
			}
		}
		else {
			my @names = @{ $p->{'models'} || [] };
			# Union the static fallback with the live catalogue, so a model OpenCode
			# has just published appears without an app update and a bad fetch never
			# hides one that is already offered.
			if ($p->{'id'} eq 'opencode') {
				my $live = &ai_opencode_catalogue_cached();
				if (ref $live eq 'HASH' && ref $live->{'models'} eq 'ARRAY'
					&& scalar @{ $live->{'models'} }) {
					my %seen = map { $_ => 1 } @names;
					push @names, grep { !$seen{$_}++ } @{ $live->{'models'} };
				}
			}
			my $specs = ref $p->{'model_specs'} eq 'HASH' ? $p->{'model_specs'} : {};
			foreach my $m ( @names ) {
				my $value = $p->{'id'} . ':' . $m;
				my $spec = ref $specs->{$m} eq 'HASH' ? $specs->{$m} : undef;
				my $shown = ($spec && defined $spec->{'display_name'} && length $spec->{'display_name'}) ? $spec->{'display_name'} : $m;
				push @models, { value => $value, name => $shown, caps => [ &ai_model_caps($p->{'id'}, $m, $spec) ], paid => &ai_model_paid($value), trial => &subs::ai_model_trial($value), bucket => &ai_model_bucket($value) };
			}
		}
		@models = grep { my $m = $_; scalar( grep { $_ eq $cap } @{ $m->{'caps'} } ) } @models if $cap;
		push @out, { id => $p->{'id'}, label => $p->{'label'}, models => \@models } if @models;
	}
	# a peer's own Ollama models, from the list cached by ollama_models_sync, each
	# offered under the machine that runs it
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes || [] } ) {
		my $cached = eval { decode_json($rm->{'ollama_models'} || '') } || [];
		next unless ref $cached eq 'ARRAY' && @{$cached};
		my $device = $rm->{'hostname'} || $rm->{'name'} || '';
		next unless length $device;
		my @rm_models;
		foreach my $mi ( @{$cached} ) {
			my $name = $mi->{'model'} || $mi->{'name'};
			next unless defined $name && length $name;
			my $value = '@' . $device . '/' . $name;
			push @rm_models, { value => $value, name => $name, caps => [ &ai_model_caps('ollama', $name, $mi) ], paid => &ai_model_paid($value), trial => 0, bucket => &ai_model_bucket($value) };
		}
		@rm_models = grep { my $m = $_; scalar( grep { $_ eq $cap } @{ $m->{'caps'} } ) } @rm_models if $cap;
		push @out, { id => 'ollama:' . $device, label => 'Ollama \x{00b7} ' . $device, models => \@rm_models } if @rm_models;
	}
	# The house's enabled cloud models come after the local and peer groups, so a
	# model this machine (or a peer) already runs is listed first. Ollama's direct
	# API needs only the key, which is why this group is offered on a device with
	# no daemon at all.
	if (&ai_provider_ready('ollama_cloud')) {
		my $enabled = &ai_ollama_cloud_models();
		if (ref $enabled eq 'ARRAY' && scalar @{$enabled}) {
			my %meta = map { ($_->{'name'} || '') => $_ } @{ &ai_ollama_cloud_catalogue() };
			my @cloud;
			foreach my $name ( @{$enabled} ) {
				my $mi = $meta{$name} || { name => $name, capabilities => [] };
				my @caps = &ai_model_caps('ollama_cloud', $name, $mi);
				next if $cap && !grep { $_ eq $cap } @caps;
				my $value = 'ollama_cloud:' . $name;
				push @cloud, { value => $value, name => $name, caps => \@caps, paid => &ai_model_paid($value), trial => 0, bucket => &ai_model_bucket($value) };
			}
			push @out, { id => 'ollama_cloud', label => 'Ollama Cloud', models => \@cloud } if @cloud;
		}
	}
	my $blocked = eval { &ai_model_blocked() };
	if (ref $blocked eq 'ARRAY' && scalar @{$blocked}) {
		foreach my $group ( @out ) {
			my @keep = grep { !&ai_model_blocked_match($_->{'value'}, $_->{'name'}, $blocked) }
				@{ $group->{'models'} };
			$group->{'models'} = \@keep;
		}
		@out = grep { scalar @{ $_->{'models'} } } @out;
	}
	&ai_model_nsfw_mark(\@out);
	return \@out;
}

# Resolve the model name an agent gives for itself: a display label such as
# "DeepSeek V4.1 Flash 1214 · $0.30/$1.20", a bare model name, or an explicit
# provider:model id. A name that matches the house catalogue becomes a callable
# model id; an explicit id the catalogue does not know is returned trimmed so it
# still reaches its provider. The catalogue order breaks ties: built-in
# providers first, then the enabled Ollama Cloud models.
sub ai_model_resolve_name {
	my ($input) = @_;
	return '' unless defined $input && !ref $input;
	my $want = "$input";
	$want =~ s/^\s+|\s+$//g;
	return '' unless length $want;
	my $provider = eval { &subs::ai_model_provider($want) };
	# An explicit provider:model, a peer model or a @cf model keeps its id.
	if (defined $provider && $provider ne 'ollama' && $want =~ /^(?:[a-z][a-z0-9_]*:|@)/) {
		return $want;
	}
	my @cands;
	my $providers = eval { &subs::ai_providers() };
	$providers = [] unless ref $providers eq 'ARRAY';
	foreach my $p ( @$providers ) {
		next unless ref $p eq 'HASH';
		my $pid = $p->{'id'} // '';
		next unless length $pid;
		my $specs = ref $p->{'model_specs'} eq 'HASH' ? $p->{'model_specs'} : {};
		foreach my $m ( @{ $p->{'models'} || [] } ) {
			next unless defined $m && length $m && !ref $m;
			my $spec = ref $specs->{$m} eq 'HASH' ? $specs->{$m} : {};
			my $display = (defined $spec->{'display_name'} && !ref $spec->{'display_name'} && length $spec->{'display_name'})
				? "$spec->{'display_name'}" : '';
			push @cands, { id => $pid . ':' . $m, name => "$m", display => $display, provider => $pid };
		}
	}
	my $cloud = eval { &subs::ai_ollama_cloud_models() };
	$cloud = [] unless ref $cloud eq 'ARRAY';
	foreach my $m ( @$cloud ) {
		next unless defined $m && length $m && !ref $m;
		push @cands, { id => "ollama_cloud:$m", name => "$m", display => "$m", provider => 'ollama_cloud' };
	}
	return $want unless @cands;
	my $lw = lc $want;
	my %seen;
	my @uniq = grep { !$seen{ $_->{'id'} }++ } @cands;
	my @match = grep { lc($_->{'id'}) eq $lw
		|| lc($_->{'name'}) eq $lw
		|| (length $_->{'display'} && lc($_->{'display'}) eq $lw) } @uniq;
	unless (@match) {
		my $key = sub {
			my ($v) = @_;
			$v = lc "$v";
			$v =~ s/\x{00b7}.*$//;
			$v =~ s/\([^)]*\)//g;
			$v =~ s/[^a-z0-9.]+/ /g;
			$v =~ s/\s+/ /g;
			$v =~ s/^\s+|\s+$//g;
			return $v;
		};
		my $nk = $key->($want);
		if (length $nk) {
			@match = grep {
				my ($ik, $mk, $dk) = ($key->($_->{'id'}), $key->($_->{'name'}), $key->($_->{'display'}));
				$ik eq $nk || $mk eq $nk || (length $dk && $dk eq $nk);
			} @uniq;
			unless (@match) {
				# A label may carry a version the catalogue leaves out
				# ("DeepSeek V4.1 Flash 1214" against "DeepSeek V4.1 Flash").
				@match = grep {
					my ($mk, $dk) = ($key->($_->{'name'}), $key->($_->{'display'}));
					(length $mk >= 3 && (index($mk, $nk) == 0 || index($nk, $mk) == 0))
					|| (length $dk >= 3 && (index($dk, $nk) == 0 || index($nk, $dk) == 0));
				} @uniq;
			}
		}
	}
	return $want unless @match;
	my ($ready) = grep { eval { &subs::ai_provider_ready($_->{'provider'}) } } @match;
	return ($ready || $match[0])->{'id'};
}

# Talk to whichever provider a model id points at, and return the whole answer.
# The message list may carry a system message; Anthropic and Google want it
# apart from the turns, so it is lifted out and put back per provider.
# The media one message carries, flattened to one shape. A caller may hand images
# (and, for providers that take them, audio/video/files) as base64 strings, data:
# URLs, or { data => .., mime => .. } / { url => .. }. The per-provider builders
# below read this, so the parse lives in exactly one place.
sub ai_message_media {
	my ($m) = @_;
	my @out;
	foreach my $key ( qw/images image audio video files documents/ ) {
		my $v = $m->{$key};
		next unless defined $v;
		my @items = ref $v eq 'ARRAY' ? @{$v} : ($v);
		foreach my $it ( @items ) {
			next unless defined $it;
			my ($data, $mime, $url);
			if (ref $it eq 'HASH') {
				$url  = $it->{'url'};
				$data = $it->{'data'};
				$mime = $it->{'mime'} || $it->{'media_type'};
			}
			else { $data = $it; }
			if (!$url && defined $data && $data =~ m{^data:([^;,\s]+)[^,]*;base64,(.*)$}s) { ($mime, $data) = ($1, $2); }
			$data =~ s/\s+//g if defined $data;
			next unless $url || (defined $data && length $data);
			push @out, { kind => $key, data => $data, mime => ($mime || ''), url => $url };
		}
	}
	return @out;
}

# OpenAI-compatible content: a plain string with no media, else the multimodal
# array (text + image_url parts, and input_audio where the model takes it).
sub ai_content_openai {
	my ($m) = @_;
	my @media = &ai_message_media($m);
	return $m->{'content'} unless @media;
	my @parts = ( { type => 'text', text => ($m->{'content'} || '') } );
	foreach my $md ( @media ) {
		if ($md->{'kind'} =~ /audio/ && $md->{'mime'} =~ m{audio/}) {
			push @parts, { type => 'input_audio', input_audio => { data => $md->{'data'}, format => ($md->{'mime'} =~ /wav/ ? 'wav' : 'mp3') } };
		}
		else {
			my $u = $md->{'url'} || ('data:' . ($md->{'mime'} || 'image/png') . ';base64,' . $md->{'data'});
			push @parts, { type => 'image_url', image_url => { url => $u } };
		}
	}
	return \@parts;
}

# Anthropic content: text block + image (or document) blocks.
sub ai_content_anthropic {
	my ($m) = @_;
	my @media = &ai_message_media($m);
	return $m->{'content'} unless @media;
	my @parts = ( { type => 'text', text => ($m->{'content'} || '') } );
	foreach my $md ( @media ) {
		next unless defined $md->{'data'};
		my $t = ($md->{'mime'} =~ m{application/pdf}) ? 'document' : 'image';
		push @parts, { type => $t, source => { type => 'base64', media_type => ($md->{'mime'} || 'image/png'), data => $md->{'data'} } };
	}
	return \@parts;
}

# Gemini parts: an ordered list of text and inline_data parts.
sub ai_parts_google {
	my ($m) = @_;
	my @parts;
	push @parts, { text => $m->{'content'} } if defined $m->{'content'} && length $m->{'content'};
	foreach my $md ( &ai_message_media($m) ) {
		next unless defined $md->{'data'};
		push @parts, { inline_data => { mime_type => ($md->{'mime'} || 'image/png'), data => $md->{'data'} } };
	}
	return \@parts;
}

# The provider-specific wire message for one of our messages.
sub ai_wire_message {
	my ($provider, $m) = @_;
	if ($provider eq 'ollama' || $provider eq 'ollama_cloud') {
		my %c = ( role => $m->{'role'}, content => ($m->{'content'} || '') );
		my @im = map { $_->{'data'} } grep { defined $_->{'data'} } &ai_message_media($m);
		$c{'images'} = \@im if @im;
		return \%c;
	}
	elsif ($provider eq 'anthropic') {
		return { role => $m->{'role'}, content => &ai_content_anthropic($m) };
	}
	elsif ($provider eq 'google') {
		return { role => ($m->{'role'} eq 'assistant' ? 'model' : 'user'), parts => &ai_parts_google($m) };
	}
	else {
		# openai-compatible: openai, xai, mistral, groq, openrouter, deepseek, opencode, alibaba, cloudflare
		return { role => $m->{'role'}, content => &ai_content_openai($m) };
	}
}

# The reasoning ("thinking") a provider returned, whatever shape it uses, as one
# string. It is a field or block of its own beside the answer, so a caller can
# show the working without it ever standing in for the reply. '' when the reply
# carried none. Pieces are trimmed and joined with a blank line.
sub ai_response_reasoning {
	my ($body) = @_;
	return '' unless ref $body eq 'HASH';
	my @pieces;
	my $add = sub {
		my $s = shift;
		return unless defined $s && !ref $s;
		$s =~ s/^\s+|\s+$//g;
		push @pieces, $s if length $s;
	};
	# OpenAI-compatible (DeepSeek's reasoning_content, OpenRouter's reasoning
	# string) and the wrappers that nest choices under result. OpenRouter also
	# returns reasoning_details: hashes with text, or a summary.
	foreach my $msg ( $body->{'choices'}->[0]->{'message'}, $body->{'result'}->{'choices'}->[0]->{'message'} ) {
		next unless ref $msg eq 'HASH';
		$add->($msg->{'reasoning_content'});
		$add->($msg->{'reasoning'});
		foreach my $d ( @{ $msg->{'reasoning_details'} || [] } ) {
			next unless ref $d eq 'HASH';
			$add->($d->{'text'});
			$add->($d->{'summary'});
		}
	}
	# Anthropic: content is an array of blocks. A thinking block carries
	# "thinking"; a redacted_thinking block carries no readable text.
	if (ref $body->{'content'} eq 'ARRAY') {
		foreach my $b ( @{ $body->{'content'} } ) {
			next unless ref $b eq 'HASH';
			my $bt = $b->{'type'} || '';
			next if $bt eq 'redacted_thinking';
			$add->($b->{'thinking'}) if $bt eq 'thinking';
		}
	}
	# Gemini: a part with thought => true is the working, the rest is the answer.
	if (ref $body->{'candidates'}->[0]->{'content'}->{'parts'} eq 'ARRAY') {
		foreach my $p ( @{ $body->{'candidates'}->[0]->{'content'}->{'parts'} } ) {
			next unless ref $p eq 'HASH';
			$add->($p->{'text'}) if $p->{'thought'};
		}
	}
	# Ollama: thinking beside the message, or at the top level as a fallback.
	$add->($body->{'message'}->{'thinking'});
	$add->($body->{'thinking'});
	my $out = join("\n\n", @pieces);
	if ($body->{'__privacy'}) {
		eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_restore;
		$out = &subs::privacy_filter_restore($out, $body->{'__privacy'});
	}
	return $out;
}

# The text out of any of the providers' reply shapes. A reasoning block is not
# the answer: Anthropic puts thinking blocks in content beside the text blocks,
# and Gemini marks a thought part, so both are read whole and the working is
# skipped. With only reasoning and no text this returns '' rather than handing
# the working back as the reply.
sub ai_response_text {
	my ($body) = @_;
	return '' unless ref $body eq 'HASH';
	my $restore = sub {
		my ($text) = @_;
		return $text unless $body->{'__privacy'};
		eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_restore;
		return &subs::privacy_filter_restore($text, $body->{'__privacy'});
	};
	if (ref $body->{'content'} eq 'ARRAY') {
		return $restore->(join '', map { $_->{'text'} }
			grep { ref $_ eq 'HASH' && ($_->{'type'} || '') eq 'text' && defined $_->{'text'} }
			@{ $body->{'content'} });
	}
	if (ref $body->{'candidates'}->[0]->{'content'}->{'parts'} eq 'ARRAY') {
		return $restore->(join '', map { $_->{'text'} }
			grep { ref $_ eq 'HASH' && defined $_->{'text'} && !$_->{'thought'} }
			@{ $body->{'candidates'}->[0]->{'content'}->{'parts'} });
	}
	# The shapes differ by provider; one of them may hold the words in a small
	# object rather than a string (some Cloudflare chat replies do). Unwrap that
	# object rather than handing a hash reference to a caller that expects text -
	# it used to read as HASH(0x...) in a test and in a report.
	foreach my $v (
		$body->{'message'}->{'content'},
		$body->{'response'},
		$body->{'result'}->{'response'},
		$body->{'result'}->{'choices'}->[0]->{'message'}->{'content'},
		$body->{'choices'}->[0]->{'message'}->{'content'},
	) {
		next unless defined $v;
		if (!ref $v) { next unless length $v; return $restore->($v); }
		next unless ref $v eq 'HASH';
		foreach my $k (qw/text content response answer/) {
			my $inner = $v->{$k};
			next unless defined $inner && !ref $inner && length $inner;
			return $restore->($inner);
		}
	}
	return '';
}

# The reply split into a reasoning part and a text part, reasoning first, so a
# caller can show the working, store it, or ignore it. Empty pieces are left
# out, so a plain reply is still just one text part. No media here: a caller
# that wants it appends its own, as ai_chat_parts does.
sub ai_response_parts {
	my ($body) = @_;
	my @parts;
	my $reasoning = &ai_response_reasoning($body);
	push @parts, { type => 'reasoning', text => $reasoning } if length $reasoning;
	my $text = &ai_response_text($body);
	push @parts, { type => 'text', text => $text } if defined $text && length $text;
	return \@parts;
}

# Join the text of every part of one type (the default, 'text'). Reasoning is a
# part of its own type, so a caller that wants the answer never gets the working.
sub ai_parts_text {
	my ($parts, $type) = @_;
	return '' unless ref $parts eq 'ARRAY';
	$type = 'text' unless defined $type && length $type;
	return join '', map { $_->{'text'} }
		grep { ref $_ eq 'HASH' && ($_->{'type'} || '') eq $type && defined $_->{'text'} }
		@{ $parts };
}

# The token counts a reply reports, whatever shape it uses: an OpenAI-style
# usage object, Cloudflare's nested one, or the prompt_eval_count/eval_count
# pair an Ollama answers with - a local one or a peer's, which is how the house
# runs most of its Guide and evaluation work. Undefined when the reply carries
# neither, so an unmetered call is not banked as a free one.
sub ai_usage_tokens {
	my ($body) = @_;
	return (undef, undef) unless ref $body eq 'HASH';
	my $usage = $body->{'usage'} || $body->{'result'}->{'usage'} || {};
	my $in = $usage->{'prompt_tokens'};
	$in = $usage->{'input_tokens'} unless defined $in;
	$in = $body->{'prompt_eval_count'} unless defined $in;
	my $out = $usage->{'completion_tokens'};
	$out = $usage->{'output_tokens'} unless defined $out;
	$out = $body->{'eval_count'} unless defined $out;
	# Anthropic bills the cached prompt separately from the new input: the prompt
	# was read (cache_read) plus whatever was newly written to the cache
	# (cache_creation). Both were input work, so tokens_in is the whole input;
	# otherwise a cached turn looks almost free. Harmless where the fields are
	# absent.
	$in += ($usage->{'cache_creation_input_tokens'} // 0) + ($usage->{'cache_read_input_tokens'} // 0)
		if defined $usage->{'input_tokens'};
	# The cached share, where a provider reports it. `tokens_in` stays the whole
	# input (which includes it); these two are the subset served from the cache
	# and the subset written into it, so the ledger can say what caching bought
	# instead of guessing. OpenAI-compatible bodies put the hit under
	# prompt_tokens_details; DeepSeek names it directly; Gemini counts the cached
	# part of promptTokenCount.
	my $cached = $usage->{'cache_read_input_tokens'};
	$cached = $usage->{'prompt_tokens_details'}{'cached_tokens'}
		if !defined $cached && ref $usage->{'prompt_tokens_details'} eq 'HASH';
	$cached = $usage->{'prompt_cache_hit_tokens'} unless defined $cached;
	$cached = $usage->{'cachedContentTokenCount'} unless defined $cached;
	# Ollama (local and cloud) names it at the top level, beside
	# prompt_eval_count: verified live 2026-12-14, a 12,045-token prompt
	# repeated verbatim reports prompt_eval_cached_count 12,032 on the
	# second call.
	$cached = $body->{'prompt_eval_cached_count'} unless defined $cached;
	my $cache_write = $usage->{'cache_creation_input_tokens'};
	$cached = 0 unless defined $cached && $cached =~ /^\d+$/;
	$cache_write = 0 unless defined $cache_write && $cache_write =~ /^\d+$/;
	return ($in, $out, $cached + 0, $cache_write + 0);
}

# The provider's prompt-cache marker, where it has to be said out loud. A stable
# prefix (the coding system prompt plus AGENTS.md) is reused at the cheaper read
# rate only when the marker sits at the end of it. Manager::coding_system_prompt
# closes with "Right now it is <date>", which changes every call, so that line is
# split off and sent outside the cached block - keeping it inside would miss the
# cache on every turn. Anthropic and a Claude model on OpenRouter take an explicit
# block; every other provider (the OpenAI-compatible crowd, Gemini, Ollama) caches
# the prefix automatically, or runs locally, so its system prompt is unchanged.
# Returns a plain string, or an arrayref of content blocks.
sub ai_system_payload {
	my ($provider, $real, $system) = @_;
	$system = '' unless defined $system;
	my ($stable, $dynamic) = ($system, '');
	if ($system =~ /^(.*?\n)(Right now it is .*)$/s) { ($stable, $dynamic) = ($1, $2); }
	my $explicit = ($provider eq 'anthropic')
		|| ($provider eq 'openrouter' && ($real // '') =~ /anthropic|claude/i);
	return $system unless $explicit;
	# under the minimum cacheable size a block marker is pointless, so send the
	# prompt as it was
	return $system unless length($stable) >= 4000;
	return [
		{ type => 'text', text => $stable, cache_control => { type => 'ephemeral' } },
		(length $dynamic ? { type => 'text', text => $dynamic } : ()),
	];
}

# The conversation cache breakpoint, for the two transports that need it said
# out loud (Anthropic, and a Claude model on OpenRouter). The final message is
# the caller's instruction and changes every turn; the latest earlier message is
# the end of the stable history the Coding run appends to. Marking that last
# stable message (rather than the largest earlier one) lets each turn read the
# whole conversation prefix at the cached rate, including any short trailing
# turn after a long history. The cumulative prefix must clear Anthropic's
# cacheable floor before a marker is worth sending.
# Other providers cache a prefix automatically, so their messages are untouched.
sub ai_wire_cache_mark {
	my ($provider, $real, $wire) = @_;
	return $wire unless ref $wire eq 'ARRAY' && scalar(@{$wire}) >= 2;
	my $explicit = ($provider eq 'anthropic')
		|| ($provider eq 'openrouter' && ($real // '') =~ /anthropic|claude/i);
	return $wire unless $explicit;
	my $best;
	for my $i ( 0 .. $#$wire - 1 ) {
		my $m = $wire->[$i];
		next unless ref $m eq 'HASH';
		my $role = $m->{'role'} // '';
		next unless $role eq 'user' || $role eq 'assistant';
		next if ref $m->{'content'};
		$best = $i;
	}
	return $wire unless defined $best;
	my $prefix = 0;
	for my $i ( 0 .. $best ) {
		my $m = $wire->[$i];
		next unless ref $m eq 'HASH' && !ref $m->{'content'};
		$prefix += length($m->{'content'} // '');
	}
	return $wire if $prefix < 2000;
	$wire->[$best]{'content'} = [
		{ type => 'text', text => $wire->[$best]{'content'}, cache_control => { type => 'ephemeral' } },
	];
	return $wire;
}

# Cloudflare's Workers AI chat API defaults max_tokens to 256. That is enough for
# a one-line answer, but a full evaluation report needs more, and a reasoning
# model can spend the whole 256 on its reasoning and return no final text at all
# (the evaluation then falls back to DeepSeek). Ask for the shared output
# budget (ai_chat_output_budget); the model still stops when it is done. The
# ceiling stays at 8192: some Workers AI models refuse a larger ask outright,
# and a 400 there costs the whole call rather than trimming the answer.
sub ai_cloudflare_payload {
	my ($model, $system, $wire, $role, $opt, $thinking) = @_;
	my $budget = &ai_chat_output_budget($model, $role, $opt, $thinking);
	$budget = 8192 if $budget > 8192;
	return {
		model => $model,
		messages => [ { role => 'system', content => $system }, @{ $wire || [] } ],
		stream => \0,
		max_tokens => $budget,
	};
}

# One provider's streamed frame, as [ kind, text ] deltas. The providers frame
# the same information differently: Anthropic names a delta kind, Gemini marks a
# thought part, Ollama puts content and thinking beside each other, and the
# OpenAI-compatible crowd nests both under choices[0].delta. Empty and unknown
# pieces are dropped, and an error frame is left to the caller's own handling.
sub ai_stream_frame {
	my ($provider, $obj) = @_;
	return () unless ref $obj eq 'HASH';
	$provider = '' unless defined $provider;
	my @out;
	my $add = sub {
		my ($kind, $s) = @_;
		return unless defined $s && !ref $s && length $s;
		push @out, [ $kind, $s ];
	};
	if ($provider eq 'anthropic') {
		return () unless ($obj->{'type'} || '') eq 'content_block_delta';
		my $d = $obj->{'delta'};
		return () unless ref $d eq 'HASH';
		my $dt = $d->{'type'} || '';
		if ($dt eq 'thinking_delta') { $add->('reasoning', $d->{'thinking'}); }
		elsif ($dt eq 'text_delta') { $add->('text', $d->{'text'}); }
		return @out;
	}
	if ($provider eq 'google') {
		my $parts = $obj->{'candidates'}->[0]->{'content'}->{'parts'};
		return () unless ref $parts eq 'ARRAY';
		foreach my $p ( @{$parts} ) {
			next unless ref $p eq 'HASH';
			$add->(($p->{'thought'} ? 'reasoning' : 'text'), $p->{'text'});
		}
		return @out;
	}
	if ($provider eq 'ollama') {
		my $msg = $obj->{'message'};
		if (ref $msg eq 'HASH') {
			$add->('text', $msg->{'content'});
			$add->('reasoning', $msg->{'thinking'});
		}
		else { $add->('text', $obj->{'response'}); }
		return @out;
	}
	# openai, xai, mistral, cohere, groq, openrouter, deepseek, opencode, alibaba
	my $delta = $obj->{'choices'}->[0]->{'delta'};
	return () unless ref $delta eq 'HASH';
	$add->('text', $delta->{'content'});
	$add->('reasoning', $delta->{'reasoning_content'});
	$add->('reasoning', $delta->{'reasoning'});
	return @out;
}

# The token counts a streaming frame carries, as it arrives. A streamed reply is
# not one JSON body, so ai_usage_tokens has nothing to read when the call ends:
# each provider states its usage somewhere else in the stream. An
# OpenAI-compatible reply puts the whole usage object in one final chunk (only
# when the request asked for it), Anthropic splits it over message_start (the
# input) and message_delta (the output), Gemini repeats usageMetadata as the
# counts grow, and Ollama stamps prompt_eval_count/eval_count on its last chunk.
# Returns (in, out, cached, cache_write), each undef where the frame does not
# carry it, so the caller can merge the halves the way each provider sends them.
# The cached pair is the share of `in` the provider served from its prefix cache
# and the share it wrote into it (Anthropic only, today).
sub ai_stream_usage {
	my ($provider, $obj) = @_;
	return () unless ref $obj eq 'HASH';
	$provider = '' unless defined $provider;
	if ($provider eq 'anthropic') {
		my $type = $obj->{'type'} || '';
		if ($type eq 'message_start') {
			my $usage = $obj->{'message'}->{'usage'};
			return () unless ref $usage eq 'HASH';
			my $in = $usage->{'input_tokens'};
			return () unless defined $in;
			# cached prompt work is input work too, exactly as ai_usage_tokens reads it
			my $cached = $usage->{'cache_read_input_tokens'} // 0;
			my $write = $usage->{'cache_creation_input_tokens'} // 0;
			$in += $cached + $write;
			return ($in, $usage->{'output_tokens'}, $cached, $write);
		}
		if ($type eq 'message_delta') {
			my $usage = $obj->{'usage'};
			return () unless ref $usage eq 'HASH';
			return (undef, $usage->{'output_tokens'}, undef, undef) if defined $usage->{'output_tokens'};
		}
		return ();
	}
	if ($provider eq 'google') {
		my $usage = $obj->{'usageMetadata'};
		return () unless ref $usage eq 'HASH';
		# promptTokenCount already includes cachedContentTokenCount, so the cached
		# count is a fallback for a reply that reports only that half - never added
		my $in = $usage->{'promptTokenCount'};
		my $cached = $usage->{'cachedContentTokenCount'};
		$in = $cached unless defined $in;
		return ($in, $usage->{'candidatesTokenCount'}, $cached, 0);
	}
	if ($provider eq 'ollama' || $provider eq 'ollama_cloud') {
		my $in = $obj->{'prompt_eval_count'};
		my $out = $obj->{'eval_count'};
		return () unless defined $in || defined $out;
		my $cached = $obj->{'prompt_eval_cached_count'} // 0;
		return ($in, $out, ($cached =~ /^\d+$/ ? $cached + 0 : 0), 0);
	}
	# the OpenAI-compatible crowd states it once, in the final chunk
	my $usage = $obj->{'usage'};
	return () unless ref $usage eq 'HASH';
	my $in = $usage->{'prompt_tokens'};
	$in = $usage->{'input_tokens'} unless defined $in;
	my $out = $usage->{'completion_tokens'};
	$out = $usage->{'output_tokens'} unless defined $out;
	return () unless defined $in || defined $out;
	my $cached = $usage->{'cache_read_input_tokens'};
	$cached = $usage->{'prompt_tokens_details'}{'cached_tokens'}
		if !defined $cached && ref $usage->{'prompt_tokens_details'} eq 'HASH';
	$cached = $usage->{'prompt_cache_hit_tokens'} unless defined $cached;
	my $write = $usage->{'cache_creation_input_tokens'} // 0;
	return ($in, $out, defined $cached ? $cached : 0, $write);
}

# Feed one chunk of a streaming reply into the provider's framing and return the
# deltas it completed. The incomplete tail stays in the buffer, so a frame split
# across two reads is reassembled rather than lost. SSE providers separate frames
# with a blank line and carry one JSON payload in one or more data: lines; Ollama
# sends one JSON object per line. A malformed frame is skipped, not fatal.
# $on_frame, when given, sees each decoded frame before its deltas are returned,
# which is how a streamed reply's scattered usage is collected.
sub ai_stream_feed {
	my ($provider, $buffer_ref, $chunk, $on_frame) = @_;
	return () unless ref $buffer_ref eq 'SCALAR';
	$$buffer_ref .= defined $chunk ? $chunk : '';
	my @out;
	if (($provider || '') eq 'ollama') {
		while ($$buffer_ref =~ s/\A([^\n]*)\n//) {
			my $line = $1;
			$line =~ s/\r\z//;
			next unless length $line;
			my $obj = eval { decode_json($line) };
			next unless ref $obj eq 'HASH';
			$on_frame->($obj) if ref $on_frame eq 'CODE';
			push @out, &ai_stream_frame('ollama', $obj);
		}
		return @out;
	}
	while ($$buffer_ref =~ s/\A(.*?)\r?\n\r?\n//s) {
		my $frame = $1;
		my @data;
		foreach my $line ( split /\r?\n/, $frame ) {
			push @data, $1 if $line =~ /^data:\s?(.*)\z/s;
		}
		next unless @data;
		my $payload = join("\n", @data);
		next if $payload =~ /^\s*\[DONE\]\s*\z/;
		my $obj = eval { decode_json($payload) };
		next unless ref $obj eq 'HASH';
		$on_frame->($obj) if ref $on_frame eq 'CODE';
		push @out, &ai_stream_frame($provider, $obj);
	}
	return @out;
}

# Whether a provider's error says a model's new-user trial is exhausted rather
# than the whole account having no credit. Alibaba answers "Free Quota Only"
# with HTTP 403 and code AllocationQuota.FreeTierOnly; each model keeps its own
# quota, so that answer must not stand the provider down.
sub ai_trial_exhausted {
	my ($body) = @_;
	return 0 unless defined $body && length $body;
	return $body =~ /AllocationQuota\.FreeTierOnly/i ? 1 : 0;
}

# ---- the model's context window ---------------------------------------------
# The window is a fact about the model: not about the role that calls it, and
# not about the peer that happens to run the daemon. A local Ollama states it
# per model in POST /api/show (`model_info.<arch>.context_length`, or a num_ctx
# pinned in the model's parameters). A hosted model has its provider's published
# family window, and a gateway that resells a family (OpenCode, OpenRouter)
# answers from the same table once its vendor prefix is stripped. An id in no
# family is unknown, and each caller then uses its own documented fallback
# rather than a number this house invented.
#
# The local read is bounded and fail-safe: one request per model per process, at
# most $ai_model_context_memo_limit models remembered, and a daemon that is not
# running, is slow, or does not hold the model leaves it unknown. A test that
# must not touch a daemon stubs ai_model_context_show and localises the memo.
our %ai_model_context_memo;         # model => window in tokens (0 = asked, unknown)
our @ai_model_context_memo_order;
our $ai_model_context_memo_limit = 64;
our $ai_model_context_url = 'http://localhost:11434/api/show';
our $ai_model_context_timeout = 3;

# The hosted families this house offers, in tokens, as each provider publishes
# them. Only a family named here has a number: a new id in a known family picks
# up the family's row, and an id in no family is unknown. A provider that changes
# a family's window changes its row; nothing else guesses.
my @ai_model_context_family = (
	[ qr/\Agpt-4\.1/,                   1047576 ],   # OpenAI GPT-4.1
	[ qr/\Agpt-4o/,                      128000 ],   # OpenAI GPT-4o
	[ qr/\Agpt-5/,                       400000 ],   # OpenAI GPT-5
	[ qr/\Agpt-6/,                       400000 ],   # OpenAI GPT-6
	[ qr/\Ao[1-9]\b/,                    200000 ],   # OpenAI o-series
	[ qr/\Aclaude/,                      200000 ],   # Anthropic Claude
	[ qr/\Agemini/,                     1048576 ],   # Google Gemini
	[ qr/\Agemma/,                       131072 ],   # Google Gemma
	[ qr/\Adeepseek/,                    131072 ],   # DeepSeek
	[ qr/\Agrok-4/,                      256000 ],   # xAI Grok 4
	[ qr/\Agrok/,                        131072 ],   # xAI Grok 3 and older
	[ qr/\Aqwen-long/,                 10000000 ],   # Alibaba Qwen Long
	[ qr/\Aqwen/,                        262144 ],   # Alibaba Qwen
	[ qr/\Acodestral/,                   262144 ],   # Mistral Codestral
	[ qr/\A(?:mistral|pixtral)/,         131072 ],   # Mistral
	[ qr/\Amixtral/,                      32768 ],   # Mistral Mixtral (Groq)
	[ qr/\Acommand/,                     256000 ],   # Cohere Command
	[ qr/\A(?:llama-3\.[123]|llama-4)/,  131072 ],   # Meta Llama 3.1+ and 4 (Groq)
);

# A provider whose window for a family differs from the gateway row above.
# Cloudflare's Workers AI runs smaller quantized contexts, so its Llama, Qwen,
# Mistral, DeepSeek and Gemma rows come from Cloudflare's own model cards.
my %ai_model_context_provider_family = (
	cloudflare => [
		[ qr/\Allama-3\.3/,            24000 ],
		[ qr/\Allama-4/,              131072 ],
		[ qr/\Aqwen/,                  32768 ],
		[ qr/\A(?:mistral|mixtral)/,   32000 ],
		[ qr/\Adeepseek/,             131072 ],
		[ qr/\Agemma/,                  8192 ],
	],
);

# The window a daemon's /api/show answer states, in tokens, or undef. Ollama
# names it in `model_info` as `<arch>.context_length` (with
# `general.architecture` naming the arch), and a model whose pull pinned a window
# states it in `parameters` as `num_ctx`. A newer daemon may add a key that ends
# in context_length, so that is read as a last resort. Pure, so the parse can be
# tested without a daemon.
sub ai_model_context_show_window {
	my ($doc) = @_;
	return undef unless ref $doc eq 'HASH';
	my $info = $doc->{'model_info'};
	if (ref $info eq 'HASH') {
		my $arch = $info->{'general.architecture'};
		$arch = '' unless defined $arch && !ref $arch;
		foreach my $key (
			(length $arch ? $arch . '.context_length' : ()),
			'general.context_length',
			(sort grep { /context_length\z/ } keys %{$info}),
		) {
			my $v = $info->{$key};
			return int($v) if defined $v && !ref $v && $v =~ /^\d+$/ && $v > 0;
		}
	}
	my $params = $doc->{'parameters'};
	if (defined $params && !ref $params && $params =~ /^\s*num_ctx\s+(\d+)/m) {
		return int($1);
	}
	return undef;
}

# What a local daemon says about one model, in tokens, or undef. A daemon that
# is not running, is slow, or does not hold the model answers nothing.
sub ai_model_context_show {
	my ($model) = @_;
	return undef unless defined $model && !ref $model && length $model;
	my $ua = Mojo::UserAgent->new(
		connect_timeout    => 1,
		inactivity_timeout => $ai_model_context_timeout,
		request_timeout    => $ai_model_context_timeout + 2,
	);
	my $tx = eval {
		$ua->post($ai_model_context_url, { 'Content-Type' => 'application/json' },
			encode_json({ model => $model }));
	};
	return undef unless $tx && !$tx->error && $tx->res->is_success;
	my $doc = eval { decode_json($tx->res->body) };
	return &ai_model_context_show_window($doc);
}

# Which provider a model id names, for a process that may not have loaded the
# provider map yet (Device2 owns it). The shape is the same one ai_model_provider
# reads, so the two agree.
sub _ai_model_context_provider {
	my ($model) = @_;
	my $provider = eval { &subs::ai_model_provider($model) };
	return $provider if defined $provider && !ref $provider && length $provider;
	return 'cloudflare'    if $model =~ /\A\@cf\//;
	return 'ollama_remote' if $model =~ /\A\@[^\/]+\//;
	return 'ollama_cloud'  if $model =~ /\Aollama_cloud:/;
	if ($model =~ /\A([a-z][a-z0-9_]*):/) {
		my $id = $1;
		return $id if grep { $_ eq $id } qw/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription/;
		return $id if &subs::ai_provider_is_custom($id);
	}
	return 'ollama';
}

# Whether the model is held on this machine. A cloud model and a peer's model
# are not: their window is not this machine's memory to bound.
sub _ai_ollama_runs_here {
	my ($model) = @_;
	return 0 unless defined $model && !ref $model && length $model;
	return 0 unless &_ai_model_context_provider($model) eq 'ollama';
	return 0 if $model =~ /:[\w.-]*cloud\b/i;
	return 1;
}

# The published window for a hosted model id, or undef when the family is not in
# the table. A gateway id (`openrouter:openai/gpt-4o`) is matched by its model
# name after the last slash.
sub _ai_model_context_family {
	my ($provider, $id) = @_;
	my $name = $id;
	$name = $1 if $name =~ m{([^/]+)\z};
	$name = lc $name;
	foreach my $row ( @{ $ai_model_context_provider_family{$provider} || [] } ) {
		return $row->[1] if $name =~ $row->[0];
	}
	foreach my $row (@ai_model_context_family) {
		return $row->[1] if $name =~ $row->[0];
	}
	return undef;
}

# One model's window from the local daemon, read once per process and remembered
# for at most $ai_model_context_memo_limit models. A miss is remembered too, so a
# daemon that does not hold the model is not asked again before every turn.
sub _ai_model_context_local {
	my ($id) = @_;
	return undef unless defined $id && !ref $id && length $id;
	return $ai_model_context_memo{$id} || undef if exists $ai_model_context_memo{$id};
	my $window = eval { &ai_model_context_show($id) };
	$window = (defined $window && !ref $window && $window =~ /^\d+$/ && $window > 0) ? int($window) : 0;
	my $limit = $ai_model_context_memo_limit > 0 ? $ai_model_context_memo_limit : 1;
	while (@ai_model_context_memo_order >= $limit && @ai_model_context_memo_order) {
		my $old = shift @ai_model_context_memo_order;
		delete $ai_model_context_memo{$old} if defined $old && length $old;
	}
	push @ai_model_context_memo_order, $id;
	$ai_model_context_memo{$id} = $window;
	return $window ? $window : undef;
}

# The window a model itself publishes, in tokens, or undef when this house does
# not know it. Every caller resolves the selected model on the machine that
# makes the call: a `@device/model` id names a peer's daemon, but the window is
# the model's fact and is read here, never asked of the peer. A `:cloud` id runs
# on Ollama's hardware and keeps the 1M window its cloud family advertises.
sub ai_model_context_window {
	my ($model) = @_;
	return undef unless defined $model && !ref $model;
	$model =~ s/^\s+|\s+$//g;
	return undef unless length $model;
	my $id = $model;
	$id =~ s/\A\@[^\/]+\///;
	return undef unless length $id;
	return 1000000 if $id =~ /:[\w.-]*cloud\b/i;
	my $provider = &_ai_model_context_provider($model);
	return 1000000 if $provider eq 'ollama_cloud';
	if (&subs::ai_provider_is_custom($provider)) {
		my $spec = eval { &subs::ai_custom_model_spec($model) };
		return int($spec->{'max_tokens'})
			if ref $spec eq 'HASH' && defined $spec->{'max_tokens'} && $spec->{'max_tokens'} =~ /^\d+$/ && $spec->{'max_tokens'} > 0;
	}
	# A hosted id carries its provider as a prefix (`openai:gpt-4o`); the family
	# table is keyed by the model's own name. A local tag's prefix is part of the
	# tag (`ollama:llama3.2` is the model's real name), so it stays.
	$id =~ s/\A\Q$provider\E:// unless $provider eq 'ollama' || $provider eq 'ollama_remote' || $provider eq 'cloudflare';
	if ($provider eq 'ollama') {
		return &_ai_model_context_local($id);
	}
	# A peer's model is resolved on this machine: the local daemon's own answer
	# when this machine holds the model, else the family's published window.
	if ($provider eq 'ollama_remote') {
		my $local = &_ai_model_context_local($id);
		return $local if defined $local;
	}
	return &_ai_model_context_family($provider, $id);
}

# The window a model is actually given on the machine making the call: the
# model's own, narrowed by this machine's memory ceiling only when the model is
# held here. `undef` keeps "unknown" apart from a fallback, so each caller can
# use its own documented number (a role default for a local request; the
# 60,000-character cap for a coding run).
sub ai_model_context_budget {
	my ($model, $avail) = @_;
	my $window = &ai_model_context_window($model);
	return undef unless defined $window && $window =~ /^\d+$/ && $window > 0;
	$window = int($window);
	if (&_ai_ollama_runs_here($model)) {
		my $ceiling = &ai_ollama_ctx_ceiling($avail);
		$window = $ceiling if $window > $ceiling;
	}
	return $window;
}

# The largest window this machine may ask a local daemon for. A local window is
# not free: it shares the machine with the model's own weights and with Ollama's
# prompt cache. A flat 32K took a 13 GB model and the daemon down, twice, on a
# 40 GB box that also runs the house (2026-12-05), while the same prompts ran
# cleanly at 8K. So the window is sized from what the machine says it has free.
# $avail is that figure in bytes; a caller that cannot know it keeps the 32K
# ceiling. This is a safety over the model's published window, never a policy of
# its own: it applies only where the model is held (see ai_model_context_budget).
sub ai_ollama_ctx_ceiling {
	my ($avail) = @_;
	return 32768 unless defined $avail;
	return 32768 if $avail >= 32 * 1024 * 1024 * 1024;
	return 16384 if $avail >= 12 * 1024 * 1024 * 1024;
	return 8192  if $avail >= 6 * 1024 * 1024 * 1024;
	return 4096;
}

# The context window a local daemon is handed. The base is the model's own
# window (ai_model_context_budget), not a role's fixed default: a model that
# really carries 8K is not asked for 32K, and one that carries 128K is used in
# full wherever this machine can hold it. A role's own setting or a caller's opt
# still wins, and a role default (see ai_ollama_role_defaults) is used only when
# the model's window is unknown: the Guide's turn is one prompt and one JSON
# action (under 10K tokens in the spend ledger, so 16K is twice what it uses),
# while coding keeps a longer runway for a run whose history grows.
#
# The machine's ceiling is a safety, not a policy: a local window shares the box
# with the model's weights and Ollama's prompt cache, so the model's published
# window, and an override, are narrowed to what this machine can hold. A cloud
# or peer model is not held here, so its window stands as advertised.
sub ai_ollama_num_ctx {
	my ($model, $avail, $role, $opt) = @_;
	my $window = &ai_model_context_budget($model, $avail);
	my $want = (ref $opt eq 'HASH') ? $opt->{'num_ctx'} : undef;
	unless (defined $want && !ref $want && $want =~ /^\d+$/ && $want > 0) {
		$want = defined $window ? $window : &ai_ollama_role_defaults($role)->{'num_ctx'};
	}
	if (&_ai_ollama_runs_here($model)) {
		my $ceiling = &ai_ollama_ctx_ceiling($avail);
		$want = $ceiling if $want > $ceiling;
	}
	$want = 4096 if $want < 4096;
	return int($want);
}

# What this machine says it still has to give, in bytes. Linux and Termux both
# carry MemAvailable; a kernel that does not leaves the answer unknown.
sub ai_mem_available {
	open my $fh, '<', '/proc/meminfo' or return undef;
	while (defined(my $line = <$fh>)) {
		next unless $line =~ /^MemAvailable:\s+(\d+)\s*kB/;
		close $fh;
		return $1 * 1024;
	}
	close $fh;
	return undef;
}

# Threads a local daemon is handed: one is kept for the house itself, and never
# fewer than one. nproc-2 asked for -1 on a one-core device and 0 on a two-core
# one, which Ollama refuses, and asked for 6 of this box's 8 logical CPUs.
sub ai_ollama_threads {
	my ($nproc) = @_;
	$nproc = 1 unless defined $nproc && $nproc =~ /^\d+$/ && $nproc > 0;
	return 1 if $nproc < 3;
	return $nproc - 1;
}

our $ai_ollama_num_predict = 8192;

# What a local role is asked for when neither the caller's opt nor the role's
# own setting says otherwise. These are ceilings: the machine's ceiling below
# still wins on a small box.
#
# num_predict is the output runway. An action answer is short - the Guide's
# largest reply in the spend ledger is ~1.4K tokens - so 2048 is room enough,
# while coding keeps the long budget a patch needs. A reasoning turn is raised
# to the long budget in ai_ollama_predict_budget, because its thinking spends
# the same tokens before the answer starts.
#
# temperature pins the surfaces that must answer in one JSON shape; a prose
# surface (chatbot_model) is left to the daemon's own sampling. The daemon's
# repeat_penalty (1.1) and top_p (0.9) are sane for every role here and are not
# sent: restating a default buys nothing and a future default may be better.
my %ai_ollama_role_defaults = (
	help_assistant   => { num_ctx => 16384, num_predict => 2048, temperature => 0.2 },
	eval_assistant   => { num_ctx => 16384, num_predict => 4096, temperature => 0.1 },
	chatbot_model    => { num_ctx => 16384, num_predict => 4096 },
	coding_assistant => { num_ctx => 32768, num_predict => 8192, temperature => 0.2 },
);
my %ai_ollama_role_default = ( num_ctx => 32768, num_predict => 8192 );

# The output runway a role needs *beside* its reasoning on a thinking turn.
# Ollama has one num_predict for thinking and the answer together, so the flat
# 8192 floor left a high rung nothing to answer with once it had thought: five
# of run 227's twenty-one calls ended at exactly 8192 tokens with no JSON, and
# each paid a thinking-off retry (2026-12-14). Only the rungs above `low` take
# it, and only the role that must land a JSON action; a non-thinking call, a
# `low` turn and every other role keep the budget they had.
our %ai_ollama_role_think_floor = ( coding_assistant => 16384 );

sub ai_ollama_role_defaults {
	my ($role) = @_;
	$role = '' unless defined $role;
	return { %ai_ollama_role_default, %{ $ai_ollama_role_defaults{$role} || {} } };
}

our %ai_ollama_override_memo;

# A role's own overrides, read from the settings a person can edit:
# ollama_<role>_num_ctx, ..._num_predict, ..._temperature, ..._keep_alive. This
# runs on a local call and a setting write is rare, so the answer is kept for a
# minute per role; a database that cannot answer falls back to the built-in
# defaults rather than taking the call down.
sub ai_ollama_role_override {
	my ($role) = @_;
	return {} unless defined $role && length $role;
	my $now = time;
	my $memo = $ai_ollama_override_memo{$role};
	return $memo->{'values'} if $memo && ($memo->{'at'} // 0) > $now - 60;
	my @keys = qw(num_ctx num_predict temperature keep_alive);
	my $rows = eval {
		&subs::settings_grabber({ app => 'mail', settings => [ map { 'ollama_' . $role . '_' . $_ } @keys ] });
	};
	my %values;
	foreach my $key (@keys) {
		my $v = ref $rows eq 'HASH' ? $rows->{'ollama_' . $role . '_' . $key} : undef;
		next unless defined $v && length $v && !ref $v;
		$values{$key} = $v;
	}
	$ai_ollama_override_memo{$role} = { at => $now, values => \%values };
	return \%values;
}

# How long a daemon is asked to keep the model loaded after the call. Ollama's
# own default is five minutes, which is shorter than the gap between most turns
# on this box: the next turn then pays the model's load again. Four hours keeps
# a working session warm, the same window whisper and piper hold.
our $ai_ollama_keep_alive = '4h';

sub ai_ollama_keep_alive {
	my ($role, $opt) = @_;
	my $v = (ref $opt eq 'HASH') ? $opt->{'keep_alive'} : undef;
	return $v if defined $v && !ref $v && $v =~ /^(?:-?\d+|\d+[smh])$/;
	return $ai_ollama_keep_alive;
}

# The output budget. A role's number is a ceiling, not a floor: a caller or a
# setting can lower it or raise it, and the machine's total is still bounded.
sub ai_ollama_predict_budget {
	my ($model, $role, $opt, $thinking) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	# A keep-warm ping asks for one token, even on a thinking rung: the rung keeps
	# the provider's cache slot, but the ping must not spend a reasoning budget.
	return 1 if $opt->{'ping'};
	my $n = $opt->{'num_predict'};
	$n = &ai_ollama_role_defaults($role)->{'num_predict'} unless defined $n && $n =~ /^\d+$/ && $n > 0;
	$n = $ai_ollama_num_predict unless defined $n && $n =~ /^\d+$/ && $n > 0;
	# A reasoning turn's thinking rides the same budget; the short role budget
	# would otherwise be spent before the answer begins.
	my $level = &ai_thinking_level($thinking);
	if (&ai_model_thinks($model) && length $level) {
		$n = 8192 if $n < 8192;
		my $floor = ($level eq 'low' || !defined $role) ? 0 : ($ai_ollama_role_think_floor{$role} // 0);
		$n = $floor if $floor > $n;
	}
	$n = 32768 if $n > 32768;
	return int($n);
}

# The output budget every provider is actually handed. Local Ollama already
# honoured the role profile (ai_ollama_options), but the hosted paths each
# used a fixed number or the provider's own default - Anthropic 2048,
# Cloudflare 2048, Google and the OpenAI-compatible crowd whatever the
# provider chose - so a Coding write/patch JSON was cut off mid-object and
# the run read it as an incomplete action. One budget, from the same chain
# the local daemon gets (caller opt, then the role's stored override, then
# the role profile), so no provider truncates sooner than another.
sub ai_chat_output_budget {
	my ($model, $role, $opt, $thinking) = @_;
	my %merged;
	if (defined $role && length $role) {
		my $role_opt = eval { &ai_ollama_role_override($role) };
		%merged = %{$role_opt} if ref $role_opt eq 'HASH';
	}
	%merged = (%merged, %{$opt}) if ref $opt eq 'HASH';
	my $budget = &ai_ollama_predict_budget($model, $role, \%merged, $thinking);
	my $spec = eval { &subs::ai_custom_model_spec($model) };
	if (ref $spec eq 'HASH' && defined $spec->{'max_output_tokens'}
		&& $spec->{'max_output_tokens'} =~ /^\d+$/ && $spec->{'max_output_tokens'} > 0
		&& $budget > $spec->{'max_output_tokens'}) {
		$budget = int($spec->{'max_output_tokens'});
	}
	return $budget;
}

# Ollama takes temperature in 0..2. Anything else is not a sane pin and is
# dropped rather than refused, so a bad setting cannot take a call down.
sub ai_ollama_temperature {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?$/;
	my $t = $v + 0;
	$t = 0 if $t < 0;
	$t = 2 if $t > 2;
	return $t;
}

# The options a local daemon is handed. num_thread and num_ctx are facts about
# the machine that runs the model, so both are worked out here from that machine
# and never from a caller's idea of another one. $role and $opt are optional:
# with neither the body is exactly the one the old call sent.
sub ai_ollama_options {
	my ($model, $nproc, $avail, $role, $opt, $thinking) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my %want = %{ &ai_ollama_role_defaults($role) };
	foreach my $key (qw(num_ctx num_predict temperature)) {
		$want{$key} = $opt->{$key}
			if defined $opt->{$key} && !ref $opt->{$key} && length $opt->{$key};
	}
	# Carry the ping flag through to the output budget so a thinking rung's floor
	# does not turn a one-token keep-warm into a full reasoning turn.
	$want{'ping'} = 1 if $opt->{'ping'};
	# num_ctx is not seeded from the role default: the model's own window is the
	# base, and only a caller or a stored role setting (already merged into $opt
	# by the local path) asks for a different one.
	my $ctx_opt = (defined $opt->{'num_ctx'} && !ref $opt->{'num_ctx'} && length $opt->{'num_ctx'})
		? { num_ctx => $opt->{'num_ctx'} }
		: {};
	my %options = (
		num_thread  => &ai_ollama_threads($nproc),
		num_ctx     => &ai_ollama_num_ctx($model, $avail, $role, $ctx_opt),
		num_predict => &ai_ollama_predict_budget($model, $role, \%want, $thinking),
	);
	my $temperature = &ai_ollama_temperature($want{'temperature'});
	$options{'temperature'} = $temperature if defined $temperature;
	return \%options;
}

# The body a local Ollama daemon is handed. `format: json` constrains the reply
# to one valid JSON value, for a caller whose prompt asks for exactly one action
# object; it is opt-in because most callers want prose. `keep_alive` is how long
# the daemon holds the model after this answer. A peer and the cloud API build
# their own bodies, so this changes the local daemon only.
sub ai_ollama_payload {
	my ($model, $system, $wire, $nproc, $avail, $opt, $role, $thinking) = @_;
	my $payload = {
		model => $model,
		messages => [ { role => 'system', content => $system }, @{ $wire || [] } ],
		stream => \0,
		options => &ai_ollama_options($model, $nproc, $avail, $role, $opt, $thinking),
		keep_alive => &ai_ollama_keep_alive($role, $opt),
	};
	$payload->{'format'} = 'json' if ref $opt eq 'HASH' && $opt->{'json'};
	return $payload;
}

# The body a peer's local daemon is handed through its manager. The window is
# the selected model's, resolved on the machine that makes the call
# (ai_model_context_window), not sized from the peer: the history being sent was
# budgeted for that window, and two machines that each sized it would disagree
# turn by turn. The peer holds the model, so this machine's memory ceiling is not
# applied here; the model's own window stands, and an unknown model keeps the
# role-less fallback. `format` is the caller's request and travels with the rest.
# keep_alive travels too: without it the peer daemon's own five-minute default
# let the model go cold between turns.
sub ai_ollama_remote_payload {
	my ($model, $system, $wire, $opt, $role, $thinking) = @_;
	my $window = &ai_model_context_window($model);
	$window = &ai_ollama_num_ctx($model) unless defined $window && $window =~ /^\d+$/ && $window > 0;
	my $payload = {
		model => $model,
		messages => [ { role => 'system', content => $system }, @{ $wire || [] } ],
		stream => \0,
		options => { num_ctx => $window, num_predict => &ai_chat_output_budget($model, $role, $opt, $thinking) },
		keep_alive => &ai_ollama_keep_alive($role, $opt),
	};
	$payload->{'format'} = 'json' if ref $opt eq 'HASH' && $opt->{'json'};
	return $payload;
}

# Text embeddings for the semantic help index. The same Ollama key the chat
# providers use; the hosted endpoint takes a batch of inputs and returns one
# vector per input. A missing key is an error the caller reports and the index
# keeps its hashed vectors as the offline fallback.
# A local Ollama daemon needs no key; the hosted endpoint does. The URL is the
# only thing that decides, so an operator can point the build at
# http://localhost:11434/api/embed without putting a key on the machine.
sub ai_embedding_local_url {
	my ($url) = @_;
	return 0 unless defined $url && length $url;
	return ($url =~ m{^https?://(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?/}i) ? 1 : 0;
}

# The embedding endpoint: an explicit environment override, then the machine
# setting, then the hosted endpoint. A local Ollama is set here
# (http://127.0.0.1:11434/api/embed) so the live server and the CLI agree.
sub ai_embedding_url {
	my $env = $ENV{'JAWNOS_OLLAMA_EMBED_URL'} // '';
	return $env if length $env;
	my $set = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_url' }) };
	$set = '' if !defined $set || ref $set;
	$set =~ s/^\s+|\s+$//g if length $set;
	if (!length $set) {
		# A device class with no row of its own asks the house row, so one
		# setting can point every unlisted device at a shared embedder.
		my $all = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_url', device => 'all' }) };
		$all = '' if !defined $all || ref $all;
		$all =~ s/^\s+|\s+$//g if length $all;
		$set = $all;
	}
	return $set if length $set;
	return 'https://ollama.com/api/embed';
}

# The embedding key: the device class's own row, then the house row. It is
# separate from `ollama_key` on purpose: that same key is also the Ollama Cloud
# chat key, and a hub bearer must not replace it. A plaintext value is passed
# through by the caller's decrypter, so a key written by hand still works.
sub ai_embedding_key {
	my $v = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_key' }) };
	$v = '' if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g if length $v;
	return $v if length $v;
	my $all = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_key', device => 'all' }) };
	$all = '' if !defined $all || ref $all;
	$all =~ s/^\s+|\s+$//g if length $all;
	return $all;
}

# The two response shapes a local embedder may answer with: Ollama's
# `/api/embed` uses `embeddings`, while llama.cpp's OpenAI-compatible
# `/v1/embeddings` uses `data[].embedding`. The request body is the same
# (`model` and `input`), so one helper keeps the choice at the endpoint.
sub ai_embedding_vectors {
	my ($body) = @_;
	return undef unless ref $body eq 'HASH';
	my $ollama = $body->{'embeddings'};
	return $ollama if ref $ollama eq 'ARRAY';
	my $openai = $body->{'data'};
	return undef unless ref $openai eq 'ARRAY';
	return [ map { ref $_ eq 'HASH' ? $_->{'embedding'} : undef } @{$openai} ];
}

# The house row a local endpoint falls back to. Only the house (`all`) row is
# used: a device row is the preference, and a missing house row means there is
# nothing to fall back to. The key is decrypted here, by the same helper the
# primary endpoint uses.
sub ai_embedding_fallback_endpoint {
	my ($primary_url, $secret, $settings) = @_;
	$primary_url = '' unless defined $primary_url;
	my $url = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_url', device => 'all' }) };
	$url = '' if !defined $url || ref $url;
	$url =~ s/^\s+|\s+$//g;
	return undef unless length $url;
	return undef if $url eq $primary_url;
	my $local = &ai_embedding_local_url($url);
	my $key = '';
	unless ($local) {
		my $all_key = eval { &subs::setting_grabber({ app => 'mail', setting => 'ollama_embed_key', device => 'all' }) };
		$all_key = '' if !defined $all_key || ref $all_key;
		$all_key =~ s/^\s+|\s+$//g;
		$all_key = $settings->{'ollama_key'} if !length($all_key) && ref $settings eq 'HASH';
		$key = $secret->($all_key) if ref $secret eq 'CODE';
		return undef unless length $key;
	}
	return { url => $url, key => $key, local => $local };
}

# One user agent per process: a turn can make several embedding calls (scope,
# rerank, code index), and each Mojo::UserAgent->new builds a fresh connection
# pool. The timeouts are re-applied per call.
our $EMBED_UA;
sub ai_embedding_texts {
	my ($texts, $model, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$texts = [] unless ref $texts eq 'ARRAY';
	return { ok => 0, error => 'no texts to embed' } unless @{$texts};
	$model = 'nomic-embed-text' unless defined $model && length $model;
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
	my $suds = &subs::suds_grabber();
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter($suds, $v) };
		return ($d && length $d) ? $d : $v;
	};
	my $url = &ai_embedding_url();
	my $local = &ai_embedding_local_url($url);
	my $embed_key = &ai_embedding_key();
	my $key = $local ? '' : $secret->(length $embed_key ? $embed_key : $settings->{'ollama_key'});
	return { ok => 0, error => 'no Ollama API key is set' } unless $local || length $key;
	my @endpoints = ({ url => $url, key => $key, local => $local });
	# A local endpoint is the preference, not a single point of failure: if the
	# phone's llama.cpp server is down, retry the house row (the hub). The
	# device setting stays local; only this call moves.
	if ($local) {
		my $fallback = &ai_embedding_fallback_endpoint($url, $secret, $settings);
		push @endpoints, $fallback if $fallback;
	}
	require Mojo::UserAgent;
	my $ua = ($EMBED_UA ||= Mojo::UserAgent->new);
	# A query miss must not hang the Guide for the chat timeout: the embedding
	# call is a bounded 4s connect / 10s request. A build sends a few batches and
	# may take a little longer, but a dead provider fails fast and the cooldown in
	# Semantic.pm stops the retries.
	my $connect_timeout = (ref $opts eq 'HASH' && $opts->{'connect_timeout'}) ? $opts->{'connect_timeout'} : 4;
	my $request_timeout = (ref $opts eq 'HASH' && $opts->{'request_timeout'}) ? $opts->{'request_timeout'} : 10;
	$ua->connect_timeout($connect_timeout)->inactivity_timeout($request_timeout)->request_timeout($request_timeout);
	# Batch to keep one request bounded; Ollama answers one vector per input. A
	# slow machine can ask for a smaller batch so one request finishes inside
	# its own timeout instead of timing out the whole build.
	my $batch_size = (ref $opts eq 'HASH' && $opts->{'batch'}) ? int($opts->{'batch'}) : 32;
	$batch_size = 1 if $batch_size < 1;
	$batch_size = 256 if $batch_size > 256;
	my $last_error = '';
	foreach my $endpoint (@endpoints) {
		my $headers = $endpoint->{'local'}
			? { 'Content-Type' => 'application/json' }
			: { 'Authorization' => 'Bearer ' . $endpoint->{'key'}, 'Content-Type' => 'application/json' };
		my $embed_provider = $endpoint->{'local'} ? 'ollama' : 'ollama_cloud';
		eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_policy;
		return { ok => 0, error => 'the privacy filter is unavailable' } unless defined &subs::privacy_filter_policy;
		my $pf_policy = eval { &subs::privacy_filter_policy($embed_provider, 'embedding', $opts) };
		my $pf_state;
		if (ref $pf_policy eq 'HASH' && $pf_policy->{'enabled'}) {
			my $pf_scope = (ref $opts eq 'HASH' && defined $opts->{'privacy_scope'} && !ref $opts->{'privacy_scope'}) ? $opts->{'privacy_scope'} : undef;
			$pf_state = eval { &subs::privacy_filter_start($pf_policy, $pf_scope) };
			return { ok => 0, error => 'the privacy filter could not start' } unless ref $pf_state eq 'HASH';
		}
		my $concurrency = (ref $opts eq 'HASH' && defined $opts->{'concurrency'})
			? int($opts->{'concurrency'})
			: ($endpoint->{'local'} ? 1 : 2);
		$concurrency = 1 if $concurrency < 1;
		$concurrency = 8 if $concurrency > 8;
		my $on_batch = (ref $opts eq 'HASH' && ref $opts->{'on_batch'} eq 'CODE')
			? $opts->{'on_batch'} : undef;
		# Apply the privacy filter in order, then send the batches (sequentially,
		# or with bounded concurrency on a hosted endpoint).
		my @batches;
		for (my $i = 0; $i < @{$texts}; $i += $batch_size) {
			my $last = $i + $batch_size - 1 < $#{$texts} ? $i + $batch_size - 1 : $#{$texts};
			my @batch = @{$texts}[$i .. $last];
			my @send = @batch;
			if ($pf_state) {
				my @clean;
				for my $t (@batch) {
					my $o = eval { &subs::privacy_filter_apply($pf_state, $t) };
					return { ok => 0, error => 'the privacy filter failed' } unless defined $o;
					push @clean, $o;
				}
				@send = @clean;
			}
			push @batches, \@send;
		}
		my @out;
		my $failed = 0;
		if ($concurrency > 1 && @batches > 1) {
			require Mojo::Promise;
			my @slots = (undef) x scalar @batches;
			my $done = Mojo::Promise->new;
			my ($active, $next, $fatal) = (0, 0, 0);
			my $finish;
			my $launch;
			$finish = sub {
				$active--;
				if ($fatal) {
					$done->resolve if $active <= 0;
					return;
				}
				$launch->() if $next < @batches;
				$done->resolve if $active <= 0 && $next >= @batches;
			};
			$launch = sub {
				while (!$fatal && $active < $concurrency && $next < @batches) {
					my $bi = $next++;
					my $send = $batches[$bi];
					$active++;
					my $p = eval {
						$ua->post_p($endpoint->{'url'} => $headers => json => {
							model => $model,
							input => $send,
						})
					};
					if (!$p) {
						$last_error = $@ || 'the embedding request failed';
						$fatal = 1;
						$active--;
						last;
					}
					$p->then(sub {
						my $tx = shift;
						my $res = $tx ? $tx->res : undef;
						if (!$res || !$res->is_success) {
							my $code = $res ? ($res->code // 0) : 0;
							my $why = ($tx && $tx->error && $tx->error->{'message'}) || '';
							$last_error = $why || ($code == 401
								? 'the Ollama key is not authorized for embeddings (HTTP 401); use a local Ollama with nomic-embed-text, or a provider that offers embeddings'
								: ($code ? ('embeddings HTTP ' . $code) : 'the embedding service did not answer'));
							$fatal = 1;
							return;
						}
						my $body = eval { $res->json };
						my $vectors = &ai_embedding_vectors($body);
						if (!(ref $vectors eq 'ARRAY' && @{$vectors} == @{$send})) {
							$last_error = 'the embedding service returned no vectors';
							$fatal = 1;
							return;
						}
						$slots[$bi] = $vectors;
						if ($on_batch) { eval { $on_batch->($bi, $vectors); }; }
					})->catch(sub {
						my $err = shift;
						$last_error = (ref $err eq 'HASH' && $err->{'message'})
							? $err->{'message'} : ($err || 'the embedding request failed');
						$fatal = 1;
					})->finally($finish);
				}
				$done->resolve if ($fatal || $next >= @batches) && $active <= 0;
			};
			$launch->();
			$done->wait;
			if ($fatal || grep { !defined } @slots) {
				$failed = 1;
			}
			else {
				@out = map { @{$_} } @slots;
			}
		}
		else {
			for my $bi (0 .. $#batches) {
				my $send = $batches[$bi];
				my $tx = eval {
					$ua->post($endpoint->{'url'} => $headers => json => {
						model => $model,
						input => $send,
					})
				};
				if (!$tx) {
					$last_error = $@ || 'the embedding request failed';
					$failed = 1;
					last;
				}
				my $res = $tx->res;
				if (!$res->is_success) {
					my $code = $res->code // 0;
					my $why = ($tx->error && $tx->error->{'message'}) || '';
					$last_error = $why || ($code == 401
						? 'the Ollama key is not authorized for embeddings (HTTP 401); use a local Ollama with nomic-embed-text, or a provider that offers embeddings'
						: ($code ? ('embeddings HTTP ' . $code) : 'the embedding service did not answer'));
					$failed = 1;
					last;
				}
				my $body = eval { $res->json };
				my $vectors = &ai_embedding_vectors($body);
				if (!(ref $vectors eq 'ARRAY' && @{$vectors} == @{$send})) {
					$last_error = 'the embedding service returned no vectors';
					$failed = 1;
					last;
				}
				push @out, @{$vectors};
				if ($on_batch) { eval { $on_batch->($bi, $vectors); }; }
			}
		}
		eval { &subs::privacy_filter_flush($pf_state) } if $pf_state;
		next if $failed;
		my $dim = ref $out[0] eq 'ARRAY' ? scalar @{ $out[0] } : 0;
		if (!$dim) {
			$last_error = 'the embedding service returned an empty vector';
			next;
		}
		my $bad = 0;
		foreach my $v (@out) {
			if (!(ref $v eq 'ARRAY' && scalar(@{$v}) == $dim)) {
				$last_error = 'the embedding vectors have different widths';
				$bad = 1;
				last;
			}
		}
		next if $bad;
		return { ok => 1, model => $model, dim => $dim, embeddings => \@out };
	}
	return { ok => 0, error => $last_error || 'the embedding service did not answer' };
}

# The body the hosted Ollama API is handed. It runs with no daemon here, so it
# takes no local options: a cloud model already advertises its window.
sub ai_ollama_cloud_payload {
	my ($model, $system, $wire, $opt, $role, $thinking) = @_;
	my $payload = {
		model => $model,
		messages => [ { role => 'system', content => $system }, @{ $wire || [] } ],
		stream => \0,
		options => { num_predict => &ai_chat_output_budget($model, $role, $opt, $thinking) },
	};
	$payload->{'format'} = 'json' if ref $opt eq 'HASH' && $opt->{'json'};
	return $payload;
}

# What an Ollama call is told about thinking: the level when one is set, an
# explicit no when none is and the model thinks, and nothing at all for a model
# that does not think. Undefined means say nothing; 0 means say no.
sub ai_ollama_think {
	my ($model, $thinking) = @_;
	my $level = &ai_thinking_level($thinking);
	return undef unless length $level || &ai_model_thinks($model);
	return 0 unless length $level;
	return ($level eq 'max' ? 'high' : $level);
}

# A rough token count for a local prompt: English and source code run about four
# bytes to a token, and every message adds a few tokens of framing. It is
# deliberately a little high, because it decides whether the daemon will drop
# the oldest words at the window's edge. It is not a meter: the reply carries the
# daemon's own prompt_eval_count, and that is what ai_spend_note banks.
sub ai_ollama_prompt_tokens {
	my ($system, $wire) = @_;
	my $bytes = length(defined $system ? $system : '');
	my $messages = 1;
	foreach my $m ( ref $wire eq 'ARRAY' ? @{$wire} : () ) {
		next unless ref $m eq 'HASH';
		my $c = $m->{'content'};
		$bytes += ref $c eq 'ARRAY' ? length(encode_json($c)) : length(defined $c ? $c : '');
		$messages++;
	}
	return int(($bytes + 3) / 4) + $messages * 4;
}

our %ai_ollama_note_seen;

# One line per (model, role, window, budget, temperature) per process, and one
# warning when the prompt plus the output budget will not fit the window. This
# is the line that makes "why is the local model slow / why did it forget the
# top of the prompt" answerable after a run. A coding run makes thirty calls, so
# the note is said once per profile, not once per call; the window and profile
# are what a person can change.
sub ai_ollama_note {
	my ($model, $role, $options, $keep_alive, $tokens) = @_;
	return 0 unless ref $options eq 'HASH';
	$model = '' unless defined $model;
	$role = '' unless defined $role;
	$tokens = 0 unless defined $tokens && $tokens =~ /^\d+$/;
	my $ctx = (defined $options->{'num_ctx'} && $options->{'num_ctx'} =~ /^\d+$/) ? $options->{'num_ctx'} : 0;
	my $budget = (defined $options->{'num_predict'} && $options->{'num_predict'} =~ /^\d+$/) ? $options->{'num_predict'} : 0;
	my $tight = ($ctx > 0 && $tokens > $ctx - $budget) ? 1 : 0;
	my $key = join('|', $model, $role,
		map { defined $options->{$_} ? $options->{$_} : '' } qw(num_ctx num_predict temperature),
		($tight ? 'tight' : 'ok'));
	return 0 if $ai_ollama_note_seen{$key}++;
	my $who = ($role ne '' ? $role . ' on ' : '') . $model;
	if ($log) {
		my $line = 'AI: ollama ' . $who . ' ctx=' . $ctx . ' predict=' . $budget
			. ' prompt~' . $tokens . ' tok';
		$line .= ' temperature=' . $options->{'temperature'} if defined $options->{'temperature'};
		$line .= ' keep_alive=' . $keep_alive if defined $keep_alive && length $keep_alive;
		$log->info($line);
		$log->info('AI: ollama ' . $who . ': the prompt (~' . $tokens
			. ' tok) and the output budget (' . $budget . ') exceed the ' . $ctx
			. ' window; the daemon will drop the oldest tokens') if $tight;
	}
	return 1;
}

# How long a local daemon gets. A call that has sent nothing for minutes is not
# generating: the daemon is gone, the GPU is wedged, or the model never loaded.
# A coding turn keeps the long ceiling because evaluating a 32K prompt on a CPU
# can itself take minutes before the first token; a Guide turn's window is small
# enough that silence past two minutes is a stall, and the turn can fall back
# then instead of after five. The request ceiling stays long so a legitimate
# long answer is not cut.
sub ai_ollama_timeout {
	my ($role) = @_;
	my $inactivity = (defined $role && $role eq 'coding_assistant') ? 300 : 120;
	return { connect => 5, inactivity => $inactivity, request => 600 };
}

# What a peer's answer to a model call means, in one sentence. A peer relays the
# call through its manager, so an answer that is not the model's own JSON is the
# Gate or app-required page (a 200 with HTML), and a JSON answer carrying `error`
# is the peer's Ollama refusing the call. Both used to read as "the remote Ollama
# returned nothing", which named neither the machine nor the reason (the phone,
# 2026-12-03).
sub ai_peer_reply_error {
	my ($device, $status, $raw, $body) = @_;
	$device = 'the peer' unless defined $device && length $device;
	$status = '' unless defined $status;
	$raw = '' unless defined $raw;
	my $why = '';
	$why = "$body->{'error'}" if ref $body eq 'HASH' && defined $body->{'error'} && !ref $body->{'error'};
	my $snippet = sub {
		my $s = $raw;
		$s =~ s/\s+/ /g;
		$s =~ s/^\s+|\s+$//g;
		return substr($s, 0, 160);
	};
	if (length $status && $status !~ /^2/) {
		my $detail = length $why ? $why : $snippet->();
		return $device . ' refused the model call (HTTP ' . $status . ')' . (length $detail ? ': ' . $detail : '');
	}
	if (ref $body ne 'HASH') {
		my $what = ($raw =~ /^\s*<(?:!doctype|html)/i) ? 'a web page (the Gate or app-required page)' : 'no JSON';
		return $device . ' answered with ' . $what . ' instead of a model reply (HTTP ' . (length $status ? $status : '?') . ', ' . length($raw) . ' bytes)';
	}
	return $device . ': ' . $why if length $why;
	return $device . ' sent a reply with no words in it';
}

# A caller may bound one model call (a spoken turn must answer in seconds, a
# typed turn can wait a little longer). Applied after the provider's default
# so it can tighten but never widen the wire's own ceiling.
sub _ai_apply_opt_timeout {
	my ($ua, $opt) = @_;
	return $ua unless ref $ua && ref $opt eq 'HASH';
	foreach my $key (qw(connect_timeout inactivity_timeout request_timeout)) {
		my $v = $opt->{$key};
		next unless defined $v && !ref $v && $v =~ /^\d+(?:\.\d+)?$/ && $v > 0;
		$ua->$key($v);
	}
	return $ua;
}

# ---- per-provider pacing and concurrency ------------------------------------
# The Coding agent's keep-warm ping interval and the number of model calls a
# provider may answer at once are settings a person can tune per provider in
# Configure -> Plat. A provider is the id ai_model_provider names: ollama (the
# local daemon), ollama_cloud, cloudflare, openai, anthropic, google, xai,
# deepseek, alibaba, mistral, cohere, groq, openrouter, opencode or
# ollama_remote. A missing or malformed value keeps the built-in default, so a
# typo cannot stop a call; 0 is a real value for both (pings off, no limit).
our $ai_provider_ping_default = 120;
# Unlimited (0) until a person sets a cap; local Ollama is no exception.
our %ai_provider_concurrency_default = ();

sub _ai_provider_setting_value {
	my ($name) = @_;
	return undef unless defined $name && length $name;
	my $v = eval { &subs::setting_grabber({ app => 'mail', setting => $name }) };
	if (!defined $v || (!ref $v && !length "$v")) {
		my $house = eval { &subs::setting_grabber({ app => 'mail', setting => $name, device => 'all' }) };
		$v = $house if defined $house;
	}
	return $v;
}

# Seconds of quiet before a keep-warm ping for one provider. 0 turns pings off.
sub ai_provider_ping_seconds {
	my ($provider) = @_;
	$provider = '' unless defined $provider && !ref $provider;
	$provider = lc $provider;
	$provider =~ s/[^a-z0-9_]/_/g;
	my $raw = length $provider ? &_ai_provider_setting_value('ai_' . $provider . '_ping_seconds') : undef;
	if (defined $raw && !ref $raw && "$raw" =~ /^\d+$/) {
		my $n = "$raw" + 0;
		return 0 if $n <= 0;
		return 3600 if $n > 3600;
		return $n;
	}
	return $ai_provider_ping_default;
}

sub ai_model_ping_seconds {
	my ($model) = @_;
	my $provider = '';
	$provider = eval { &subs::ai_model_provider($model) } if defined $model && !ref $model && length $model;
	return &ai_provider_ping_seconds($provider);
}

sub ai_provider_default_concurrency {
	my ($provider) = @_;
	$provider = '' unless defined $provider && !ref $provider;
	$provider = lc $provider;
	return ($ai_provider_concurrency_default{$provider} // 0) + 0;
}

# The most model calls one provider may have in flight at once. 0 means no cap.
sub ai_provider_concurrency {
	my ($provider) = @_;
	$provider = '' unless defined $provider && !ref $provider;
	$provider = lc $provider;
	$provider =~ s/[^a-z0-9_]/_/g;
	my $raw = length $provider ? &_ai_provider_setting_value('ai_' . $provider . '_concurrency') : undef;
	if (defined $raw && !ref $raw && "$raw" =~ /^\d+$/) {
		my $n = "$raw" + 0;
		return 0 if $n <= 0;
		return 64 if $n > 64;
		return $n;
	}
	return &ai_provider_default_concurrency($provider);
}

# How long a call waits for a slot before giving up. A ping asks for a much
# shorter wait, so a busy provider never holds a terminal wait loop.
our $ai_provider_slot_wait = 600;

# Take one concurrency slot for a provider. The slots are flock-ed files under
# ~/.president/ai-slots/<provider>/slot-N.lock, so the limit holds across
# processes (forked subagents, coding workers, web workers) and a dead process
# releases its slot when the kernel closes the handle. Returns (guard, '') when
# acquired, (undef, '') when the provider has no limit or the slot directory
# cannot be used (the call proceeds ungated), or (undef, 'busy') when the wait
# ran out. The guard releases its lock when it leaves scope.
sub ai_provider_slot_acquire {
	my ($provider, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$provider = '' unless defined $provider && !ref $provider;
	$provider =~ s/[^a-zA-Z0-9_]/_/g;
	my $limit = &ai_provider_concurrency($provider);
	return (undef, '') if $limit <= 0;
	my $base = &subs::home('~/.president/ai-slots');
	return (undef, '') unless defined $base && length $base;
	my $dir = "$base/$provider";
	if (!-d $dir) { eval { File::Path::make_path($dir) }; }
	return (undef, '') unless -d $dir;
	my $wait = (defined $opt->{'slot_wait'} && !ref $opt->{'slot_wait'}
		&& "$opt->{'slot_wait'}" =~ /^\d+(?:\.\d+)?$/)
		? $opt->{'slot_wait'} + 0 : $ai_provider_slot_wait;
	$wait = 0 if $wait < 0;
	my $deadline = time() + $wait;
	while (1) {
		foreach my $i ( 1 .. $limit ) {
			my $path = "$dir/slot-$i.lock";
			open(my $fh, '>>', $path) or next;
			if (flock($fh, LOCK_EX | LOCK_NB)) {
				my $guard = bless { fh => $fh, path => $path, provider => $provider, slot => $i }, 'subs::AiSlot';
				return ($guard, '');
			}
			close $fh;
		}
		return (undef, 'busy') if time() >= $deadline;
		select(undef, undef, undef, 0.1);
	}
}

sub ai_chat_raw {
	my ($model, $messages, $thinking, $role, $opt) = @_;
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
	my $suds = &subs::suds_grabber();
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter($suds, $v) };
		return ($d && length $d) ? $d : $v;
	};
	my ($provider, $real) = ('ollama', $model);
	if ($model =~ /^\@cf/) { ($provider, $real) = ('cloudflare', $model); }
	elsif ($model =~ /^\@([^\/]+)\/(.+)$/) { ($provider, $real) = ('ollama_remote', $2); }
	elsif ($model =~ /^ollama_cloud:(.+)$/) { ($provider, $real) = ('ollama_cloud', $1); }
	elsif ($model =~ /^([a-z][a-z0-9_]*):(.+)$/) {
		if ((grep { $_ eq $1 } qw/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription/) || &subs::ai_provider_is_custom($1)) { ($provider, $real) = ($1, $2); }
	}
	my $custom_spec = &subs::ai_provider_is_custom($provider) ? &subs::ai_custom_model_spec($model) : undef;
	if (&subs::ai_provider_is_custom($provider) && !ref $custom_spec) {
		return (undef, 'the ' . $provider . ' endpoint is not configured (Configure -> Plat -> AI -> Provider access)');
	}

	my $system = '';
	my @msgs;
	foreach my $m ( @{ $messages } ) {
		if (($m->{'role'} || '') eq 'system') { $system .= ($system ? "\n" : '') . $m->{'content'}; }
		else { push @msgs, $m; }
	}
	# Privacy and censor-sensitive words are replaced before any remote provider
	# sees the prompt. Local Ollama keeps the original unless the house setting
	# says mode "all"; a peer machine's Ollama is filtered like a remote provider.
	# The returned state carries the placeholder map so the reply can be
	# restored locally in ai_response_text/ai_response_reasoning.
	eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_outbound;
	my ($privacy_state, $privacy_system, $privacy_msgs) = &subs::privacy_filter_outbound($provider, $role, $opt, \$system, \@msgs);
	if ($privacy_state) {
		$system = $privacy_system if defined $privacy_system;
		@msgs = @{ $privacy_msgs || [] };
	}
	my @wire = map { &ai_wire_message($provider, $_) } @msgs;
	# The history is a breakpoint of its own for the providers that need one; the
	# system prompt's marker alone would still bill the growing conversation at
	# the full input rate.
	&ai_wire_cache_mark($provider, $real, \@wire);

	# A caller that passes a sink wants the tokens as they arrive. A peer's own
	# Ollama and Cloudflare are relayed or answered whole, so they never stream.
	my $sink = (ref $opt eq 'HASH' && ref $opt->{'on_delta'} eq 'CODE') ? $opt->{'on_delta'} : undef;
	my $t0 = Time::HiRes::time();
	my $wants_stream = ($sink && $provider ne 'ollama_remote' && $provider ne 'cloudflare' && $provider ne 'ollama_cloud') ? 1 : 0;

	# a peer's own Ollama: carry the call to that machine's manager, which runs it
	# against its local daemon and hands the answer back over the same rail
	if ($provider eq 'ollama_remote') {
		my $device = &ai_model_device($model);
		my $me = &subs::signatorial_designer();
		# The roster row is what dials the peer, but a long-lived worker can read
		# it while a sync rewrites it. crew::peer_machine_row falls back to the
		# advert cache and one short retry; the plain grep stays for a process
		# with no crew loaded.
		eval { require './perl/crew.pl' } unless defined &crew::peer_machine_row;
		my $rm = defined &crew::peer_machine_row
			? eval { &crew::peer_machine_row($device) }
			: undef;
		unless ($rm) {
			($rm) = grep { ($_->{'hostname'} || '') eq $device || ($_->{'name'} || '') eq $device || ($_->{'signatorial'} || '') eq $device } @{ &subs::db_select('remote_machines')->hashes || [] };
		}
		return (undef, 'no machine is known for ' . $model) unless $rm;
		my ($pua, $p) = &subs::peer_useragent($rm);
		return (undef, 'could not reach ' . $device) unless $pua;
		# The caller sizes the window from the selected model (a fact about the
		# model, read here); num_thread is the peer's machine's fact, so it is
		# not sent. Sending this box's core count ran the peer's daemon on it.
		my $rp = &ai_ollama_remote_payload($real, $system, \@wire, $opt, $role, $thinking);
		# The same thinking rule as a local daemon, so a peer's reasoning model is
		# not left to its own default either. The plain body is kept for the retry:
		# an Ollama too old to know the field refuses it.
		my $think = &ai_ollama_think($real, $thinking);
		$rp->{'think'} = ($think ? $think : Mojo::JSON::false()) if defined $think;
		my $rp_plain = { %{$rp} };
		delete $rp_plain->{'think'};
		# The row may store the address the panel shows (.../manager); appending our
		# own /manager/... to it asks for /manager/manager/..., which the peer answers
		# with the Gate page at 200. Strip it first, the same way the pull routes do.
		my $base = &subs::peer_manager_base($p->{'manager'});
		$pua->inactivity_timeout(600);
		&_ai_apply_opt_timeout($pua, $opt);
		my ($slot_guard, $slot_err) = &ai_provider_slot_acquire($provider, $opt);
		return (undef, 'the ' . $provider . ' provider is at its concurrency limit')
			if defined $slot_err && length $slot_err;
		my $rres = eval { $pua->post($base . '/manager/ollama_chat?signatorial=' . $me => json => $rp)->result };
		return (undef, 'could not reach ' . $device . ': ' . ($@ || 'no answer')) unless $rres;
		my $raw = defined $rres->body ? $rres->body : '';
		my $rbody = eval { $rres->json };
		# A daemon too old to know the field must not cost the turn. The peer's own
		# route answers 200 with the daemon's refusal in `error`, so the knob is
		# named there; a bare 400 from a peer that relays it directly is caught too.
		if (defined $think) {
			my $why = (ref $rbody eq 'HASH' && defined $rbody->{'error'} && !ref $rbody->{'error'}) ? "$rbody->{'error'}" : $raw;
			my $refused = (!$rres->is_success && ($rres->code || 0) == 400)
				|| (ref $rbody eq 'HASH' && defined $rbody->{'error'});
			if ($refused && (defined $why ? $why : '') =~ /reason|think|unknown|unrecognized|unsupported|invalid/i) {
				my $rretry = eval { $pua->post($base . '/manager/ollama_chat?signatorial=' . $me => json => $rp_plain)->result };
				if ($rretry) {
					$rres = $rretry;
					$raw = defined $rres->body ? $rres->body : '';
					$rbody = eval { $rres->json };
				}
			}
		}
		unless ($rres->is_success) {
			return (undef, &ai_peer_reply_error($device, $rres->code, $raw, $rbody));
		}
		if (ref $rbody eq 'HASH' && ($rbody->{'message'} || $rbody->{'response'})) {
			# The peer's Ollama answers in its own shape: prompt_eval_count and
			# eval_count, not a usage object. Bank it here, where the role is known,
			# or the traffic that a shared model serves would have no token count
			# anywhere. The peer does not record this call itself, so it is not
			# counted twice. The ledger names the full @device/model id, so a peer's
			# machine stays visible; the reply's own model name is for display.
			my ($in, $out, $cached, $cache_write) = &ai_usage_tokens($rbody);
			my %bank = (ref $opt eq 'HASH' ? %{$opt} : ());
			$bank{'cached'} = $cached;
			$bank{'cache_write'} = $cache_write;
			$bank{'ms'} = int((Time::HiRes::time() - $t0) * 1000);
			eval { &subs::ai_spend_note('ollama_remote', $in, $out, $model, $role, \%bank) };
			$rbody->{'__privacy'} = $privacy_state if $privacy_state && $privacy_state->{'replaced'} && ref $rbody eq 'HASH';
			return ($rbody, undef);
		}
		return (undef, &ai_peer_reply_error($device, $rres->code, $raw, $rbody));
	}

	my $ua = Mojo::UserAgent->new(connect_timeout => 10, inactivity_timeout => 300, request_timeout => 600);
	# The Guide's role answers one short sentence; a provider that stalls for
	# minutes is a failure to fall back from, not a turn to keep waiting on. A
	# caller can tighten this further for a spoken turn.
	if (defined $role && $role eq 'help_assistant') {
		$ua->connect_timeout(5)->inactivity_timeout(30)->request_timeout(60);
	}
	&_ai_apply_opt_timeout($ua, $opt);
	my ($url, $headers, $payload);
	# The one output budget, handed to whichever provider answers below. The
	# thinking allowance is added per provider later, where the provider
	# spends reasoning and answer from the same ceiling.
	my $out_budget = &ai_chat_output_budget($real, $role, $opt, $thinking);

	if ($provider eq 'cloudflare') {
		$url = 'https://api.cloudflare.com/client/v4/accounts/' . $settings->{'cloudflare_account'} . '/ai/run/' . $model;
		$headers = { 'Authorization' => 'Bearer ' . $secret->($settings->{'cloudflare_token'}), 'Content-Type' => 'application/json' };
		$payload = &ai_cloudflare_payload($model, $system, \@wire, $role, $opt, $thinking);
	}
	elsif ($provider eq 'anthropic') {
		$url = 'https://api.anthropic.com/v1/messages';
		$headers = { 'x-api-key' => $secret->($settings->{'anthropic_key'}), 'anthropic-version' => '2023-06-01', 'Content-Type' => 'application/json' };
		# max_tokens is required here, and it is the ceiling thinking spends
		# from too: the thinking block below raises it by its own budget so
		# the answer keeps the full $out_budget after the reasoning.
		$payload = { model => $real, max_tokens => $out_budget, system => $system, messages => [ @wire ] };
	}
	elsif ($provider eq 'google') {
		my $mode = $wants_stream ? ':streamGenerateContent?alt=sse&key=' : ':generateContent?key=';
		$url = 'https://generativelanguage.googleapis.com/v1beta/models/' . $real . $mode . url_escape($secret->($settings->{'google_key'}));
		$headers = { 'Content-Type' => 'application/json' };
		$payload = { contents => [ @wire ], systemInstruction => { parts => [ { text => $system } ] },
			generationConfig => { maxOutputTokens => $out_budget } };
	}
	elsif ($provider eq 'ollama') {
		$url = 'http://localhost:11434/api/chat';
		$headers = { 'Authorization' => 'Bearer ' . $secret->($settings->{'ollama_key'}), 'Content-Type' => 'application/json' };
		# A local daemon is on this machine, so a dead one is known in seconds;
		# the inactivity ceiling is the stall detector (see ai_ollama_timeout).
		my $timeout = &ai_ollama_timeout($role);
		$ua->connect_timeout($timeout->{'connect'})
			->inactivity_timeout($timeout->{'inactivity'})
			->request_timeout($timeout->{'request'});
		&_ai_apply_opt_timeout($ua, $opt);
		my $nproc = 4;
		if (open(my $fh, "-|", "nproc")) { $nproc = <$fh>; chomp($nproc); close($fh); }
		# A role's own setting is the middle rung: the caller's opt (which may
		# carry a per-turn choice) wins over it, and both win over the built-in
		# role profile.
		my $local_opt = $opt;
		if (defined $role && length $role) {
			my $role_opt = &ai_ollama_role_override($role);
			if (ref $role_opt eq 'HASH' && %{$role_opt}) {
				$local_opt = { %{$role_opt}, (ref $opt eq 'HASH' ? %{$opt} : ()) };
			}
		}
		$payload = &ai_ollama_payload($real, $system, \@wire, $nproc, &ai_mem_available(), $local_opt, $role, $thinking);
		&ai_ollama_note($real, $role, $payload->{'options'}, $payload->{'keep_alive'},
			&ai_ollama_prompt_tokens($system, \@wire));
	}
	elsif ($provider eq 'ollama_cloud') {
		# Ollama's cloud API takes the same body as the local daemon but the
		# account's API key instead of a signed-in public key, and runs with no
		# daemon on the machine at all. No options: num_thread and num_ctx are
		# about a local load, and cloud models already advertise their window.
		my $key = $secret->($settings->{'ollama_key'});
		return (undef, 'no Ollama API key is set') unless length $key;
		$url = 'https://ollama.com/api/chat';
		$headers = { 'Authorization' => 'Bearer ' . $key, 'Content-Type' => 'application/json' };
		$payload = &ai_ollama_cloud_payload($real, $system, \@wire, $opt, $role, $thinking);
	}
	else {
		# the OpenAI-compatible crowd: openai, xai, mistral, groq, openrouter, deepseek, opencode, alibaba, and any configured custom endpoint
		my %ep = (
			openai => 'https://api.openai.com/v1/chat/completions',
			xai => 'https://api.x.ai/v1/chat/completions',
			mistral => 'https://api.mistral.ai/v1/chat/completions',
			cohere => 'https://api.cohere.ai/compatibility/v1/chat/completions',
			groq => 'https://api.groq.com/openai/v1/chat/completions',
			openrouter => 'https://openrouter.ai/api/v1/chat/completions',
			deepseek => 'https://api.deepseek.com/chat/completions',
			opencode => 'https://opencode.ai/inference/openai/v1/chat/completions',
			alibaba => 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions',
			alibaba_subscription => 'https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1/chat/completions',
		);
		my %key = ( openai => 'openai_key', xai => 'xai_key', mistral => 'mistral_key', cohere => 'cohere_key', groq => 'groq_key', openrouter => 'openrouter_key', deepseek => 'deepseek_key', opencode => 'opencode_key', alibaba => 'alibaba_key', alibaba_subscription => 'alibaba_subscription_key' );
		my $system_role = ($provider eq 'cohere') ? 'developer' : 'system';
		if (ref $custom_spec eq 'HASH') {
			my $endpoint = $custom_spec->{'endpoint'} || {};
			$url = &subs::ai_custom_endpoint_url($endpoint->{'base_url'}, 'chat/completions');
			my $key_setting = $endpoint->{'key_setting'};
			$headers = { 'Authorization' => 'Bearer ' . $secret->($settings->{ $key_setting }), 'Content-Type' => 'application/json' };
			my $caps = ref $custom_spec->{'capabilities'} eq 'HASH' ? $custom_spec->{'capabilities'} : {};
			$payload = { model => $real, messages => [ { role => $system_role, content => $system }, @wire ], stream => \0 };
			# max_tokens only where the endpoint says it understands the field
			$payload->{'max_tokens'} = $out_budget unless exists $caps->{'max_tokens_parameter'} && !$caps->{'max_tokens_parameter'};
			$payload->{'prompt_cache_key'} = 'jawnos:' . ($role || 'ai') . ':' . $real if $caps->{'prompt_cache_key'};
			# A gateway that adds explicit cache markers (Vercel AI Gateway)
			# reads caching: auto from providerOptions.gateway; providers
			# with implicit caching ignore it.
			$payload->{'providerOptions'}{'gateway'}{'caching'} = 'auto' if $caps->{'caching'};
		}
		else {
			$url = $ep{$provider};
			$headers = { 'Authorization' => 'Bearer ' . $secret->($settings->{ $key{$provider} }), 'Content-Type' => 'application/json' };
			# Without an explicit ceiling these providers answer to their own
			# default, which on several is small enough to cut a Coding action
			# in half. A provider that refuses the field (OpenAI's reasoning
			# models want max_completion_tokens) is retried without it below.
			$payload = { model => $real, max_tokens => $out_budget, messages => [ { role => $system_role, content => $system }, @wire ], stream => \0 };
		}
	}

	# Say the cache marker where the provider needs it. The marker must go on
	# before the streaming flag is set and the retry snapshot is taken, so a 400
	# retry carries the same cached prefix. Gemini and Ollama are left alone:
	# the first caches implicitly, the second runs locally.
	if ($provider eq 'anthropic') {
		$payload->{'system'} = &ai_system_payload('anthropic', $real, $system);
	}
	elsif ($provider eq 'openrouter') {
		my $blocks = &ai_system_payload('openrouter', $real, $system);
		$payload->{'messages'}[0]{'content'} = $blocks if ref $blocks eq 'ARRAY';
	}

	# Thinking effort (none/low/high/max): a hint each provider reads its own way.
	# none adds nothing, so a call with no level is byte-identical to the old one.
	my $level = &ai_thinking_level($thinking);
	my $payload_plain = { %{$payload} };
	# Ask for the stream only after the retry snapshot is taken, so a model that
	# rejects the thinking knob is retried as the plain, non-streaming request.
	$payload->{'stream'} = Mojo::JSON::true() if $wants_stream && $provider ne 'google';
	# Ask the OpenAI-compatible providers that accept it to state the usage in one
	# final chunk of the stream. Only the providers known to take the field: it is a
	# streaming-only option, and an unknown one is a 400 that would cost the call.
	# It is added after the snapshot too, for the same reason as the stream flag:
	# the retry is one plain body, where ai_usage_tokens reads the usage.
	if ($wants_stream && $provider =~ /\A(?:openai|deepseek|openrouter|opencode|alibaba|alibaba_subscription)\z/) {
		$payload->{'stream_options'} = { include_usage => Mojo::JSON::true() };
	}
	if (length $level) {
		if ($provider eq 'anthropic') {
			# the budget must sit under max_tokens, and 1024 is the floor.
			# The ceiling is the answer budget plus the thinking budget, so
			# reasoning no longer eats the answer's 2048 (the old fixed ask).
			my $budget = ($level eq 'low' ? 1024 : $level eq 'high' ? 4096 : 8192);
			$payload->{'max_tokens'} = $out_budget + $budget;
			$payload->{'thinking'} = { type => 'enabled', budget_tokens => $budget };
		}
		elsif ($provider eq 'google') {
			# merge, not replace: generationConfig already carries the
			# maxOutputTokens ceiling, and thinking spends from it too, so
			# raise that ceiling by the thinking budget.
			my $think_budget = ($level eq 'low' ? 1024 : $level eq 'high' ? 8192 : 24576);
			$payload->{'generationConfig'}{'maxOutputTokens'} = $out_budget + $think_budget;
			$payload->{'generationConfig'}{'thinkingConfig'} = { thinkingBudget => $think_budget };
		}
		elsif ($provider eq 'openrouter') {
			$payload->{'reasoning'} = { effort => ($level eq 'max' ? 'high' : $level) };
		}
		elsif ($provider eq 'cohere') {
			# the compatibility API knows only none and high; low is left off
			$payload->{'reasoning_effort'} = 'high' if $level eq 'high' || $level eq 'max';
		}
		else {
			# the OpenAI-compatible crowd reads reasoning_effort (high is every
			# list's top rung, so max lands there); one that does not is retried
			# without below
			$payload->{'reasoning_effort'} = ($level eq 'max' ? 'high' : $level);
		}
	}
	elsif (ref $custom_spec eq 'HASH' && defined $custom_spec->{'reasoning_effort'}
		&& !ref $custom_spec->{'reasoning_effort'} && $custom_spec->{'reasoning_effort'} =~ /\S/
		&& $custom_spec->{'reasoning_effort'} !~ /^(?:none|off|false|0)$/i) {
		$payload->{'reasoning_effort'} = $custom_spec->{'reasoning_effort'};
	}
	# Ollama takes one rule, local or cloud, set level or none. No level leaves the
	# daemon's own default, and a reasoning model's default is to think: a Guide
	# turn then spends its answer tokens on reasoning before its JSON action. Say
	# no explicitly. A daemon too old to know the field answers 400, and the retry
	# below carries the call without it.
	if ($provider eq 'ollama' || $provider eq 'ollama_cloud') {
		my $think = &ai_ollama_think($real, $thinking);
		$payload->{'think'} = ($think ? $think : Mojo::JSON::false()) if defined $think;
	}

	my $tx = $ua->build_tx(POST => $url => $headers => json => $payload);
	# Where a streamed answer is collected. A provider that ignores the flag sends
	# application/json instead, which lands in $stream_raw and is decoded below, so
	# the caller still gets its answer.
	my ($streamed, $stream_sse) = (0, 0);
	my ($stream_raw, $stream_text, $stream_reasoning, $stream_buffer) = ('', '', '', '');
	my $take = sub {
		my @deltas = @_;
		foreach my $d ( @deltas ) {
			my ($kind, $piece) = @$d;
			if ($kind eq 'reasoning') { $stream_reasoning .= $piece }
			else { $stream_text .= $piece }
			if ($privacy_state) { &subs::privacy_filter_stream_push($privacy_state, $kind, $piece, $sink); }
			else { $sink->($kind, $piece); }
		}
	};
	# A streamed reply never lands as one body, so its usage is picked out of the
	# frames as they pass: each frame carries one half (Anthropic), the running
	# total (Gemini), or the only copy at the very end (OpenAI and Ollama). The
	# newest defined value of each half wins; nothing else about the deltas moves.
	my ($stream_in, $stream_out, $stream_cached, $stream_write);
	my $usage_take = sub {
		my ($obj) = @_;
		my ($in, $out, $cached, $write) = &ai_stream_usage($provider, $obj);
		$stream_in = $in if defined $in;
		$stream_out = $out if defined $out;
		$stream_cached = $cached if defined $cached;
		$stream_write = $write if defined $write;
	};
	if ($wants_stream) {
		# Mojo parses text/event-stream before the generic body path, so for SSE
		# its own event is the per-chunk feed; `read` covers Ollama's NDJSON and
		# the application/json fallback. Both feed the same frame parser.
		$tx->res->content->on(sse => sub {
			my ($content, $event) = @_;
			return unless ref $event eq 'HASH';
			$stream_sse = $streamed = 1;
			# Mojo has already parsed the frame (and joined its data lines), so
			# feed the JSON straight to the provider delta reader; handing it back
			# as a synthetic `data:` line would break a multi-line payload.
			my $obj = eval { decode_json($event->{'text'} // '') };
			if (ref $obj eq 'HASH') {
				$usage_take->($obj);
				$take->(&ai_stream_frame($provider, $obj));
			}
		});
		$tx->res->content->on(read => sub {
			my ($content, $bytes) = @_;
			return if $stream_sse;
			my $ctype = lc($tx->res->headers->content_type // '');
			if ($ctype =~ m{^text/event-stream} || $ctype =~ m{ndjson}) {
				$streamed = 1;
				$take->(&ai_stream_feed($provider, \$stream_buffer, $bytes, $usage_take));
			}
			else { $stream_raw .= $bytes }
		});
	}
	# Hold one provider slot for the whole call (including its retries and a
	# streamed body); leaving this sub releases it.
	my ($slot_guard, $slot_err) = &ai_provider_slot_acquire($provider, $opt);
	return (undef, 'the ' . $provider . ' provider is at its concurrency limit')
		if defined $slot_err && length $slot_err;
	$ua->start($tx);
	if ($tx->error) {
		my $why = $tx->error->{'message'} // 'no answer';
		if ($provider eq 'ollama') {
			# A local stall is named as one: the caller's next step is to look at
			# the daemon, not at a key or a network, and the turn should fall back
			# now rather than after the old five-minute silence.
			my $timeout = &ai_ollama_timeout($role);
			return (undef, $why =~ /timeout|timed out/i
				? 'the local model stalled (no answer within ' . $timeout->{'inactivity'} . 's): ' . $why
				: 'the local model did not answer: ' . $why);
		}
		return (undef, 'could not reach the model: ' . $why);
	}
	# A provider that closes without the final blank line would leave its last
	# frame in the buffer; flush it once before reading the result.
	if ($streamed && length $stream_buffer) {
		$take->(&ai_stream_feed($provider, \$stream_buffer, $provider eq 'ollama' ? "\n" : "\n\n", $usage_take));
	}
	my $res = $tx->res;
	# A model that does not understand the thinking knob (an older local model, a
	# provider that never adopted the field) must not cost the call: put the same
	# request on the wire again without it and carry on.
	my $carried_think = (length $level || exists $payload->{'think'} || exists $payload->{'reasoning_effort'}) ? 1 : 0;
	if ($carried_think && !$res->is_success && $res->code == 400 && ($res->body || '') =~ /reason|think|unknown|unrecognized|unsupported|invalid/i) {
		my $tx2 = $ua->build_tx(POST => $url => $headers => json => $payload_plain);
		$ua->start($tx2);
		# The retry is a fresh plain reply; forget whatever the first attempt fed,
		# usage included, or its half-counted frame would be banked beside this one.
		($streamed, $stream_sse, $stream_raw, $stream_text, $stream_reasoning, $stream_buffer) = (0, 0, '', '', '', '');
		($stream_in, $stream_out, $stream_cached, $stream_write) = (undef, undef, undef, undef);
		&subs::privacy_filter_stream_reset($privacy_state) if $privacy_state;
		$res = $tx2->res unless $tx2->error;
		$log->info('AI: ' . $model . ' answered 400 to the thinking knob (' . (length $level ? $level : 'off') . '); the call was retried without it') if defined $log;
	}
	# The mirror case: a provider that refuses the output ceiling itself - a
	# model whose own maximum is under the ask, or OpenAI's reasoning models
	# that want max_completion_tokens instead of max_tokens. Put the call on
	# the wire once more with the ceiling renamed, halved (Anthropic, where
	# the field is required) or dropped, rather than losing the whole call
	# to a budget the caller never chose by hand.
	if (!$res->is_success && ($res->code || 0) == 400
		&& ($res->body || '') =~ /max_tokens|max_completion_tokens|maxOutputTokens|output.{0,20}too (?:large|many)|exceeds.{0,30}max/i) {
		my $retry_body = { %{$payload} };
		delete $retry_body->{'stream'};
		delete $retry_body->{'stream_options'};
		if ($provider eq 'anthropic') {
			my $ask = int(($retry_body->{'max_tokens'} || 2048) / 2);
			$retry_body->{'max_tokens'} = $ask < 1024 ? 1024 : $ask;
		}
		elsif ($provider eq 'openai' && exists $retry_body->{'max_tokens'}) {
			$retry_body->{'max_completion_tokens'} = delete $retry_body->{'max_tokens'};
		}
		elsif ($provider eq 'google' && ref $retry_body->{'generationConfig'} eq 'HASH') {
			$retry_body->{'generationConfig'} = { %{ $retry_body->{'generationConfig'} } };
			delete $retry_body->{'generationConfig'}{'maxOutputTokens'};
		}
		else {
			delete $retry_body->{'max_tokens'};
		}
		my $tx3 = $ua->build_tx(POST => $url => $headers => json => $retry_body);
		$ua->start($tx3);
		($streamed, $stream_sse, $stream_raw, $stream_text, $stream_reasoning, $stream_buffer) = (0, 0, '', '', '', '');
		($stream_in, $stream_out, $stream_cached, $stream_write) = (undef, undef, undef, undef);
		&subs::privacy_filter_stream_reset($privacy_state) if $privacy_state;
		$res = $tx3->res unless $tx3->error;
		$log->info('AI: ' . $model . ' answered 400 to the output ceiling; the call was retried with it adjusted') if defined $log;
	}
	unless ($res->is_success) {
		my $body = substr($res->body || $stream_raw, 0, 500);
		# A new-user free trial that is used up (or Free Quota Only being on) is one
		# model's quota, not the account's credit: every other model keeps its own
		# trial, so do not stand the whole provider down. Say what happened so the
		# person can pick another trial model instead of guessing.
		if (&ai_trial_exhausted($body)) {
			return (undef, 'this model\'s free trial is used up (or Free Quota Only is on); pick another free-trial model');
		}
		# out of credit reads the same at every provider: stand the bucket down, so
		# the panel hides its paid models and chat steps down to a free one
		if ($res->code == 402 || $body =~ /(insufficient|credit|billing|payment|out of funds|no funds|balance|arrear|exceeded your current quota|exceeded your quota)/i) {
			&ai_bucket_mark_unavailable(&ai_model_bucket($model), $res->code . ' ' . $body);
		}
		else {
			# a rate limit clears on the provider's own clock: pause the bucket for
			# exactly that long, so the next call steps down instead of hammering it
			my $retry_after = $res->headers->header('retry-after');
			my ($pause, $why) = &ai_limit_pause($res->code, $retry_after, $body);
			&ai_bucket_mark_unavailable(&ai_model_bucket($model), $res->code . ' ' . ($why || ''), $pause) if defined $pause;
		}
		return (undef, 'the model answered ' . $res->code . ': ' . substr($res->body || $stream_raw, 0, 200));
	}
	&subs::privacy_filter_stream_finish($privacy_state, $sink) if $privacy_state && $sink && $streamed;
	if ($privacy_state && $streamed) {
		$stream_text = &subs::privacy_filter_restore($stream_text, $privacy_state);
		$stream_reasoning = &subs::privacy_filter_restore($stream_reasoning, $privacy_state);
	}
	my $body;
	if ($streamed) {
		$body = { '__streamed' => 1, 'text' => $stream_text, 'reasoning' => $stream_reasoning };
	}
	elsif ($wants_stream && length $stream_raw) {
		$body = eval { decode_json($stream_raw) } || {};
	}
	else {
		$body = eval { return $res->json } || {};
	}
	$body->{'__privacy'} = $privacy_state if $privacy_state && !$streamed && $privacy_state->{'replaced'} && ref $body eq 'HASH';
	# Account what the call cost, so the error watch can log its spend and stop
	# when the day's purse is empty. A streamed reply has no final body, so its
	# usage came out of the frames above; a whole reply is read from the body.
	# Providers differ in shape - an OpenAI-style usage, Cloudflare's own, a bare
	# Ollama's counters - so the parse lives in one place that knows all of them.
	my ($in, $out, $cached, $cache_write);
	if ($streamed) {
		($in, $out, $cached, $cache_write) = ($stream_in, $stream_out, $stream_cached, $stream_write);
		my ($body_in, $body_out, $body_cached, $body_write) = &ai_usage_tokens($body);
		$in = $body_in unless defined $in;
		$out = $body_out unless defined $out;
		$cached = $body_cached unless defined $cached;
		$cache_write = $body_write unless defined $cache_write;
	}
	else { ($in, $out, $cached, $cache_write) = &ai_usage_tokens($body); }
	$ai_tokens->{'calls'}++;
	$ai_tokens->{'in'} += ($in // 0);
	$ai_tokens->{'out'} += ($out // 0);
	$ai_tokens->{'unmetered'}++ unless defined $in || defined $out;
	# Bank the usage per call with its minute, model and role, so the balance chart
	# can put a token count against the minute an account fell in and say which
	# model and role spent it. A provider that reported no usage is skipped rather
	# than banked as zero, so "no tokens" stays distinguishable from "not metered".
	# The caller's $opt names the app and run this call served (and may carry a
	# sink), so a streamed turn's usage is filed under the same case.
	my %spend_opt = (ref $opt eq 'HASH' ? %{$opt} : ());
	$spend_opt{'cached'} = $cached // 0;
	$spend_opt{'cache_write'} = $cache_write // 0;
	$spend_opt{'ms'} = int((Time::HiRes::time() - $t0) * 1000);
	&subs::ai_spend_note($provider, $in, $out, $real, $role, \%spend_opt);
	return ($body, undef);
}

# The reply as parts, so a caller can take more than the words (an image a
# multimodal model returns, and the shape to grow into audio/video later). A paid
# model whose bucket is stood down steps down to a free one here, so every caller
# gets the fallback.
sub ai_chat_parts {
	my ($model, $messages, $thinking, $role, $opt) = @_;
	my $no_fallback = (ref $opt eq 'HASH' && $opt->{'ping'}) ? 1 : 0;
	if (!$no_fallback && &ai_model_paid($model) && !&ai_bucket_available(&ai_model_bucket($model))) {
		my $free = &ai_free_model();
		if ($free) { &subs::say_it('AI: ' . $model . ' is stood down (no credit); using the free model ' . $free); $model = $free; }
	}
	my ($body, $err) = &ai_chat_raw($model, $messages, $thinking, $role, $opt);
	# The record moves only when a call answered. It used to be stamped before
	# the error check, so a failed call left "last model" naming a model that
	# never replied - one reason a device reported it had got an answer.
	# a fresh credit failure (marked down inside the call) also falls back, once
	if ($err && !$no_fallback && &ai_model_paid($model)) {
		my $free = &ai_free_model();
		if ($free && $free ne $model) {
			my ($body2, $err2) = &ai_chat_raw($free, $messages, $thinking, $role, $opt);
			if (!$err2) { ($body, $err) = ($body2, undef); $model = $free; $ai_last_model = $model; &subs::say_it('AI: answered with the free model ' . $free); }
		}
	}
	return (undef, $err) if $err;
	$ai_last_model = $model;
	# The answer and the working beside it: reasoning first, then the reply, so
	# a caller that reads parts in order sees the thinking before the answer.
	# Media is appended below. A streamed reply already arrived as deltas and
	# carries its own two fields in place of a provider body.
	my @parts;
	if (ref $body eq 'HASH' && $body->{'__streamed'}) {
		push @parts, { type => 'reasoning', text => $body->{'reasoning'} }
			if defined $body->{'reasoning'} && length $body->{'reasoning'};
		push @parts, { type => 'text', text => $body->{'text'} }
			if defined $body->{'text'} && length $body->{'text'};
	}
	else { @parts = @{ &ai_response_parts($body) }; }
	# media the model drew or returned: OpenAI-style images/audio/video, Gemini
	# inline_data (any mime), Anthropic media blocks. The type is read off the
	# mime, so a caller can ask for the part it wants (image/audio/video).
	foreach my $u ( @{ $body->{'choices'}->[0]->{'message'}->{'images'} || [] } ) {
		my $url = (ref $u eq 'HASH') ? ($u->{'image_url'}->{'url'} || $u->{'url'}) : $u;
		push @parts, { type => 'image', url => $url } if $url;
	}
	my $msg = $body->{'choices'}->[0]->{'message'} || $body->{'result'}->{'choices'}->[0]->{'message'} || {};
	foreach my $field ( qw/audio video/ ) {
		my $m = $msg->{$field};
		next unless $m;
		if (ref $m eq 'HASH') {
			push @parts, { type => $field, url => $m->{'url'} } if $m->{'url'};
			push @parts, { type => $field, mime => $m->{'mime'} || $m->{'mime_type'}, data => $m->{'data'} } if $m->{'data'};
		}
		elsif (!ref $m && length $m) {
			push @parts, { type => $field, url => $m };
		}
	}
	foreach my $p ( @{ $body->{'candidates'}->[0]->{'content'}->{'parts'} || [] } ) {
		next unless $p->{'inline_data'};
		my $mime = $p->{'inline_data'}->{'mime_type'} || '';
		my $type = ($mime =~ m{^audio/}) ? 'audio' : ($mime =~ m{^video/}) ? 'video' : 'image';
		push @parts, { type => $type, mime => $mime, data => $p->{'inline_data'}->{'data'} };
	}
	if (ref $body->{'content'} eq 'ARRAY') {
		foreach my $b ( @{ $body->{'content'} } ) {
			my $bt = $b->{'type'} || '';
			next unless $b->{'source'} && ($bt eq 'image' || $bt eq 'audio' || $bt eq 'video');
			push @parts, { type => $bt, mime => $b->{'source'}->{'media_type'}, data => $b->{'source'}->{'data'} };
		}
	}
	return (\@parts, undef);
}

sub ai_chat {
	my ($model, $messages, $thinking, $role, $opt) = @_;
	my ($parts, $err) = &ai_chat_parts($model, $messages, $thinking, $role, $opt);
	return (undef, $err) if $err;
	my $text = join '', map { $_->{'text'} } grep { ($_->{'type'} || '') eq 'text' } @{$parts || []};
	return ($text, ($text && length $text) ? undef : 'the model returned nothing readable');
}

# The picture the Vision Test sends: a small solid colour and its name. The
# colour is picked per press, so a model that reads the picture says the right
# one; a text model that cannot see answers another colour or nothing. Each
# colour also accepts the shades a model may name instead ("goldenrod" for
# yellow): the right hue proves the picture was read, and the exact word need
# not match. Returns (png_bytes, colour_name, accepted_words).
sub ai_vision_test_image {
	my @colours = (
		[ 'red',    qr/red|crimson|scarlet|vermilion|cherry/i,             [ 210,  40,  40 ] ],
		[ 'green',  qr/green|lime|emerald|olive|moss/i,                    [  40, 160,  70 ] ],
		[ 'blue',   qr/blue|azure|navy|cobalt|indigo/i,                    [  40,  80, 210 ] ],
		[ 'yellow', qr/yellow|gold|golden|goldenrod|amber|lemon|mustard/i, [ 235, 200,  30 ] ],
	);
	my ($name, $words, $rgb) = @{ $colours[ int(rand(@colours)) ] };
	my ($w, $h) = (32, 32);
	my $raw = join '', map { "\0" . (pack('C3', @$rgb) x $w) } 1 .. $h;
	require Compress::Zlib;
	my $chunk = sub {
		my ($type, $data) = @_;
		my $body = $type . $data;
		return pack('N', length $data) . $body . pack('N', Compress::Zlib::crc32($body));
	};
	my $png = "\x89PNG\r\n\x1a\n"
		. $chunk->('IHDR', pack('NNCCCCC', $w, $h, 8, 2, 0, 0, 0))
		. $chunk->('IDAT', Compress::Zlib::compress($raw))
		. $chunk->('IEND', '');
	return ($png, $name, $words);
}

# The Plat panel's Test button: ask the chosen model to prove it can answer.
# A chat model is told one small thing and its reply is reported; Vision is sent
# a small solid-colour picture and must name the colour; the generation roles are
# asked for a tiny file of their own kind, and transcription gets half a second
# of silence. The chat path calls the model itself
# (ai_chat_raw) rather than ai_chat_parts so a paid model that is stood down is
# still tried and a bad key or a name that no longer exists is reported instead
# of being papered over by the free-model fallback. Returns (ok, message).
sub ai_model_test {
	my ($model, $role) = @_;
	$model = '' unless defined $model;
	$model =~ s/^\s+|\s+$//g;
	return (0, 'Pick a model first.') unless length $model;
	return &subs::ai_transcribe_test($model) if $role eq 'transcription_assistant';
	my %gen = (
		text_to_image_assistant => 'image',
		text_to_audio_assistant => 'audio',
		text_to_video_assistant => 'video',
		image_edit_assistant    => 'image-edit',
	);
	if (my $kind = $gen{$role}) {
		my %ask = (
			image       => 'A single small red square on a white background.',
			'image-edit' => 'Make the square blue.',
			audio       => 'Say the word OK.',
			video       => 'A red square for one second.',
		);
		if ($kind eq 'image-edit') {
			my ($png) = &subs::ai_vision_test_image();
			my ($bytes, $mime, $err) = &subs::ai_image_edit({
				prompt => $ask{'image-edit'},
				image  => encode_base64($png, ''),
				mime   => 'image/png',
				model  => $model,
			});
			return (0, $err || 'the model returned no image') unless defined $bytes && length $bytes;
			return (1, 'the model returned an image (' . &subs::data_size(length $bytes) . ')');
		}
		my ($bytes, $mime, $err) = $kind eq 'image'
			? &subs::ai_text_to_image({ prompt => $ask{$kind}, model => $model })
			: &subs::ai_text_to_media($kind, { prompt => $ask{$kind}, model => $model });
		return (0, $err || 'the model returned no ' . $kind) unless defined $bytes && length $bytes;
		my %noun = ( image => 'an image', audio => 'audio', video => 'a video' );
		return (1, 'the model returned ' . $noun{$kind} . ' (' . &subs::data_size(length $bytes) . ')');
	}
	my $readable = sub {
		my ($body) = @_;
		my $text = &ai_response_text($body);
		$text = '' unless defined $text;
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		return ('', '') unless length $text;
		my $long = length($text) > 80;
		return (substr($text, 0, 80) . ($long ? "\x{2026}" : ''), $text);
	};

	# Vision is tested with a picture, not a line. A vision-only model has
	# nothing to answer from a text-only turn (moondream, llava), and a chat
	# model that answers one proves nothing about seeing. The picture is one
	# solid colour; the reply is checked against the colour it really is.
	if ($role eq 'visual_assistant') {
		my ($png, $colour, $words) = &ai_vision_test_image();
		$words = qr/\Q$colour\E/i unless ref $words eq 'Regexp';
		my ($body, $err) = &ai_chat_raw(
			$model,
			[ {
				role => 'user',
				content => 'This is a connection test. The image is one solid colour. Reply with that colour\'s name and nothing else.',
				images => [ { data => encode_base64($png, ''), mime => 'image/png' } ],
			} ],
			undef,
			$role,
		);
		return (0, $err || 'the model returned nothing') if $err;
		my ($shown, $text) = $readable->($body);
		return (0, 'the model returned nothing readable') unless length $text;
		return (1, 'the model saw: ' . $shown) if $text =~ /\b(?:$words)\b/i;
		return (0, 'the model answered: ' . $shown . ' but the test image was ' . $colour . ', so it did not read it');
	}

	my ($body, $err) = &ai_chat_raw(
		$model,
		[ { role => 'user', content => 'This is a connection test. Reply with the single word OK.' } ],
		undef,
		$role,
	);
	return (0, $err || 'the model returned nothing') if $err;
	my ($shown, $text) = $readable->($body);
	return (0, 'the model returned nothing readable') unless length $text;
	return (1, 'the model answered: ' . $shown);
}

# ---- the intelligence test ------------------------------------------------
# A model can answer "OK" and still be useless as an agent. This one short turn
# checks the things an agent in this house actually has to do: obey a JSON shape,
# count, know a date, know a word in another language, and turn a schedule
# sentence into the house's plan. It is deliberately one call, so choosing a
# model does not cost a conversation.

sub ai_qualify_prompt {
	return 'You are being checked before this house gives you a job. Answer all of it in ONE JSON object and nothing else: '
		. '{"sum":<17+23>,"product":<17*23>,"weekday":"<the weekday 2027-07-24 falls on>",'
		. '"thursday_es":"<the Spanish word for Thursday>",'
		. '"schedule":{"weekdays":[...],"hours":[...],"until":"YYYY-MM-DD"}}. '
		. 'For "schedule", turn "every Thursday from 3pm to 6pm until 2027-07-24" into weekdays as lower-case short names, '
		. 'hours as 24-hour clock integers, and that until date. '
		. 'Reply with the JSON object only; no prose, no code fence.';
}

# Seven checks: two numbers, the weekday, the Spanish word and the three parts
# of the schedule. Prose or a code fence around the object is tolerated, as it is
# everywhere else the house reads a model answer.
sub ai_qualify_grade {
	my ($answer) = @_;
	my $plan = &json_from_model($answer);
	$plan = {} unless ref $plan eq 'HASH';
	my @missed;
	my $check = sub { push @missed, $_[0] unless $_[1] };
	$check->('sum', defined $plan->{'sum'} && "$plan->{'sum'}" =~ /^\s*40\s*$/);
	$check->('product', defined $plan->{'product'} && "$plan->{'product'}" =~ /^\s*391\s*$/);
	$check->('weekday', defined $plan->{'weekday'} && $plan->{'weekday'} =~ /\bsat(?:urday)?\b/i);
	$check->('Spanish', defined $plan->{'thursday_es'} && $plan->{'thursday_es'} =~ /jueves/i);
	my $sched = ref $plan->{'schedule'} eq 'HASH' ? $plan->{'schedule'} : {};
	my @wd = map { lc } grep { defined } @{ ref $sched->{'weekdays'} eq 'ARRAY' ? $sched->{'weekdays'} : [] };
	$check->('weekdays', scalar( grep { $_ eq 'thu' || $_ eq 'thursday' } @wd ));
	my %hr = map { $_ + 0 => 1 } grep { defined && /^\d+$/ } @{ ref $sched->{'hours'} eq 'ARRAY' ? $sched->{'hours'} : [] };
	# "3pm to 6pm" is 15 and 16 to this house, but a model that answers with the
	# span's ends (15 and 18) has read the words correctly; either earns the check.
	$check->('hours', $hr{15} && ($hr{16} || $hr{18}));
	$check->('until', defined $sched->{'until'} && $sched->{'until'} =~ /^\s*2027-07-24\s*$/);
	my $total = 7;
	my $score = $total - scalar @missed;
	my $message = $score == $total
		? 'all ' . $total . ' checks passed - a good fit for an agent'
		: $score <= 2
			? $score . '/' . $total . ' - too weak for an agent: missed ' . join(', ', @missed)
			: $score . '/' . $total . ' - missed ' . join(', ', @missed);
	return { score => $score, total => $total, missed => \@missed, message => $message };
}

# Run the test against one model. The answer is kept short, so a model that
# rambles is cut down before it reaches the panel.
sub ai_model_qualify {
	my ($model, $role) = @_;
	$model = '' unless defined $model;
	$model =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'Pick a model first.' } unless length $model;
	my ($body, $err) = &ai_chat_raw(
		$model,
		[ { role => 'system', content => 'You are answering a short qualification test. Reply with exactly one JSON object.' },
		  { role => 'user', content => &ai_qualify_prompt() } ],
		undef,
		$role,
	);
	return { ok => 0, error => ($err || 'the model returned nothing') } if $err;
	my $text = &ai_response_text($body);
	$text = '' unless defined $text;
	# a provider that hands back a small object instead of the words is unwrapped
	# by ai_response_text already; this is the last guard for a stray reference
	$text = '' if ref $text;
	return { ok => 0, error => 'the model returned nothing readable' } unless $text =~ /\S/;
	my $grade = &ai_qualify_grade($text);
	return { ok => 1, model => $model, %{$grade}, answer => substr($text, 0, 800) };
}

# The day's result for a role and model, so a panel reopens with the score and a
# dropdown picked twice in a day does not spend a second call.
sub ai_qualify_cached {
	my ($role, $model) = @_;
	return undef unless defined $role && length $role && defined $model && length $model;
	my $hit = eval { &cache_get({ app => '__president', context => 'ai_qualify', subcontext => $role . '|' . $model }) };
	return undef unless ref $hit eq 'HASH' && ref $hit->{'result'} eq 'HASH';
	return undef unless ($hit->{'day'} || '') eq &day_key(&rightNow());
	return $hit->{'result'};
}

sub ai_qualify_store {
	my ($role, $model, $result) = @_;
	return 0 unless ref $result eq 'HASH' && $result->{'ok'};
	eval { &cache_set({ app => '__president', context => 'ai_qualify', subcontext => $role . '|' . $model, warranty => '1d' }, { day => &day_key(&rightNow()), result => $result }) };
	return 1;
}

# the same wire pen_message uses, but the answer is read whole: the evaluation
# is a report, not a conversation
# The thinking levels the Plat panel stores: none means "let the model answer
# as it always has" (no field is added anywhere).
sub ai_thinking_level {
	my $v = shift;
	return '' unless defined $v && length $v;
	return $v if $v =~ /^(?:low|high|max)$/;
	return '';
}

# Whether a model reasons before it answers - whether the thinking knob (see
# ai_chat_raw) means anything to it. No provider publishes this, so it is read
# from the model id: the reasoning families by name. A model not named here
# simply never offers the choice, and a level sent to a model that ignores the
# knob is still caught (a 400) and the call retried without it, so a miss costs
# nothing. Names are given without their provider: prefix.
sub ai_model_thinks {
	my ($model) = @_;
	return 0 unless defined $model && length $model;
	if ($model =~ /^custom_[a-z0-9_]+:/) {
		my $custom = eval { &subs::ai_custom_model_spec($model) };
		if (ref $custom eq 'HASH') {
			my $eff = $custom->{'reasoning_effort'};
			return 1 if defined $eff && !ref $eff && $eff =~ /\S/ && $eff !~ /^(?:none|off|false|0)$/i;
			my $c = ref $custom->{'capabilities'} eq 'HASH' ? $custom->{'capabilities'} : {};
			return 1 if $c->{'interleaved_reasoning'} || $c->{'reasoning'};
		}
	}
	my $v = lc $model;
	$v =~ s/^\@cf\///;   # Cloudflare's own @cf/... ids
	$v =~ s/^ollama_cloud://;   # the direct cloud transport's prefix
	# strip a leading provider: only when it names a real provider, so an Ollama
	# tag (qwen3:8b) keeps the colon that carries its size
	foreach my $p ( @{ &subs::ai_providers() } ) {
		my $id = $p->{'id'};
		if ($v =~ /^\Q$id\E:(.*)$/) { $v = $1; last; }
	}
	return 1 if $v =~ /(?:^|[-_.\/])(?:o1|o3|o4|gpt-5|qwq|qwen[34]|glm|kimi|minimax|magistral|gpt-oss|deepseek-(?:r1|reasoner|v4-pro|v4(?:\.\d+)?-flash|flash)|reason|thinking)(?:$|[-_.:\/])/;
	return 1 if $v =~ /^claude/ && $v =~ /(?:3[.-]7|[4-9])/;
	return 1 if $v =~ /^(?:gemini-(?:2\.5|3)|grok-(?:3|4))/;
	return 0;
}

# The thinking effort chosen in Configure -> Plat beside a role's model, '' when
# none is set. The Coding agent's own coding_thinking predates the per-role
# settings, so it is read as that one role's fallback.
sub ai_role_thinking {
	my ($role) = @_;
	return '' unless defined $role && length $role;
	my $v = &subs::setting_grabber({ app => 'mail', setting => $role . '_thinking' });
	$v = &subs::setting_grabber({ app => 'mail', setting => 'coding_thinking' }) if (!defined $v || !length $v) && $role eq 'coding_assistant';
	return defined $v ? $v : '';
}

# Whether a device lets a role think: the off switch kept under Configure ->
# Misc (the `thinking_off` setting) names the roles it silences, comma-separated.
# A device with no switch reads as allowing every role, and two roles also carry
# their own long-standing 'off' in their role setting (the Coding agent's
# `coding_thinking_off` and the Guide's `guide_thinking_off`), which absent means
# on. Those two are spelled here because the panels that write them are not the
# switch above.
sub ai_role_thinking_allowed {
	my ($role, $device) = @_;
	return 1 unless defined $role && length $role;
	$device = &subs::device_setter() unless defined $device && length $device;
	my $switch = &subs::setting_grabber({ app => 'misc', setting => 'thinking_off', device => $device });
	foreach my $off ( split /[,\s]+/, ($switch // '') ) {
		return 0 if length $off && $off eq $role;
	}
	my %own = ( coding_assistant => 'coding_thinking_off', help_assistant => 'guide_thinking_off' );
	if (my $key = $own{$role}) {
		return 0 if ((&subs::setting_grabber({ app => 'mail', setting => $key }) // '') eq 'off');
	}
	return 1;
}

# The level every call actually carries for a role: the one chosen in Plat,
# unless this device has turned that role's thinking off, when it is none. The
# callers that pass a level to ai_chat_parts directly (the Coding run, a
# subagent) read this one; ai_chat_parts_role drops a level it was handed for a
# silenced role itself.
sub ai_role_thinking_effective {
	my ($role) = @_;
	return '' unless &ai_role_thinking_allowed($role);
	return &ai_role_thinking($role);
}

# The primary and fallback models chosen for a role (the fallback list is the
# same catalogue minus the primary, set in Configure -> Plat). A caller retries
# the fallback when the primary is down. whisper.cpp is the transcription role's
# own final fallback, read in whisper_transcribe.
sub ai_role_models {
	my ($role) = @_;
	my $primary = &subs::setting_grabber({ app => 'mail', setting => $role });
	# a role set house-wide from another machine answers when this one has no row
	$primary = &subs::setting_grabber({ app => 'mail', setting => $role, device => 'all' })
		unless defined $primary && length $primary;
	# A House role bound to a character uses that character's resolved model;
	# external agents (Zed MCP) keep their own host model and only display it.
	my $char = &subs::setting_grabber({ app => 'mail', setting => $role . '_character' });
	if (defined $char && !ref $char && length $char) {
		my $bind = eval { &subs::agent_peasant_resolve_model($char, role => $role) };
		$primary = $bind->{'model'} if ref $bind eq 'HASH' && defined $bind->{'model'} && length $bind->{'model'};
	}
	my $fallback = &subs::setting_grabber({ app => 'mail', setting => $role . '_fallback' });
	$fallback = &subs::setting_grabber({ app => 'mail', setting => $role . '_fallback', device => 'all' })
		unless defined $fallback && length $fallback;
	return (defined $primary ? $primary : '', defined $fallback ? $fallback : '');
}

# One role's chat call. Before it is made, the Crew places it (crew::choose_model):
# a role naming a peer that no longer holds the model, a paid bucket that is
# stood down, or a local model this device never pulled is answered by what the
# house can actually reach, and a peer's own Ollama carries the call. The call
# still retries the role's fallback (then the primary) when the placed model
# errors - an outage is not a placement mistake. A role with nothing viable is
# reported rather than sent to a model that cannot answer.
sub ai_chat_parts_role {
	my ($role, $messages, $thinking, $opt) = @_;
	my ($primary, $fallback) = &ai_role_models($role);
	return (undef, "no $role model is set") unless $primary;
	# a device that has switched this role's thinking off carries no level, whatever
	# the caller handed in; nothing else about the call changes
	$thinking = '' unless &ai_role_thinking_allowed($role);
	my ($placed, $placed_why, $placed_ok);
	eval { require './perl/crew.pl' } unless defined &crew::choose_model;
	if (defined &crew::choose_model) {
		my @chosen = eval { &crew::choose_model($role) };
		if ($@) {
			# A roster or advert read that failed is not a reason to stop calling:
			# fall back to the configured model, which is the old behaviour.
			$log->info('AI: role ' . $role . ' could not be placed: ' . ($@ =~ s/\s+/ /gr)) if $log;
		}
		else {
			$placed_ok = 1;
			($placed, $placed_why) = @chosen;
		}
	}
	if (!$placed_ok) { $placed = $primary; }
	elsif (!defined $placed || !length $placed) {
		return (undef, "no viable model for $role: " . ($placed_why || 'nothing is reachable'));
	}

	my $device = &ai_model_device($placed);
	$log->info('AI: role ' . $role . ' placed on ' . $placed . ' on ' . ($device || &device_setter())) if $log;
	if ($placed ne $primary && $placed_why) {
		$log->info('AI: role ' . $role . ' left ' . $primary . ': ' . $placed_why) if $log;
	}

	my ($parts, $err) = &ai_chat_parts($placed, $messages, $thinking, $role, $opt);
	return ($parts, undef) unless $err;
	foreach my $next ( grep { defined $_ && length $_ && $_ ne $placed } ($fallback, $primary) ) {
		&subs::say_it('AI: ' . $role . ' failed (' . $err . '); trying ' . $next);
		my ($next_parts, $next_err) = &ai_chat_parts($next, $messages, $thinking, $role, $opt);
		return ($next_parts, undef) unless $next_err;
		($parts, $err) = ($next_parts, $next_err);
	}
	return (undef, $err);
}

sub ai_chat_role {
	my ($role, $messages, $thinking, $opt) = @_;
	my ($parts, $err) = &ai_chat_parts_role($role, $messages, $thinking, $opt);
	return (undef, $err) if $err;
	my $text = join '', map { $_->{'text'} } grep { ($_->{'type'} || '') eq 'text' } @{$parts || []};
	return ($text, ($text && length $text) ? undef : 'the model returned nothing readable');
}

sub evaluation_model_call_role {
	my ($role, $system, $user, $thinking, $opt) = @_;
	return &ai_chat_role($role, [ { role => 'system', content => $system }, { role => 'user', content => $user } ], $thinking, $opt);
}

# The same retry, for a caller that already holds its primary (the Guide's
# per-session model, the Coding agent's own fallback): primary first, then the
# role's fallback setting.
#
# A model id stored in a conversation or role is a preference. Before the call,
# resolve it against what this machine can reach: a peer model (@host/<model>)
# runs here when this host holds it or its cloud form, and a cloud/API id is
# kept when the key is here. A resolver that is unavailable, or that cannot
# answer, leaves the id alone, so the old behaviour is still the fallback.
our %ai_resolve_logged;

sub ai_chat_parts_with_fallback {
	my ($primary, $fallback, $messages, $thinking, $role, $opt) = @_;
	return (undef, 'no model given') unless $primary;
	eval { require './perl/crew.pl' } unless defined &crew::resolve_model;
	if (defined &crew::resolve_model) {
		my $place = sub {
			my ($want) = @_;
			return $want unless defined $want && length $want;
			my ($placed, $why) = eval { &crew::resolve_model($want) };
			return $want if $@ || !defined $placed || !length $placed;
			if ($placed ne $want) {
				# Logged, not spoken: this runs on the first model call of
				# every Coding run (and Guide turn), and announcing the
				# resolved model aloud on each Enter lent the house voice
				# to a routing detail nobody asked to hear.
				$log->info('AI: ' . ($role || 'AI') . ': ' . $want . ' placed as ' . $placed . ' (' . ($why || 'resolved') . ')')
					if $log && !$ai_resolve_logged{$want}++;
			}
			return $placed;
		};
		$primary = $place->($primary);
		$fallback = $place->($fallback) if defined $fallback && length $fallback;
	}
	my ($parts, $err) = &ai_chat_parts($primary, $messages, $thinking, $role, $opt);
	if (!$err && $fallback && $fallback ne $primary) {
		# A model can return an empty body without an error (a provider hiccup, or
		# reasoning with no answer). That is not a usable answer either, so the
		# fallback gets the same chance as it does on a transport error.
		my $usable = grep {
			ref $_ eq 'HASH' && (
				(($_->{'type'} // '') eq 'text' && defined $_->{'text'} && length $_->{'text'})
				|| (($_->{'type'} // '') =~ /^(?:image|audio|video)$/)
			)
		} @{$parts || []};
		unless ($usable) {
			$err = 'the model returned nothing readable';
		}
	}
	return ($parts, undef) unless $err;
	if ($fallback && $fallback ne $primary) {
		&subs::say_it('AI: ' . $primary . ' failed (' . $err . '); trying the fallback ' . $fallback);
		return &ai_chat_parts($fallback, $messages, $thinking, $role, $opt);
	}
	return (undef, $err);
}

sub evaluation_model_call_with_fallback {
	my ($primary, $fallback, $system, $user, $thinking, $role, $opt) = @_;
	return &ai_chat_with_fallback($primary, $fallback, [ { role => 'system', content => $system }, { role => 'user', content => $user } ], $thinking, $role, $opt);
}

sub ai_chat_with_fallback {
	my ($primary, $fallback, $messages, $thinking, $role, $opt) = @_;
	my ($parts, $err) = &ai_chat_parts_with_fallback($primary, $fallback, $messages, $thinking, $role, $opt);
	return (undef, $err) if $err;
	my $text = join '', map { $_->{'text'} } grep { ($_->{'type'} || '') eq 'text' } @{$parts || []};
	return ($text, ($text && length $text) ? undef : 'the model returned nothing readable');
}

sub evaluation_model_call {
	my ($model, $system, $user, $thinking, $role, $opt) = @_;
	return &subs::ai_chat($model, [ { role => 'system', content => $system }, { role => 'user', content => $user } ], $thinking, $role, $opt);
}

# Whether this machine can actually run the evaluation right now. The wish to
# evaluate is shared but the queue is per-machine, so a machine with no ollama,
# no model, or no key would otherwise run the night and answer with a connection
# error. A blank model is never available.
sub evaluation_model_available {
	my ($model) = @_;
	return 0 unless $model;
	eval { require './perl/crew.pl' } unless defined &crew::abilities;
	my $provider = &ai_model_provider($model);
	if ($provider eq 'cloudflare') {
		my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token' ] });
		return ($settings->{'cloudflare_account'} && $settings->{'cloudflare_token'}) ? 1 : 0;
	}
	# Ollama's cloud is called directly with the house key, so every device that
	# has the key can reach it even with no local daemon. The role chooser
	# already placed the model; this is the same readiness the provider card uses.
	if ($provider eq 'ollama_cloud') {
		return &ai_provider_ready('ollama_cloud') ? 1 : 0;
	}
	# A peer's own Ollama: the advert is the truth, so a model the peer no
	# longer lists is not called, however recently the role named it.
	if ($provider eq 'ollama_remote') {
		my ($device, $bare) = $model =~ /^\@([^\/]+)\/(.+)$/;
		return 0 unless defined $device && length $device && length $bare;
		my $advert = eval { defined &crew::advert_get ? &crew::advert_get($device) : undef };
		return 0 unless $advert && ref $advert->{'abilities'} eq 'HASH';
		foreach my $m ( @{ $advert->{'abilities'}->{'ollama_models'} || [] } ) {
			return 1 if $m eq $bare;
		}
		return 0;
	}
	if (&subs::ai_provider_is_custom($provider)) {
		return &ai_provider_ready($provider) ? 1 : 0;
	}
	if ($provider ne 'ollama') {
		my %key = ( openai => 'openai_key', anthropic => 'anthropic_key', google => 'google_key', xai => 'xai_key', mistral => 'mistral_key', cohere => 'cohere_key', groq => 'groq_key', openrouter => 'openrouter_key', deepseek => 'deepseek_key', opencode => 'opencode_key', alibaba => 'alibaba_key', alibaba_subscription => 'alibaba_subscription_key' );
		my $setting = $key{$provider};
		return 0 unless $setting;
		my $settings = &subs::settings_grabber({ app => 'mail', settings => [ $setting ] });
		return $settings->{$setting} ? 1 : 0;
	}
	# ollama: a :cloud model is billed through the same daemon and is only
	# callable from a machine whose daemon knows it, so the listing is checked
	# for every local model, cloud ones included.
	my $abilities = eval { &crew::abilities() } || {};
	foreach my $m ( @{ $abilities->{'ollama_models'} || [] } ) {
		return 1 if $m eq $model;
	}
	my $ua = Mojo::UserAgent->new(connect_timeout => 3, inactivity_timeout => 5, request_timeout => 8);
	my $res = eval { $ua->get('http://localhost:11434/api/tags')->result };
	return 0 unless $res && $res->is_success;
	my $body = eval { $res->json } || {};
	foreach my $m ( @{ $body->{'models'} || [] } ) {
		return 1 if ($m->{'name'} || '') eq $model || ($m->{'model'} || '') eq $model;
	}
	return 0;
}

sub evaluation_agent_ready {
	my $now = time;
	return $evaluation_agent_ready_memo->{'ready'} if $evaluation_agent_ready_memo && $evaluation_agent_ready_memo->{'at'} > $now - 60;
	my ($primary) = &ai_role_models('eval_assistant');
	my $ok = 0;
	if ($primary) {
		my $placed = $primary;
		eval { require './perl/crew.pl' } unless defined &crew::choose_model;
		if (defined &crew::choose_model) {
			my @chosen = eval { &crew::choose_model('eval_assistant') };
			if ($@) { $placed = $primary; }
			else { ($placed) = @chosen; }
		}
		$ok = (defined $placed && length $placed && &evaluation_model_available($placed)) ? 1 : 0;
	}
	$evaluation_agent_ready_memo = { at => $now, ready => $ok };
	return $ok;
}

sub evaluation_period_span {
	my ($period) = @_;
	return 7 * 86400000 if ($period || '') eq 'week';
	return 30 * 86400000 if ($period || '') eq 'month';
	return 86400000;
}

package subs::AiSlot;

# The flock guard returned by ai_provider_slot_acquire. Releasing the handle in
# DESTROY covers every return path, including an error or a caller's die.
sub DESTROY {
	my ($self) = @_;
	return unless ref $self eq 'HASH';
	my $fh = $self->{'fh'};
	return unless $fh;
	eval { flock($fh, Fcntl::LOCK_UN()) };
	eval { close $fh };
	$self->{'fh'} = undef;
}

package subs;

1;
