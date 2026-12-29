#!/usr/bin/perl
# jquery_api_inventory.pl -- which jQuery API does JawnOS page code actually use?
#
# A4.8.1 compatibility target for the native jQuery-compatible core in
# `jawnjs`/`jawn-web`. Scans public/js and templates (skipping the vendored
# jQuery/jQuery UI copies themselves and vendor trees) for `$()`/`jQuery()`
# call sites, static `$.name(...)` helpers and known jQuery method calls.
#
#   perl scripts/jquery_api_inventory.pl
#   perl scripts/jquery_api_inventory.pl --json
#   perl scripts/jquery_api_inventory.pl --top 25
#
# The counts are regex evidence of usage, not a byte count: a `.find(` on a
# non-jQuery object still counts. Read them as "which API rows the compatibility
# matrix must cover and in what order". `implemented` is read from
# `JQUERY_SUPPORTED_API` in engine/crates/jawn-web/src/jquery.rs so the matrix
# and the native core cannot drift silently.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find qw(find);
use File::Spec;
use FindBin;
use JSON::PP qw(encode_json);

my $root = abs_path("$FindBin::Bin/..");
my $json = scalar grep { $_ eq '--json' } @ARGV;
my $top = 0;
for my $i (0 .. $#ARGV) {
	$top = $ARGV[ $i + 1 ] if $ARGV[$i] eq '--top' && defined $ARGV[ $i + 1 ];
}

