# tests-for: lib/JawnOS/Controller/mugshot_misc.pm lib/JawnOS/Controller/manager_people2.pm lib/JawnOS/Domain/Crest.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Manager/Part31.pm scripts/settings_image_files.pl
# covers:    Six readers that used to open a sealed file with the current suds
#            alone must also try the retired key unwrapped from an 'oldkey'
#            security row, so a file sealed before a rotation still opens. Each
#            builds the current key first, appends note_legacy_candidates(), and
#            hands the pair to sealed_file_open(); a current-key-only list would
#            carry no retired key. The standalone settings script is checked at
#            the source, since it runs on load and cannot be invoked cheaply.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

# The domain layer is lazy; load the real definitions before the local stubs
# below replace them for the calls.
subs::preload('note_legacy_candidates sealed_file_open plaintext_verdict encrypter decrypter crest_image_data_uri');

require(root() . '/lib/JawnOS/Controller/mugshot_misc.pm');
require(root() . '/lib/JawnOS/Controller/manager_people2.pm');
require(root() . '/lib/JawnOS/Controller/manager_travel.pm');
require(root() . '/lib/JawnOS/Manager/Part31.pm');

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { $_[0]->{'rows'} }

package FakeRes;
sub new { bless {}, shift }
sub headers { $_[0] }
sub content_type { }
sub cache_control { }

package FakeC;
sub new { my ($class, %params) = @_; return bless { params => \%params }, $class }
sub param { my ($self, $name) = @_; return $self->{'params'}{$name} }
sub res { my $self = $_[0]; $self->{'res'} ||= FakeRes->new; return $self->{'res'} }
sub rendered { my ($self, $code) = @_; $self->{'status'} = $code; return 1 }
sub render { my ($self, @args) = @_; $self->{'render'} = \@args; return 1 }

package main;

my $root = root();
my $scratch = tempdir('jawnos-oldkey-XXXXXX', TMPDIR => 1, CLEANUP => 1);
make_path("$scratch/me");

my $Knew = 'the-key-in-use-now';
my $Kold = 'the-key-before-the-rotation';

my @captured;

# The security table as a rotation leaves it: the retired key as an 'oldkey'
# row, wrapped under the key in use now (the door query answers nothing).
my $security_rows = [
	{ level => 'oldkey', credential => subs::encrypter($Knew, $Kold), ost => 9999999999999, timestamp => 9999999999999 },
];

sub captured_list {
	my ($label) = @_;
	my $list = $captured[-1] || [];
	ok((grep { defined $_ && $_ eq $Knew } @{$list}), "$label is handed the current key");
	ok((grep { defined $_ && $_ eq $Kold } @{$list}), "$label is handed the retired oldkey key");
}

