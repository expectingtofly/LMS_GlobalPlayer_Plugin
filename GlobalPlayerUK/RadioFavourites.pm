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

use Slim::Utils::Timers;
use Plugins::GlobalPlayerUK::simpleAsyncWS;

use constant REPLY_TIMEOUT => 10;    # seconds to wait for the now-playing reply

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

	# asynchronous connect and read, so LMS does not wait for Global.
	# Exactly one of $cbSuccess / $cbError is called.
	my $done  = 0;
	my $state = {};
	my $ws;
	my ( $finish, $onTimeout );
	$onTimeout = sub {
		$log->warn("No programme data from Global within " . REPLY_TIMEOUT . " s");
		$finish->($cbError);
	};
	$finish = sub {
		my ( $cb, @args ) = @_;
		return if $done;
		$done = 1;
		Slim::Utils::Timers::killTimers( $state, $onTimeout );
		$onTimeout = undef;    # break the reference cycle
		if ( $ws && $ws->isOpen ) {
			$ws->send('{"actions":[{"type":"unsubscribe","service":"' . $stationKey . '"}]}');
			$ws->close();
		}
		$cb->(@args);
	};

	Plugins::GlobalPlayerUK::simpleAsyncWS->connectAsync(
		'wss://metadata.musicradio.com/v2/now-playing',
		sub {#connected
			$ws = shift;
			if ($done) { $ws->close(); return; }
			main::DEBUGLOG && $log->is_debug && $log->debug("Connected to WS");
			Slim::Utils::Timers::setTimer( $state, time() + REPLY_TIMEOUT, $onTimeout );
			$ws->send('{"actions":[{"type":"subscribe","service":"' . $stationKey . '"}]}');
			$ws->listenAsync(
				sub {#Read
					my $readin = shift;
					main::DEBUGLOG && $log->is_debug && $log->debug("read WS : $readin");
					my $json = eval { decode_json($readin) };
					if ( ref $json ne 'HASH' ) {
						$log->warn("Unreadable programme data from Global");
						return $finish->($cbError);
					}
					$finish->( $cbSuccess, {
						title =>  $json->{current_show}->{name},
						description => '',
						image => $json->{current_show}->{watermarked_artwork},
						startTime => str2time($json->{current_show}->{start}),
						endTime   => str2time($json->{current_show}->{finish}),
						url       => $stationUrl,
						stationName => $stationName
					} );
				},
				sub {
					$log->warn("Failed to read WebSocket");
					$finish->($cbError);
				}
			);
		},
		sub {#fail
			my $result = shift;
			$log->warn("Failed to connect to WebSocket : $result");
			$finish->($cbError);
		},
	);

	return;
}

1;

