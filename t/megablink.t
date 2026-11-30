#!/usr/bin/perl

use strict;
use warnings;
use Test2::V0;
use FindBin;

# megablink is a modulino - requiring it defines the subs below without
# running main(), which would croak without root and shell out to megacli.
require "$FindBin::Bin/../megablink";

is(
	parse_map_lines("252:0\tsdb\t0x5000cca02ab9e1ae\n252:1\tsdc\t0x5000cca02ab9b548\n"),
	{ sdb => '252:0', sdc => '252:1' },
	'parse_map_lines turns megamap output into a drive => id map'
);

is(
	parse_map_lines("252:0\tsdb\t0x5000cca02ab9e1af\n252:1\tsdb\t0x5000cca02ab9b549\n"),
	{ sdb => '252:1' },
	'parse_map_lines: the last mapping wins for duplicate drive names'
);

is( normalize_drive_spec('/dev/sdb'), 'sdb', 'strips the /dev/ prefix' );
is( normalize_drive_spec('sdb'),     'sdb', 'leaves bare drive names alone' );
is( normalize_drive_spec('13'),      '13',  'leaves numeric slots alone' );

ok( validate_drive_spec('sda'),  'accepts single-letter drives' );
ok( validate_drive_spec('sdz'),  'accepts late-alphabet drives' );
ok( validate_drive_spec('sdab'), 'accepts two-letter drives' );
ok( validate_drive_spec('13'),   'accepts numeric slots' );

like( dies { validate_drive_spec('sda1') }, qr/invalid drive spec/, 'rejects partitions' );
like( dies { validate_drive_spec('xvda') }, qr/invalid drive spec/, 'rejects non-sd devices' );
like( dies { validate_drive_spec('sd') },   qr/invalid drive spec/, 'rejects a bare "sd"' );
like( dies { validate_drive_spec( q{} ) },  qr/invalid drive spec/, 'rejects empty specs' );

my %map = ( sdb => '252:0', sdc => '252:1' );

is( drive_to_megaraid_id( 'sdb', \%map ), '252:0', 'maps a Linux drive to its MegaRAID id' );
is( drive_to_megaraid_id( '13',  \%map ), '13',    'numeric slots bypass the map' );

like(
	dies { drive_to_megaraid_id( 'sdq', \%map ) },
	qr/no mapping for sdq/,
	'dies on unmapped drives'
);

is(
	build_blink_command( '252:0', 0 ),
	'megacli -PdLocate -start -physdrv[252:0] -a0',
	'blink command'
);

# TODO: megacli's documented syntax is -PdLocate -stop; the undashed "stop"
# is preserved from the original script pending a hardware confirmation.
# If megacli rejects it, fix build_blink_command and this test in one line.
is(
	build_blink_command( '252:0', 1 ),
	'megacli -PdLocate stop -physdrv[252:0] -a0',
	'unblink command (undashed "stop", preserved from the original)'
);

done_testing();
