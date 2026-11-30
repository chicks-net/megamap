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

# a find_by_id stub returning a fixed set of by-id lines, for exercising
# the match-ranking logic without touching the shared fixtures
sub fixed_find_by_id {
	my ($text) = @_;

	return sub { return $text };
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
		'252:8' => { megacli_sas => '5000cca02ab9c019', linux => '0x5000cca02ab9c018', dev => 'sdi' },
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

# 252:8 is the classic multi-match: its scsi- entry carries the original,
# un-decremented SAS address, so the wildcard half of the WWN pattern
# matches it alongside the wwn-0x entry. The old code blurred both lines
# into a mangled dev name; the ranking picks the exact decremented WWN.
is(
	$slot_map->{'252:8'},
	{ megacli_sas => '5000cca02ab9c019', linux => '0x5000cca02ab9c018', dev => 'sdi' },
	'scsi- and wwn- entries for one drive resolve cleanly'
);

# the remaining ranking tiers, with a find_by_id stub ignoring the
# pattern: exact original WWN beats wildcard matches from other entries
is(
	parse_megacli(
		"Enclosure Device ID: 252\nSlot Number: 0\nWWN: 5000cca02ab9c02a",
		fixed_find_by_id(
			"lrwxrwxrwx 1 root root  9 Jun 12  2025 scsi-5000cca02ab9c02f -> ../../sdk\n"
			. "lrwxrwxrwx 1 root root  9 Jun 12  2025 wwn-0x5000cca02ab9c02a -> ../../sdj"
		),
	)->{'252:0'},
	{ megacli_sas => '5000cca02ab9c02a', linux => '0x5000cca02ab9c02a', dev => 'sdj' },
	'an exact original-WWN match beats wildcard matches'
);

# delta-few: neither exact value appears in a wwn-0x name, so this
# resolves through tier 3 (unanimous sd name + a wwn-0x entry), not
# through tiers 1-2 - even though the scsi- line carries the original.
is(
	parse_megacli(
		"Enclosure Device ID: 252\nSlot Number: 0\nWWN: 5000cca02ab9c02a",
		fixed_find_by_id(
			"lrwxrwxrwx 1 root root  9 Jun 12  2025 wwn-0x5000cca02ab9c027 -> ../../sdk\n"
			. "lrwxrwxrwx 1 root root  9 Jun 12  2025 scsi-5000cca02ab9c02a -> ../../sdk"
		),
	)->{'252:0'},
	{ megacli_sas => '5000cca02ab9c02a', linux => '0x5000cca02ab9c027', dev => 'sdk' },
	'matches that agree on one sd name resolve to it ("off-by-a-few")'
);

is(
	parse_megacli(
		"Enclosure Device ID: 252\nSlot Number: 0\nWWN: 5000cca02ab9c02a",
		fixed_find_by_id(
			"lrwxrwxrwx 1 root root  9 Jun 12  2025 scsi-5000cca02ab9c02f -> ../../sdk"
		),
	)->{'252:0'},
	{ megacli_sas => '5000cca02ab9c02a', dev => q{?} },
	'a lone scsi- match with no wwn-0x entry yields "?" - it could be a neighbor'
);

is(
	parse_megacli(
		"Enclosure Device ID: 252\nSlot Number: 0\nWWN: 5000cca02ab9c02a",
		fixed_find_by_id(
			"lrwxrwxrwx 1 root root  9 Jun 12  2025 wwn-0x5000cca02ab9c027 -> ../../sdk\n"
			. "lrwxrwxrwx 1 root root  9 Jun 12  2025 wwn-0x5000cca02ab9c025 -> ../../sdl"
		),
	)->{'252:0'},
	{ megacli_sas => '5000cca02ab9c02a', dev => q{?} },
	'matches that disagree on the sd name are ambiguous and yield "?"'
);

done_testing();
