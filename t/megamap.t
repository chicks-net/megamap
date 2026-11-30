#!/usr/bin/perl

use strict;
use warnings;
use Test2::V0;
use FindBin;

# megamap is a modulino - requiring it defines the subs below without
# running main(), which would croak without root and shell out to megacli.
require "$FindBin::Bin/../megamap";

my $megacli_text = slurp("$FindBin::Bin/fixtures/megacli.out");
my @by_id_lines  = split /\n/, slurp("$FindBin::Bin/fixtures/ls.out");

sub slurp {
	my ($path) = @_;

	open my $fh, '<', $path or die "cannot read $path: $!\n";
	my $text = do { local $/ = undef; <$fh> };
	close $fh;

	return $text;
}

# Stand-in for the real `ls -l /dev/disk/by-id | egrep '($pattern)'`
# pipeline: same substring matching, same multi-line output shape (the
# caller chomps exactly one trailing newline).
sub find_by_id {
	my ($pattern) = @_;

	my @matches = grep { /$pattern/ } @by_id_lines;

	return join "\n", @matches;
}

is(
	wwn_search_pattern('0x5000cca02ab9e1af'),
	'0x5000cca02ab9e1ae|0x5000cca02ab9e1a.',
	'WWN pattern decrements a SAS address by one'
);

is(
	wwn_search_pattern('5000cca02ab9dde9'),
	'5000cca02ab9dde8|5000cca02ab9dde.',
	'WWN pattern handles bare WWNs without the 0x prefix'
);

is(
	wwn_search_pattern('0x5000cca0ab900001'),
	'0x5000cca0ab900000|0x5000cca0ab90000.',
	'WWN pattern borrows across the hex decrement'
);

is(
	parse_megacli( q{}, \&find_by_id ),
	{},
	'no megacli output means no drives'
);

my $slot_map = parse_megacli( $megacli_text, \&find_by_id );

is(
	$slot_map,
	{
		'252:0' => { megacli_sas => '0x5000cca02ab9e1af', linux => '0x5000cca02ab9e1ae', dev => 'sdb' },
		'252:1' => { megacli_sas => '0x5000cca02ab9b549', linux => '0x5000cca02ab9b548', dev => 'sdc' },
		'252:2' => { megacli_sas => '0x5000cca02ab9bad1', linux => '0x5000cca02ab9bad0', dev => 'sdd' },
		'252:3' => { megacli_sas => '0x5000cca02ab9b929', linux => '0x5000cca02ab9b928', dev => 'sde' },
		'252:4' => { megacli_sas => '0x5000cca02ab9b5e9', linux => '0x5000cca02ab9b5e8', dev => 'sdf' },
		'252:5' => { megacli_sas => '5000cca02ab9dde9',  linux => '0x5000cca02ab9dde8', dev => 'sdh' },
		'252:6' => { megacli_sas => '0x5000cca02ab9b351', dev => q{?} },
		'252:7' => { megacli_sas => '0x5000cca02ab9e7d9', dev => q{?} },
		'253:0' => { megacli_sas => '0x5000cca02ab9b86d', linux => '0x5000cca02ab9b86c', dev => 'sdg' },
	},
	'parse_megacli maps enclosure:slot to Linux devices'
);

is(
	$slot_map->{'252:6'},
	{ megacli_sas => '0x5000cca02ab9b351', dev => q{?} },
	'a drive with no /dev/disk/by-id match shows up as "?" with no linux WWN'
);

# An unmatched WWN-line drive falls back to its SAS Address line: the WWN
# branch leaves no linux entry, so the SAS guard resets the entry and
# retries with the 0x-prefixed pattern. That retry can never rescue a match
# though - the SAS pattern is a strict subset of the WWN pattern - so the
# only effect is megacli_sas changing form. Pinned here so the fallback
# stays visible (spotted by Claude review round 2).
is(
	$slot_map->{'252:7'},
	{ megacli_sas => '0x5000cca02ab9e7d9', dev => q{?} },
	'unmatched WWN drives fall back to the SAS address'
);

done_testing();