# category, method/API name, match regex. Adding a row is one line.
my @METHODS = (
	# Core / utilities
	[ 'core',     'ready',           qr/\.ready\s*\(/ ],
	[ 'core',     'each',            qr/\.each\s*\(/ ],
	[ 'core',     'map',             qr/\.map\s*\(/ ],
	[ 'core',     'grep',            qr/\.grep\s*\(/ ],
	[ 'core',     'extend',          qr/\.extend\s*\(/ ],
	[ 'core',     'data',            qr/\.data\s*\(/ ],
	[ 'core',     'removeData',      qr/\.removeData\s*\(/ ],
	[ 'core',     'queue',           qr/\.queue\s*\(/ ],
	[ 'core',     'dequeue',         qr/\.dequeue\s*\(/ ],
	[ 'core',     'noConflict',      qr/\.noConflict\s*\(/ ],
	[ 'core',     'parseHTML',       qr/\.parseHTML\s*\(/ ],
	[ 'core',     'parseJSON',       qr/\.parseJSON\s*\(/ ],
	[ 'core',     'trim',            qr/\.trim\s*\(/ ],
	[ 'core',     'isArray',         qr/\.isArray\s*\(/ ],
	[ 'core',     'isFunction',      qr/\.isFunction\s*\(/ ],
	[ 'core',     'isPlainObject',   qr/\.isPlainObject\s*\(/ ],
	[ 'core',     'contains',        qr/\.contains\s*\(/ ],
	[ 'core',     'proxy',           qr/\.proxy\s*\(/ ],
	[ 'core',     'makeArray',       qr/\.makeArray\s*\(/ ],
	[ 'core',     'when',            qr/\.when\s*\(/ ],
	[ 'core',     'Deferred',        qr/\.Deferred\s*\(/ ],
	[ 'core',     'promise',         qr/\.promise\s*\(/ ],
	[ 'core',     'then',            qr/\.then\s*\(/ ],
	[ 'core',     'done',            qr/\.done\s*\(/ ],
	[ 'core',     'fail',            qr/\.fail\s*\(/ ],
	[ 'core',     'always',          qr/\.always\s*\(/ ],
	[ 'core',     'progress',        qr/\.progress\s*\(/ ],
	[ 'core',     'state',           qr/\.state\s*\(/ ],

	# Selection / traversal
	[ 'traverse', 'find',            qr/\.find\s*\(/ ],
	[ 'traverse', 'children',        qr/\.children\s*\(/ ],
	[ 'traverse', 'parent',          qr/\.parent\s*\(/ ],
	[ 'traverse', 'parents',         qr/\.parents\s*\(/ ],
	[ 'traverse', 'closest',         qr/\.closest\s*\(/ ],
	[ 'traverse', 'siblings',        qr/\.siblings\s*\(/ ],
	[ 'traverse', 'next',            qr/\.next\s*\(/ ],
	[ 'traverse', 'prev',            qr/\.prev\s*\(/ ],
	[ 'traverse', 'nextAll',         qr/\.nextAll\s*\(/ ],
	[ 'traverse', 'prevAll',         qr/\.prevAll\s*\(/ ],
	[ 'traverse', 'filter',          qr/\.filter\s*\(/ ],
	[ 'traverse', 'not',             qr/\.not\s*\(/ ],
	[ 'traverse', 'is',              qr/\.is\s*\(/ ],
	[ 'traverse', 'has',             qr/\.has\s*\(/ ],
	[ 'traverse', 'eq',              qr/\.eq\s*\(/ ],
	[ 'traverse', 'first',           qr/\.first\s*\(/ ],
	[ 'traverse', 'last',            qr/\.last\s*\(/ ],
	[ 'traverse', 'slice',           qr/\.slice\s*\(/ ],
	[ 'traverse', 'add',             qr/\.add\s*\(/ ],
	[ 'traverse', 'addBack',         qr/\.addBack\s*\(/ ],
	[ 'traverse', 'end',             qr/\.end\s*\(/ ],
	[ 'traverse', 'index',           qr/\.index\s*\(/ ],
	[ 'traverse', 'get',             qr/\.get\s*\(/ ],

	# Attributes / DOM manipulation
	[ 'dom',      'attr',            qr/\.attr\s*\(/ ],
	[ 'dom',      'removeAttr',      qr/\.removeAttr\s*\(/ ],
	[ 'dom',      'prop',            qr/\.prop\s*\(/ ],
	[ 'dom',      'removeProp',      qr/\.removeProp\s*\(/ ],
	[ 'dom',      'addClass',        qr/\.addClass\s*\(/ ],
	[ 'dom',      'removeClass',     qr/\.removeClass\s*\(/ ],
	[ 'dom',      'toggleClass',     qr/\.toggleClass\s*\(/ ],
	[ 'dom',      'hasClass',        qr/\.hasClass\s*\(/ ],
	[ 'dom',      'val',             qr/\.val\s*\(/ ],
	[ 'dom',      'text',            qr/\.text\s*\(/ ],
	[ 'dom',      'html',            qr/\.html\s*\(/ ],
	[ 'dom',      'append',          qr/\.append\s*\(/ ],
	[ 'dom',      'prepend',         qr/\.prepend\s*\(/ ],
	[ 'dom',      'after',           qr/\.after\s*\(/ ],
	[ 'dom',      'before',          qr/\.before\s*\(/ ],
	[ 'dom',      'appendTo',        qr/\.appendTo\s*\(/ ],
	[ 'dom',      'prependTo',       qr/\.prependTo\s*\(/ ],
	[ 'dom',      'insertAfter',     qr/\.insertAfter\s*\(/ ],
	[ 'dom',      'insertBefore',    qr/\.insertBefore\s*\(/ ],
	[ 'dom',      'remove',          qr/\.remove\s*\(/ ],
	[ 'dom',      'empty',           qr/\.empty\s*\(/ ],
	[ 'dom',      'clone',           qr/\.clone\s*\(/ ],
	[ 'dom',      'replaceWith',     qr/\.replaceWith\s*\(/ ],
	[ 'dom',      'wrap',            qr/\.wrap\s*\(/ ],
	[ 'dom',      'unwrap',          qr/\.unwrap\s*\(/ ],

	# CSS / layout
	[ 'css',      'css',             qr/\.css\s*\(/ ],
	[ 'css',      'width',           qr/\.width\s*\(/ ],
	[ 'css',      'height',          qr/\.height\s*\(/ ],
	[ 'css',      'innerWidth',      qr/\.innerWidth\s*\(/ ],
	[ 'css',      'innerHeight',     qr/\.innerHeight\s*\(/ ],
	[ 'css',      'outerWidth',      qr/\.outerWidth\s*\(/ ],
	[ 'css',      'outerHeight',     qr/\.outerHeight\s*\(/ ],
	[ 'css',      'offset',          qr/\.offset\s*\(/ ],
	[ 'css',      'position',        qr/\.position\s*\(/ ],
	[ 'css',      'scrollTop',       qr/\.scrollTop\s*\(/ ],
	[ 'css',      'scrollLeft',      qr/\.scrollLeft\s*\(/ ],

	# Effects
	[ 'fx',       'show',            qr/\.show\s*\(/ ],
	[ 'fx',       'hide',            qr/\.hide\s*\(/ ],
	[ 'fx',       'toggle',          qr/\.toggle\s*\(/ ],
	[ 'fx',       'fadeIn',          qr/\.fadeIn\s*\(/ ],
	[ 'fx',       'fadeOut',         qr/\.fadeOut\s*\(/ ],
	[ 'fx',       'fadeToggle',      qr/\.fadeToggle\s*\(/ ],
	[ 'fx',       'fadeTo',          qr/\.fadeTo\s*\(/ ],
	[ 'fx',       'slideDown',       qr/\.slideDown\s*\(/ ],
	[ 'fx',       'slideUp',         qr/\.slideUp\s*\(/ ],
	[ 'fx',       'slideToggle',     qr/\.slideToggle\s*\(/ ],
	[ 'fx',       'animate',         qr/\.animate\s*\(/ ],
	[ 'fx',       'stop',            qr/\.stop\s*\(/ ],
	[ 'fx',       'delay',           qr/\.delay\s*\(/ ],
	[ 'fx',       'finish',          qr/\.finish\s*\(/ ],

	# Events
	[ 'events',   'on',              qr/\.on\s*\(/ ],
	[ 'events',   'off',             qr/\.off\s*\(/ ],
	[ 'events',   'one',             qr/\.one\s*\(/ ],
	[ 'events',   'bind',            qr/\.bind\s*\(/ ],
	[ 'events',   'unbind',          qr/\.unbind\s*\(/ ],
	[ 'events',   'delegate',        qr/\.delegate\s*\(/ ],
	[ 'events',   'undelegate',      qr/\.undelegate\s*\(/ ],
	[ 'events',   'trigger',         qr/\.trigger\s*\(/ ],
	[ 'events',   'triggerHandler',  qr/\.triggerHandler\s*\(/ ],
	[ 'events',   'click',           qr/\.click\s*\(/ ],
	[ 'events',   'dblclick',        qr/\.dblclick\s*\(/ ],
	[ 'events',   'change',          qr/\.change\s*\(/ ],
	[ 'events',   'input',           qr/\.input\s*\(/ ],
	[ 'events',   'submit',          qr/\.submit\s*\(/ ],
	[ 'events',   'keydown',         qr/\.keydown\s*\(/ ],
	[ 'events',   'keyup',           qr/\.keyup\s*\(/ ],
	[ 'events',   'keypress',        qr/\.keypress\s*\(/ ],
	[ 'events',   'focus',           qr/\.focus\s*\(/ ],
	[ 'events',   'blur',            qr/\.blur\s*\(/ ],
	[ 'events',   'mousedown',       qr/\.mousedown\s*\(/ ],
	[ 'events',   'mouseup',         qr/\.mouseup\s*\(/ ],
	[ 'events',   'mousemove',       qr/\.mousemove\s*\(/ ],
	[ 'events',   'mouseover',       qr/\.mouseover\s*\(/ ],
	[ 'events',   'mouseout',        qr/\.mouseout\s*\(/ ],
	[ 'events',   'mouseenter',      qr/\.mouseenter\s*\(/ ],
	[ 'events',   'mouseleave',      qr/\.mouseleave\s*\(/ ],
	[ 'events',   'hover',           qr/\.hover\s*\(/ ],
	[ 'events',   'scroll',          qr/\.scroll\s*\(/ ],
	[ 'events',   'resize',          qr/\.resize\s*\(/ ],

	# Ajax
	[ 'ajax',     'ajax',            qr/\.ajax\s*\(/ ],
	[ 'ajax',     'ajaxSetup',       qr/\.ajaxSetup\s*\(/ ],
	[ 'ajax',     'ajaxPrefilter',   qr/\.ajaxPrefilter\s*\(/ ],
	[ 'ajax',     'post',            qr/\.post\s*\(/ ],
	[ 'ajax',     'getJSON',         qr/\.getJSON\s*\(/ ],
	[ 'ajax',     'getScript',       qr/\.getScript\s*\(/ ],
	[ 'ajax',     'load',            qr/\.load\s*\(/ ],
	[ 'ajax',     'serialize',       qr/\.serialize\s*\(/ ],
	[ 'ajax',     'serializeArray',  qr/\.serializeArray\s*\(/ ],
);

my @files;
find(
	{
		no_chdir => 1,
		wanted   => sub {
			return unless -f $_;
			push @files, $File::Find::name;
		},
	},
	"$root/public/js",
	"$root/templates",
);

my @rel = map {
	my $p = $_;
	$p =~ s{^\Q$root\E/+}{} if index($p, $root) == 0;
	$p;
} sort @files;
# The vendored libraries are the compatibility target, not usage of it.
@rel = grep {
	$_ !~ m{^public/js/(?:vendor|office/vendor)/}
		&& $_ !~ m{^public/js/jquery(?:-ui)?\.js$}
		&& $_ !~ m{^public/js/jquery\.ui\.touch-punch\.min\.js$}
		&& $_ !~ m{^public/js/moment\.js$}
		&& $_ !~ m{^public/js/numeral\.min\.js$}
} @rel;

my $supported_file = "$root/engine/crates/jawn-web-host/src/jquery.rs";
my %supported;
if (open my $fh, '<', $supported_file) {
	local $/;
	my $source = <$fh>;
	close $fh;
	if ($source =~ /pub const JQUERY_SUPPORTED_API:\s*&\[&str\]\s*=\s*&\[(.*?)\];/s) {
		my $list = $1;
		$supported{$1} = 1 while $list =~ /["']([^"']+)["']/g;
	}
}

my %rows = map {
	$_->[1] => {
		category => $_->[0],
		name     => $_->[1],
		count    => 0,
		files    => 0,
		samples  => [],
	}
} @METHODS;
my %static_rows = map {
	$_ => { name => $_, count => 0, files => 0, samples => [] }
} qw(ajax ajaxSetup ajaxPrefilter get post getJSON getScript each map grep extend
	trim isArray isFunction isPlainObject contains data Deferred when parseHTML
	parseJSON proxy makeArray fn cssHooks expr event);
my %call;
my @text_files;
my $selector_calls = 0;
my $selector_file_count = 0;
my @selector_files;

for my $path (@rel) {
	next unless $path =~ /\.(?:js|mjs|ep|html?)$/i;
	my $full = File::Spec->catfile($root, $path);
	open my $fh, '<', $full or next;
	local $/;
	my $text = <$fh>;
	close $fh;
	next unless defined $text;
	push @text_files, $path;

	my $selector_hits = () = $text =~ /(?:(?<![\w\$])\$\s*\(|\bjQuery\s*\()/g;
	if ($selector_hits) {
		$selector_calls += $selector_hits;
		$selector_file_count++;
		push @selector_files, $path if @selector_files < 20;
	}

	for my $method (@METHODS) {
		my ( $category, $name, $re ) = @$method;
		my $hits = () = $text =~ /$re/g;
		next unless $hits;
		$rows{$name}{count} += $hits;
		$rows{$name}{files}++;
		push @{ $rows{$name}{samples} }, $path if @{ $rows{$name}{samples} } < 3;
	}

	for my $name (keys %static_rows) {
		my $hits = () = $text =~ /(?:\$|jQuery)\.\Q$name\E\s*\(/g;
		next unless $hits;
		$static_rows{$name}{count} += $hits;
		$static_rows{$name}{files}++;
		push @{ $static_rows{$name}{samples} }, $path
			if @{ $static_rows{$name}{samples} } < 3;
	}

	my $call_hits = () = $text =~ /(?:(?<![\w\$])\$\s*\(|\bjQuery\s*\()/g;
	$call{$path} = $call_hits if $call_hits;
}

my @api;
for my $method (@METHODS) {
	my $row = $rows{ $method->[1] };
	$row->{implemented} = $supported{ $row->{name} } ? JSON::PP::true : JSON::PP::false;
	push @api, $row;
}
my @sorted = sort { $b->{count} <=> $a->{count} || $a->{name} cmp $b->{name} } @api;
@sorted = @sorted[ 0 .. ($top - 1) ] if $top > 0 && $top < @sorted;

my @static = sort { $b->{count} <=> $a->{count} || $a->{name} cmp $b->{name} }
	map { $static_rows{$_} } grep { $static_rows{$_}{count} > 0 } keys %static_rows;

if ($json) {
	print encode_json(
		{
			root          => 'repo',
			files_scanned => scalar(@text_files),
			selector_calls => $selector_calls,
			selector_file_count => $selector_file_count,
			selector_files => \@selector_files,
			api           => \@sorted,
			static        => \@static,
			supported     => [ sort keys %supported ],
		}
	), "\n";
	exit 0;
}

printf "scanned %d files (public/js, templates; vendored libs skipped)\n", scalar(@text_files);
printf "selector calls: %d in %d files\n", $selector_calls, $selector_file_count;
print "\n";
printf "%-9s %-16s %7s %6s %-11s %s\n", 'category', 'api', 'matches', 'files', 'status', 'samples';
for my $row (grep { $_->{count} > 0 } @sorted) {
	printf "%-9s .%-15s %7d %6d %-11s %s\n",
		$row->{category}, $row->{name}, $row->{count}, $row->{files},
		( $row->{implemented} ? 'implemented' : 'needed' ),
		join(', ', @{ $row->{samples} });
}
print "\nstatic \$.* helpers:\n";
for my $row (@static) {
	printf "  \$%-16s %7d %6d  %s\n",
		$row->{name}, $row->{count}, $row->{files}, join(', ', @{ $row->{samples} });
}
exit 0;