# One outer scope keeps the security-table and session stubs live across every
# reader; each inner block narrows further to the one file it opens.
{
	no warnings 'redefine';
	local *subs::db_query = sub {
		my ($sql) = @_;
		return FakeRows->new($security_rows) if $sql =~ /from security/ && $sql !~ /limit 1/;
		return FakeRows->new([]);
	};
	local *subs::suds_grabber = sub { return $Knew };
	local *subs::session_suds = sub { return $Knew };
	$subs::note_security_memo = undef;

	# The shared mechanism: the current key alone has no retired key, while the
	# history unwraps the oldkey row into one.
	{
		my @current_only = ($Knew);
		ok(!(grep { defined $_ && $_ eq $Kold } @current_only),
			'a current-key-only list carries no retired key');
		my $cands = subs::note_legacy_candidates($Knew);
		ok((grep { defined $_ && $_ eq $Kold } @{$cands}),
			'note_legacy_candidates unwraps the oldkey row into the retired key');
	}

	# --- 1. /mugshot (mugshot_misc.pm) ---------------------------------------
	{
		my $name = 'face.png.enc';
		write_file("$scratch/me/$name", 'sealed');
		@captured = ();
		{
			no warnings 'redefine';
			local *subs::device_setter = sub { return 'computer' };
			local *subs::setting_grabber = sub {
				my ($q) = @_;
				return $name if ($q->{'setting'} || '') eq 'mugshot';
				return '~/Pictures' if ($q->{'setting'} || '') eq 'photo_location';
				return 'aes-256-ctr';
			};
			local *subs::home = sub { return $scratch };
			local *subs::sealed_file_open = sub {
				my ($path, $secrets) = @_;
				push @captured, [ @{ $secrets || [] } ];
				return { data => "\x89PNG\r\n\x1a\nface" };
			};
			Manager::action_9344(FakeC->new());
		}
		captured_list('the mugshot reader');
	}

	# --- 2. /manager/people/crest_image (manager_people2.pm) ----------------
	{
		my $name = 'crest.png.enc';
		write_file("$scratch/me/$name", 'sealed');
		@captured = ();
		{
			no warnings 'redefine';
			local *Manager::people_citizen = sub { return 1 };
			local *subs::crest_record_read = sub { return { uuid => 'u', device => 'computer', image => $name } };
			local *subs::crest_image_file = sub { return "$scratch/me/$name" };
			local *subs::device_setter = sub { return 'computer' };
			local *subs::setting_grabber = sub { return 'aes-256-ctr' };
			local *subs::sealed_file_open = sub {
				my ($path, $secrets) = @_;
				push @captured, [ @{ $secrets || [] } ];
				return { data => "\x89PNG\r\n\x1a\ncrest" };
			};
			Manager::action_24564(FakeC->new());
		}
		captured_list('the people crest reader');
	}

	# --- 3. crest_image_data_uri (Crest.pm) ---------------------------------
	{
		my $file = "$scratch/me/card.png.enc";
		write_file($file, 'sealed');
		@captured = ();
		{
			no warnings 'redefine';
			local *subs::sealed_file_open = sub {
				my ($path, $secrets) = @_;
				push @captured, [ @{ $secrets || [] } ];
				return undef;
			};
			is(subs::crest_image_data_uri($file, $Knew, 'aes-256-ctr', 512), undef,
				'the crest card reader answers undef when no candidate opens');
		}
		captured_list('the crest card reader');
	}

	# --- 4. /manager/travel/guess_image (manager_travel.pm) ----------------
	{
		my $mapfile = "$scratch/me/map.png.enc";
		write_file($mapfile, 'sealed');
		@captured = ();
		{
			no warnings 'redefine';
			local *subs::setting_grabber = sub {
				my ($q) = @_;
				return encode_json([ { uuid => 'm1', guessed => 1, f => $mapfile } ])
					if ($q->{'app'} || '') eq 'travel' && ($q->{'setting'} || '') eq 'maps';
				return 'aes-256-ctr';
			};
			local *subs::sealed_file_open = sub {
				my ($path, $secrets) = @_;
				push @captured, [ @{ $secrets || [] } ];
				return { data => "\x89PNG\r\n\x1a\nmap" };
			};
			Manager::action_33680(FakeC->new(uuid => 'm1'));
		}
		captured_list('the travel map reader');
	}

	# --- 5. attachment_plain_path (Part31.pm) -------------------------------
	# Unknown type: the current key is tried alone first, then the history.
	{
		my $enc = "$scratch/me/part.jpg.enc";
		write_file($enc, 'sealed');
		my $dir = tempdir('jawnos-sms-parts-XXXXXX', TMPDIR => 1, CLEANUP => 1);
		my @calls;
		my $plain;
		{
			no warnings 'redefine';
			local *subs::home = sub { return $dir };
			local *subs::setting_grabber = sub { return 'aes-256-ctr' };
			local *subs::sealed_file_open = sub {
				my ($path, $secrets) = @_;
				my @list = @{ $secrets || [] };
				push @calls, [ @list ];
				return (grep { defined $_ && $_ eq $Kold } @list)
					? { data => 'plain attachment' } : undef;
			};
			$plain = Manager::attachment_plain_path({ f => $enc, name => 'part.jpg' });
		}
		ok($plain && -e $plain, 'an attachment sealed before the rotation is written to a plain path');
		is(read_file($plain), 'plain attachment', 'and carries the decrypted bytes');
		my $first = $calls[0] || [];
		ok(!(grep { defined $_ && $_ eq $Kold } @{$first}),
			'the current key is tried first, without the retired key');
		my $second = $calls[1] || [];
		ok((grep { defined $_ && $_ eq $Kold } @{$second}),
			'the fallback list carries the retired oldkey key');
		unlink $plain if $plain && -e $plain;
	}
}

# --- 6. settings_image_files.pl ---------------------------------------------
# A standalone script that acts on load; the same idiom is checked in the source.
my $script = read_file("$root/scripts/settings_image_files.pl");
like($script, qr/my \@secrets = \(\$secret\);/, 'settings_image_files seeds the list with the current key');
like($script, qr/push \@secrets, \@\{ &subs::note_legacy_candidates\(\$secret\) \};/,
	'settings_image_files appends the retired keys');
like($script, qr/&subs::sealed_file_open\(\$path, \\\@secrets, \[ \$standard \]/,
	'settings_image_files opens through sealed_file_open');

done_testing();
