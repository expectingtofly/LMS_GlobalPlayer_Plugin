package Plugins::GlobalPlayerUK::RadioFavourites;

# Copyright (C) 2021 Stuart McLean stu@expectingtofly.co.uk

#  This program is free software; you can redistribute it and/or modify
#  it under the terms of the GNU General Public License as published by
#  the Free Software Foundation; either version 3 of the License, or
#  (at your option) any later version.
#
#  This program is distributed in the hope that it will be useful,
#  but WITHOUT ANY WARRANTY; without even the implied warranty of
#  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#  GNU General Public License for more details.
#
#  You should have received a copy of the GNU General Public License
#  along with this program; if not, write to the Free Software
#  Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston,
#  MA 02110-1301, USA.


use warnings;
use strict;

use Slim::Utils::Log;
use JSON::XS::VersionOneAndTwo;
use HTTP::Date;
use Data::Dumper;

use Plugins::GlobalPlayerUK::simpleAsyncWS;

my $log = logger('plugin.globalplayeruk');


sub getStationData {
	my ( $stationUrl, $stationKey, $stationName, $nowOrNext, $cbSuccess, $cbError) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug("++getStationData");

	if ($nowOrNext eq 'next') {
		$log->error('Next not supported');
		$cbError->(
			{
				url       => $stationUrl,
				stationName => $stationName
			}
		);
		return;
	}

	my $ws = Plugins::GlobalPlayerUK::simpleAsyncWS->new(
		'wss://metadata.musicradio.com/v2/now-playing',
		sub {#success
			main::DEBUGLOG && $log->is_debug && $log->debug("Connected to WS");
		
		},
		sub {#fail
			my $result = shift;
			$log->warn("Failed to connect to WebSocket : $result");
			$cbError->();
		},
	);
	$ws->send('{"actions":[{"type":"subscribe","service":"' . $stationKey . '"}]}');
	$ws->receiveSync(			
		0.2,
		sub {#Read
			my $readin = shift;
			main::DEBUGLOG && $log->is_debug && $log->debug("read WS : $readin");
			my $json = eval { decode_json($readin) };
			$ws->send('{"actions":[{"type":"unsubscribe","service":"' . $stationKey . '"}]}');
			$ws->close();
			if ( ref $json ne 'HASH' ) {
				$log->warn("Unreadable programme data from Global");
				$cbError->();
				return;
			}
			my $result = {
				title =>  $json->{current_show}->{name},
				description => '',
				image => $json->{current_show}->{watermarked_artwork},
				startTime => str2time($json->{current_show}->{start}),
				endTime   => str2time($json->{current_show}->{finish}),
				url       => $stationUrl,
				stationName => $stationName
			};
			$cbSuccess->($result);
		},		
		sub {
			$log->warn("Failed to read WebSocket");
			$cbError->();    # was '$cbError>()', a comparison that never called it
		}
	);
		
	
	return;
}

1;

