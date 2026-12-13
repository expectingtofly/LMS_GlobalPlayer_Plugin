package Plugins::GlobalPlayerUK::ProtocolHandler;


# Copyright (C) 2021 Stuart McLean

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

use base qw(IO::Handle);

use List::Util qw(min max first);
use JSON::XS;
use Data::Dumper;
use Scalar::Util qw(blessed);
use HTTP::Date;

use POSIX qw(strftime);
use MIME::Base64 ();

use Slim::Utils::Log;
use Slim::Utils::Errno;
use Slim::Networking::Async::HTTP;
use Slim::Utils::Prefs;


use Plugins::GlobalPlayerUK::GlobalPlayerFeeder;
use Plugins::GlobalPlayerUK::simpleAsyncWS;
use Plugins::GlobalPlayerUK::SegmentUtils;

use constant MIN_OUT    => 8192;
use constant DATA_CHUNK => 128 * 1024;
use constant CHUNK_SECONDS => 9.98;
use constant END_OF_M3U8 => '#EXT-X-ENDLIST';
use constant RETRY_LIMIT => 6;            # was 3, now with back-off (1+2+4+8+8+8 = 31 s total)
use constant RETRY_MAX_DELAY => 8;        # max seconds between segment / playlist retries
use constant WS_RETRY_MAX_DELAY => 15;    # max seconds between programme web socket retries
use constant RESUME_WINDOW => 600;        # resume after the last delivered segment if it is at most this old (s)
use constant PAUSE_MAX => 12600;           # resume a pause only if the position is at most this old (s); Global keeps ~4 h
use constant NEXT_LIVE_MARGIN => 90;       # at a programme change, go live when more than buffer + this behind (s)
use constant END_OVERHANG => 20;           # deliver this many seconds past the programme end (s)
use constant NEXT_WINDOW => 300;          # our own end-of-track mark is only valid this long (s)
use constant TRACK_WS_MAX_DELAY => 60;    # max seconds between track meta data web socket retries


Slim::Player::ProtocolHandlers->registerHandler('globalplayer', __PACKAGE__);

my $log = logger('plugin.globalplayeruk');
my $prefs = preferences('plugin.globalplayeruk');
my $uaString = Slim::Utils::Misc::userAgentString();
$uaString =~ s/iTunes\/4.7.1/Mozilla\/5.0/;

sub isAudio { 1 }

sub isRemote { 1 }

sub canDirectStream { 0 }

sub songBytes { }

sub canSeek { 1 }


sub contentType { 'aac' }

sub formatOverride { 'aac' }


sub audioScrobblerSource {

	# R (radio source)
	return 'R';
}

sub isRepeatingStream { 1 }


sub canDoAction {
	my ( $class, $client, $url, $action ) = @_;

	main::INFOLOG && $log->is_info && $log->info("action=$action url=$url");

	if ($action eq 'stop') { #skip to next track

		my $song = $client->playingSong();
		my $props = $song->pluginData('props');
		$props->{returnToLive} = 1;
		$song->pluginData( props   => $props );
		main::INFOLOG && $log->is_info && $log->info("Returning to live");
		return 1;
	} elsif ($action eq 'rew') { #skip to start of programme

		my $song = $client->playingSong();
		my $props = $song->pluginData('props');
		$props->{restart} = 1;
		$song->pluginData( props   => $props );
		main::INFOLOG && $log->is_info && $log->info("Skipping back to start of programme");
		return 1;
	}

	return 1;
}


sub getNextTrack {
	my ( $class, $song, $successCb, $errorCb ) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug("getNextTrack++");

	my $masterUrl = $song->track()->url;
	my $isContinue = 0;
	my $oldm3u8 = '';

	main::INFOLOG && $log->is_info && $log->info("Request for next track " . $masterUrl);
	my $props = $song->pluginData('props');

	# only continue with the next programme (or resume) when this plugin ended the
	# previous track itself, recently. Any other (re)start, e.g. play after stop or after the
	# radio comes out of standby, starts live.
	# LMS pluginData() stores one key per call, so the mark is a single hash ref
	my $mark      = $song->pluginData('endMark') || {};
	my $endReason = $mark->{reason} || '';
	my $endTime   = $mark->{time} || 0;
	$song->pluginData( endMark => {} );
	my $ownEnd = ( $endReason && ( time() - $endTime ) < NEXT_WINDOW ) ? $endReason : '';
	if ( $props && !$props->{returnToLive} && !$ownEnd ) {
		$log->warn("Not an automatic programme change, starting live");
	}

	if ($props && !$props->{returnToLive} && $ownEnd) {
		main::INFOLOG && $log->is_info && $log->info("Continue to next programme");
		my $oldm3u8 = $props->{m3u8};
		my $oldFinish = $props->{finish};
		$props = {
			oldm3u8 => $oldm3u8,
			m3u8	=>	'',
			isContinue => 1,
			earlyEnd => ( $ownEnd eq 'error' ) ? 1 : 0,
			havem3u8 => 0,
			oldFinishTime => $oldFinish,
			schedule  => '',
			title => '',
			artwork => '',
			reaTitle => '',
		};
		$song->pluginData( props   => $props );
	} else {
		main::INFOLOG && $log->is_info && $log->info("New Live Station");
		my $newprops = {
			oldm3u8 => '',
			m3u8	=>	'',
			isContinue => 0,
			havem3u8 => 0,
			oldFinishTime => 0,
			schedule  => '',
			title => '',
			artwork => '',
			reaTitle => '',
		};
		$song->pluginData( props   => $newprops );
	}

	my $track = $song->track;
	$track->content_type( 'aac' );
	$track->update;
	$successCb->();

	return;
}


sub transitionType {
	my ( $class, $client, $song, $transitionType ) = @_;
	return 0;
}


sub close {
	my $self = shift;
	my $v =  ${*$self}{'vars'};


	main::DEBUGLOG && $log->is_debug && $log->debug('close called');

	# remember the broadcast time the player is at, for a resume after a pause
	if ( $v && !$v->{'closed'} ) {
		my $at = eval { $self->_playingBroadcastTime() };
		# always overwrite, so an older position from an earlier close is never used
		${*$self}{'song'}->pluginData( pausePos => $at ? { epoch => $at, at => time() } : undef ) if ${*$self}{'song'};
	}

	# stop any pending programme web socket retry and close it if still open
	$v->{'closed'} = 1;
	Slim::Utils::Timers::killTimers($self, \&_startMetaWS);
	if ($v->{'ws'}) {
		$v->{'ws'}->endListenAsync();
		$v->{'ws'}->close();    # also stops a connect that is still in progress
	}

	if ($v->{'trackWS'}) {
		$v->{'trackWS'}->send('{"actions":[{"type":"unsubscribe","stream_id":"' . $v->{'stationId'} . '"}]}') if $v->{'trackWS'}->isOpen();
		$v->{'trackWS'}->close();
	}

	
	Slim::Utils::Timers::killTimers($self, \&sendHeartBeat);
	Slim::Utils::Timers::killTimers($self, \&trackMetaData);


	$self->SUPER::close(@_);
}


sub vars {
	return ${ *{ $_[0] } }{'vars'};
}


sub setM3U8Array {
	my $self = shift;
	my $intime = shift;
	my $v        = $self->vars;
	my $fulltime = $intime * 1000;

	main::INFOLOG && $log->is_info && $log->info('finding place in array for ' . $fulltime);
	my @arr = @{$v->{'m3u8Arr'} };

	main::DEBUGLOG && $log->is_debug && $log->debug('starting ' . ((scalar @arr) - 1));

	# only look at segment lines. Stepping back by 2 from the last line landed on the
	# #EXTINF lines when a playlist ends with #EXT-X-ENDLIST (finished programme), which then got
	# requested as a segment URL and gave 404s.
	my $firstSeg = 0;
	for ( my $i = ((scalar @arr) - 1) ; $i >= 6 ; $i-- ) {
		my $e = _segEpoch( $arr[$i] ) or next;
		$firstSeg = $i;
		main::DEBUGLOG && $log->is_debug && $log->debug('comparing ' . $e . ' and ' . $fulltime);
		if ( $e < $fulltime ) {
			main::DEBUGLOG && $log->is_debug && $log->debug('Found it ' . $i . ' had ' . $arr[$i] . ' and ' . $fulltime);
			$v->{'arrayPlace'} = $i;
			return;
		}
	}
	$v->{'arrayPlace'} = $firstSeg || 6; #set it to start (first segment)

	return;
}


sub getSeekData {
	my ( $class, $client, $song, $newtime ) = @_;

	main::INFOLOG && $log->info( 'Trying to seek ' . $newtime );

	return { timeOffset => $newtime };
}


# the programme being played: start and end (epoch s), and the track length for LMS
sub _setProgramme {
	my ( $self, $start, $end, $seconds ) = @_;
	my $v = $self->vars;
	$seconds //= ( $start && $end ) ? $end - $start : 0;
	$v->{'progStart'} = $start || 0;
	$v->{'progEnd'}   = $end   || 0;
	$v->{'duration'}  = $seconds + CHUNK_SECONDS;
	main::DEBUGLOG && $log->is_debug && $log->debug("Programme from $v->{'progStart'} to $v->{'progEnd'}, duration $seconds");
	return;
}


# seconds into the programme at the current position, from the segment time; the line
# number only as a fallback
sub _secondsIn {
	my ( $self, $arr ) = @_;
	my $v  = $self->vars;
	my $ep = _segEpoch( $arr->[ $v->{'arrayPlace'} ] // '' );
	if ( !$ep ) {    # past the end: the last segment, plus its length
		for ( my $i = $#$arr ; $i >= 6 ; $i-- ) { if ( my $e = _segEpoch( $arr->[$i] ) ) { $ep = $e + CHUNK_SECONDS * 1000; last } }
	}
	if ( $ep && $v->{'progStart'} ) {
		my $s = $ep / 1000 - $v->{'progStart'};
		return $s if $s >= 0;
	}
	return ( ( $v->{'arrayPlace'} - 6 ) / 2 ) * CHUNK_SECONDS;
}


sub setTimings {
	my $self = shift;
	my $secondsIn = shift;
	my $v        = $self->vars;
	my $client = ${*$self}{'client'};
	my $song     = ${*$self}{'song'};

	main::DEBUGLOG && $log->is_debug && $log->debug("Setting to $secondsIn ");


	#fix progress bar

	# this stream's song, which is not yet the playing song when the next programme is
	# streamed while the previous one still plays
	$song->can('startOffset')
	  ? $song->startOffset($secondsIn)
	  : ( $song->{startOffset} = $secondsIn );
	my $playing = $client->can('playingSong') ? $client->playingSong() : undef;
	$client->master()->remoteStreamStartTime( time() - $secondsIn ) if $playing && $playing == $song;
	$song->duration( $v->{'duration'} );
	$song->track->secs( $v->{'duration'});
	Slim::Music::Info::setDelayedCallback( $client, sub { Slim::Control::Request::notifyFromArray( $client, ['newmetadata'] ); }, 'output-only' );

	return;

}


sub new {
	my $class  = shift;
	my $args   = shift;

	my $song  = $args->{'song'};
	my $props = $song->pluginData('props');

	$log->debug("New called ");

	return undef if !defined $props;

	main::INFOLOG && $log->is_info && $log->info('Props  : ' . Dumper($props));


	my $client = $args->{client};
	my $masterUrl = $song->track()->url;
	main::INFOLOG && $log->is_info && $log->info('Remote streaming  : ' . $masterUrl);

	my $self = $class->SUPER::new;

	main::INFOLOG && $log->is_info && $log->info('set up vars ...');

	my $isSeeking = 0;
	my $seekdata =$song->can('seekdata') ? $song->seekdata : $song->{'seekdata'};
	my $startTime = $seekdata->{'timeOffset'};

	if ($props->{restart}) {
		$startTime = 0;
		$isSeeking = 1;
		$props->{restart} = 0;  #Resetting for in case of next seek.
		$song->pluginData( props   => $props );
		main::DEBUGLOG && $log->is_debug && $log->debug("Restarting at beginning of track");
	}

	# a seek requested by LMS while the player reconnects (power cycle, reboot, network
	# drop) or powers on is LMS trying to continue where it was. For live radio we go live instead.
	# A seek by the user (rewind, scrub) does not come through these code paths and is kept.
	my $origin = _startOrigin();
	my $pauseEpoch = 0;
	if ( $startTime && $origin eq 'resume-after-pause' ) {
		# Resume where the player was paused, as long as that is in the programme that is
		# still on and Global still has the audio. The position is the broadcast time the player was
		# playing when LMS closed the stream (recorded in close()), not LMS's elapsed time, which is only
		# an estimate. The next programme change then goes back to live.
		my $pp = $song->pluginData('pausePos');
		my $finish = str2time( $props->{'finish'} || '' ) || 0;
		if ( ref $pp eq 'HASH' && $pp->{'epoch'} && $finish > time() && ( time() - $pp->{'epoch'} ) < PAUSE_MAX ) {
			$pauseEpoch = int( $pp->{'epoch'} * 1000 );
			my @t = localtime( int $pp->{'epoch'} );
			$log->warn( sprintf( "Resume after pause at broadcast time %02d:%02d:%02d", @t[ 2, 1, 0 ] ) );
		} else {
			$log->warn("Resume after pause: programme has ended or position unknown, starting live");
		}
		$song->pluginData( pausePos => undef );
		$startTime = 0;
		$isSeeking = 0;
	} elsif ($startTime && _calledFromReconnectOrPowerOn()) {
		# also after a pause: LMS closes the stream once the player buffer is full and
		# then seeks back to the pause position on resume, which played the radio minutes behind live
		$log->warn("Start requested by $origin, ignoring resume position $startTime s and starting live");
		$startTime = 0;
		$isSeeking = 0;
	}

	if ($startTime) {
		main::DEBUGLOG && $log->is_debug && $log->debug("Proposed Seek $startTime  -  offset $seekdata->{'timeOffset'}   ");

		#We can only recover from a pause if we are within the current programme
		if ( (!$props->{'finish'}) || str2time($props->{'finish'}) < time() ) {
			$log->warn('Not seeking and returning to live as paused too long');
			$isSeeking = 0;
		} else {
			$isSeeking = 1;
		}
	}

	my $heraldid = _getItemId($masterUrl);
	my $bufferLength = getBufferLength();

	my $resumeEpoch = 0;
	if ($props->{isContinue} && (str2time($props->{'oldFinishTime'}) > time() ) ) {
		main::DEBUGLOG && $log->is_debug && $log->debug("The last track didn't complete properly for some reason");
		$props->{isContinue} = 0;
		$props->{oldFinishTime} = '';
		$song->pluginData( props   => $props );

		# continue right after the last segment the player received, instead of
		# jumping back to "live minus buffer" (which replays audio the player already has)
		my $last = $song->pluginData('lastSegEpoch') || 0;
		if ( $props->{earlyEnd} && $last && !$startTime && ( (time() * 1000) - $last ) < (RESUME_WINDOW * 1000) ) {    # only after an error
			$resumeEpoch = $last;
			$log->warn("Previous programme stream ended early, will resume after segment $last");
		}
	}

	${*$self}{contentType} = 'aac';
	${*$self}{'song'}   = $args->{'song'};
	${*$self}{'client'} = $args->{'client'};
	${*$self}{'url'}    = $args->{'url'};
	${*$self}{'vars'} = {    	# variables which hold state for this instance:
		'inBuf'  => '',      	# buffer of received data
		'outBuf' => '',      	# buffer of processed audio
		'streaming' =>1,    	# flag for streaming, changes to 0 when all data received
		'fetching' => 0,        # waiting for HTTP data
		'firstIn' => 1,        	# Indicator to show this is th first audio chunk
		'arrayPlace'   => 0, 	# Current position in the m3u8 array
		'm3u8Arr' => 0, 		# m3u8 array
		'm3u8' => '',			# URL of the m3u8
		'stationId' => $heraldid,	# Station ID
		'duration' => 0,		# Duration of current live programme
		'havem3u8' => 0,		# Indicator to show that we have the M3U8 URL
		'onlyMaster' => 0,		# Indicator to show that we have the M3U8 URL
		'lastm3u8' => 0,		# The time we last retrieved the contents of the M3U8
		'oldFinishTime' => $props->{oldFinishTime},    #The time the last programme finishied
		'isContinue' => $props->{isContinue},   #Indicator that we are continueing to the next live programme (track)
		'setTimings' => 0,		#Indicator that we have set the current programme timings
		'headers'	=> 0,		#M3U8 headers for http checking
		'ws' => 0,			# The web socket where we get the programme information (set by _startMetaWS)
		'wsRetries' => 0,		# programme web socket connection attempts that failed
		'closed' => 0,			# set when LMS closes this stream, stops retries
		'retryAt' => 0,			# earliest time for the next segment / playlist retry
		'resumeEpoch' => $resumeEpoch,	# resume after this segment epoch (ms) on first fetch
		'startMode' => '',		# how the start position was chosen (for the log)
		'lastSegEpoch' => 0,		# epoch (ms) of the last segment delivered to the player
		'reqSegEpoch' => 0,		# epoch (ms) of the last segment requested (in flight or delivered)
		'prevReqSegEpoch' => 0,		# value before that request, restored when it fails
		'playlistEnded' => 0,		# the last playlist read ended with #EXT-X-ENDLIST
		'lastLastItem' => '',		# last line of the previous playlist read
		'segLog' => [],			# [stream position (s), broadcast time (s)] per delivered segment
		'deliveredSecs' => 0,		# audio seconds delivered to the player in this stream
		'id3Changes' => [],		# [track id or '' (no track), broadcast time] where the in-band track info changes
		'id3Key' => undef,		# track id of the last delivered segment ('' = none, undef = no in-band info yet)
		'pendingMeta' => undef,		# display change waiting for its segment to arrive
		'progStart' => 0,		# programme start (epoch s) of the playlist being played
		'progEnd' => 0,			# programme end (epoch s)
		'trackWS' => 0,			# The web socket where we get the track information
		'trackWSRetries' => 0,		# failed track web socket connects in a row
		'trackData' => '',		# Where we hold the track data
		'lastTrackData' => time(),	# Time we got the last track
		'isSeeking' => $isSeeking,	# Are we starting as a result of a seek
		'pauseEpoch' => $pauseEpoch,	# resume at this broadcast time (ms) after a pause
		'origin' => $origin,		# which LMS code path started this stream (for the log)
		'seekOffset'=> $startTime,	# The seek offset
		'bufferLength' => $bufferLength,	# The preferences for how much buffer time from live edge we use
		'm3u8Delay'	=> 8,		# The seconds between checking for new m3u8 content, this reduces if nothing new.
		'retryCount' => 0,      # Streaming retries
	};

	#Kick off looking for m3u8
	$self->_startMetaWS();

	return $self;
}


# Connect to the programme web socket and subscribe. On failure (connect failed,
# or the socket breaks before we have the m3u8) retry with back-off instead of giving up,
# which previously left the stream waiting forever for data that never came.
sub _startMetaWS {
	my $self = shift;
	my $v    = $self->vars;

	return if $v->{'havem3u8'} || $v->{'closed'};

	my $heraldid = $v->{'stationId'};

	# asynchronous connect: subscribe once the connection is up
	# (a callback can come before connectAsync returns; then the object it returns is not kept)
	my $settled = 0;
	my $pending = Plugins::GlobalPlayerUK::simpleAsyncWS->connectAsync( 'wss://metadata.musicradio.com/v2/now-playing',
		sub {
			my $ws = shift;
			$settled = 1;
			main::DEBUGLOG && $log->is_debug && $log->debug("Connect Succeeeded");
			if ( $v->{'closed'} || $v->{'havem3u8'} ) {
				$ws->close();
				return;
			}
			$v->{'ws'} = $ws;
			$v->{'wsRetries'} = 0;
			$ws->send('{"actions":[{"type":"subscribe","service":"' . $heraldid . '"}]}');

			$ws->listenAsync(
				sub {
					my $readin = shift;
					main::DEBUGLOG && $log->is_debug && $log->debug("message arrived");
					if (! $self->inboundMetaData($readin))  {
						#unsubscribe and resubscribe to trigger again
						$ws->send('{"actions":[{"type":"unsubscribe","service":"' . $heraldid . '"}]}');
						$ws->send('{"actions":[{"type":"subscribe","service":"' . $heraldid . '"}]}');
					}
				},
				sub {
					$log->warn("Failed to read WebSocket for programme meta data");
					$self->_retryMetaWS() if !$v->{'havem3u8'};
				},
			);
		},
		sub {
			$settled = 1;
			$log->error("Failed to Connect to web socket: " . ( $_[0] // '' ));
			$self->_retryMetaWS();
		},
	);
	$v->{'ws'} = $pending unless $settled;

	return;
}


sub _retryMetaWS {
	my $self = shift;
	my $v    = $self->vars;

	return if $v->{'havem3u8'} || $v->{'closed'};

	if ($v->{'ws'}) {
		$v->{'ws'}->endListenAsync();
		$v->{'ws'}->close();    # also stops a connect that is still in progress
	}
	$v->{'ws'} = 0;

	$v->{'wsRetries'}++;
	my $delay = min( WS_RETRY_MAX_DELAY, 2 ** ($v->{'wsRetries'} - 1) );   # 1, 2, 4, 8, 15, 15 ...
	$log->warn("Programme web socket not available, retry $v->{'wsRetries'} in $delay s");

	Slim::Utils::Timers::killTimers($self, \&_startMetaWS);
	Slim::Utils::Timers::setTimer($self, time() + $delay, \&_startMetaWS);

	return;
}


# back-off for segment and playlist retries: 1, 2, 4, 8, 8, 8 s
sub _retryDelay {
	my $count = shift;
	return min( RETRY_MAX_DELAY, 2 ** ($count - 1) );
}


# true when we are (synchronously) inside LMS's player reconnect or power-on resume handling
sub _calledFromReconnectOrPowerOn {
	my $o = _startOrigin();
	return ( $o eq 'reconnect' || $o eq 'power-on' || $o eq 'rebuffer-failed' ) ? 1 : 0;    # not after a pause
}


# which LMS code path asked for this stream (synchronous call stack), for the log and
# for deciding when to ignore a requested resume position
sub _startOrigin {
	my @subs;
	for ( my $i = 1 ; $i < 200 ; $i++ ) {
		my @frame = caller($i) or last;
		push @subs, $frame[3];
	}
	return 'reconnect'          if grep { /^Slim::Player::\w+::reconnect$/ } @subs;
	return 'power-on'           if grep { $_ eq 'Slim::Player::Player::resumeOnPower' } @subs;
	return 'resume-after-pause' if grep { $_ eq 'Slim::Player::StreamingController::_JumpOrResume' } @subs;
	# LMS gives up rebuffering after 30 s and restarts at the elapsed song time
	return 'rebuffer-failed'    if grep { $_ eq 'Slim::Player::Player::_buffering' } @subs;
	return 'user-seek'          if grep { $_ eq 'Slim::Control::Commands::timeCommand' } @subs;
	if ( my ($cmd) = map { /^Slim::Control::Commands::(\w+)Command$/ ? $1 : () } @subs ) {
		return "command $cmd";
	}
	return 'next-track'         if grep { /^Slim::Player::StreamingController::(?:_RetryOrNext|_getNextTrack|_NextIfMore|_StopNextIfMore)$/ } @subs;
	return 'lms-restart'        if grep { $_ eq 'Slim::Player::StreamingController::_JumpToTime' } @subs;
	return 'other';
}


# epoch in ms from a segment line (file name starts with a 13 digit epoch), 0 if not a segment
sub _segEpoch {
	my $line = shift // '';
	return ( $line =~ m{(?:^|/)(\d{13})[^/]*$} ) ? $1 + 0 : 0;
}


# index of the first segment newer than $epochMs. If there is none yet, return a
# position just past the last segment, so sysread waits for the next playlist refresh.
sub _placeAfterEpoch {
	my ( $arr, $epochMs ) = @_;
	my $lastSeg = 0;

	for ( my $i = 6 ; $i < scalar @$arr ; $i++ ) {
		my $e = _segEpoch( $arr->[$i] ) or next;
		return $i if $e > $epochMs;
		$lastSeg = $i;
	}
	return $lastSeg ? $lastSeg + 2 : 6;
}


sub trackMetaData {
	my $self = shift;
	my $v   = $self->vars;

	return if $v->{'closed'};    # stream already closed by LMS

	#Do we have a websocket ?
	if (!$v->{'trackWS'}) {
		# asynchronous connect: subscribe once the connection is up
		# (a callback can come before connectAsync returns; then the object it returns is not kept)
		my $settled = 0;
		my $pending = Plugins::GlobalPlayerUK::simpleAsyncWS->connectAsync('ws://metadata.musicradio.com/v2/now-playing',
			sub {
				my $ws = shift;
				$settled = 1;
				main::DEBUGLOG && $log->is_debug && $log->debug("Connected to track WS");
				if ( $v->{'closed'} ) {
					$ws->close();
					return;
				}
				$v->{'trackWS'} = $ws;
				$v->{'trackWSRetries'} = 0;
				$ws->send('{"actions":[{"type":"subscribe","service":"' . $v->{'stationId'} . '"}]}');
				$ws->listenAsync(
					sub {
						my $buf = shift;
						main::DEBUGLOG && $log->is_debug && $log->debug("Message received from web socket");
						$self->inboundTrackMetaData($buf);
					},
					sub {
						$log->warn("Failed to read WebSocket");
						$ws->endListenAsync();
						$ws->close();
						$v->{'trackWS'} = 0;
						return if $v->{'closed'};
						# start listening to track meta data in 30 seconds
						Slim::Utils::Timers::killTimers($self, \&trackMetaData);
						Slim::Utils::Timers::setTimer($self, time() + 30, \&trackMetaData);
					}
				);
				Slim::Utils::Timers::killTimers($self, \&sendHeartBeat);    # no duplicate heartbeat timers after a reconnect
				$self->sendHeartBeat();
			},
			sub {
				$settled = 1;
				$log->error("Failed to Connect to track web socket: " . ( $_[0] // '' ));

				# drop the failed socket (it blocked any later attempt) and retry with back-off,
				# instead of showing only the programme info until the next programme
				$v->{'trackWS'} = 0;
				return if $v->{'closed'};
				$v->{'trackWSRetries'}++;
				my $delay = min( TRACK_WS_MAX_DELAY, 5 * 2 ** ($v->{'trackWSRetries'} - 1) );    # 5, 10, 20, 40, 60 ...
				$log->warn("Track meta data web socket not available, retry $v->{'trackWSRetries'} in $delay s");
				Slim::Utils::Timers::killTimers($self, \&trackMetaData);
				Slim::Utils::Timers::setTimer($self, time() + $delay, \&trackMetaData);
			}
		);
		$v->{'trackWS'} = $pending unless $settled;
	}

	return;
}


sub inboundTrackMetaData {
	my $self = shift;
	my $metaData = shift;
	my $v        = $self->vars;
	my $song  = ${*$self}{'song'};
	my $client = ${*$self}{'client'};

	if ( length($metaData) > 5 ) {
		my $json = eval { decode_json($metaData) };    # ignore unreadable messages
		if ( ref $json ne 'HASH' ) {
			$log->warn('Unreadable message from Global ignored: ' . substr( $metaData, 0, 200 ));
			return;
		}
		my $props = $song->pluginData('props');
		
		if ($v->{'tempm3u8'} == 1 && $json->{current_show}->{start} ne $props->{'start'}) {
				main::DEBUGLOG && $log->is_debug && $log->debug("Resetting Props, have the real ones now");
			$props = generateProps($json);
			$song->pluginData( props   => $props );

			$self->_setProgramme( str2time($props->{'start'}), str2time($props->{'finish'}) );
			
			$v->{'m3u8'} = $props->{'m3u8'};
			$v->{'havem3u8'} = 1;
			$v->{'tempm3u8'} = 0;
			$v->{'setTimings'} = 0;			

			$v->{'onlyMaster'} = 1;
			# the position in the real playlist is found by segment time on its first read
		}

		if ( $json->{'now_playing'}->{'type'} eq 'track') {

			my $track = $json->{'now_playing'}->{'title'} . ' by ' . $json->{'now_playing'}->{'artist'};


			main::DEBUGLOG && $log->is_debug && $log->debug("NEW TRACK ...  $track");


			# do not change the shared props now: the title is for live, the audio runs
			# behind. Set it when the audio catches up.
			my ( $title, $artist, $artwork ) = @{ $json->{'now_playing'} }{qw(title artist artwork)};

			if ($track ne $v->{'trackData'}) {
				$v->{'trackData'} = $track;

				$self->_atAudioTime( $json->{'now_playing'}->{'id'} // '',
					sub {
						my $p = $song->pluginData('props') || {};
						@{$p}{qw(title artist artwork)} = ( $title, $artist, $artwork );
						$song->pluginData( props   => $p );
						Slim::Control::Request::notifyFromArray( $client, ['newmetadata'] );
					}
				);
			}

		} else {
			main::DEBUGLOG && $log->is_debug && $log->debug("Returning to normal");			

			my $track = "";

			if ($track ne $v->{'trackData'}) {
				$v->{'trackData'} = $track;

				# back to the programme info when the audio gets there
				$self->_atAudioTime( '',
					sub {
						my $p = $song->pluginData('props') || {};
						$p->{title}   = $p->{'realTitle'};
						$p->{artist}  = $p->{'realArtist'};
						$p->{artwork} = $p->{'realArtwork'};
						$song->pluginData( props   => $p );
						Slim::Control::Request::notifyFromArray( $client, ['newmetadata'] );
					}
				);
			}
		}

	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug("No Json in payload, probably ping");
	}

}


# Run $cb when the audio the player plays reaches "now". Track meta data from the
# web socket is for live; the player is about bufferLength (+ its own buffer) behind. LMS's
# 'output-only' delay only counts the player's small decoded output buffer, so titles changed
# about 45-50 s too early. Here: delay = now - broadcast time of the audio being played, where
# that time = epoch of the first segment of our playlist + elapsed position in the track.
# Global puts its track info in every audio segment (ID3 COMM frame with a JSON text,
# track_info = base64 MessagePack: a list of {status, @ (playout start, epoch s), type, id}; status H
# is the item on air). Returns { id => ..., at => ... } for the item on air, {} when nothing is on air,
# undef when the segment carries no track info.
sub _id3TrackInfo {
	my $id3 = shift;
	return undef unless defined $id3 && $id3 =~ /track_info='([A-Za-z0-9+\/=]+)'/;
	my $items = eval { _msgpack( MIME::Base64::decode_base64($1) ) };
	return undef unless ref $items eq 'ARRAY';
	for my $item (@$items) {
		next unless ref $item eq 'HASH' && ( $item->{'status'} // '' ) eq 'H' && defined $item->{'id'};
		return { id => "$item->{'id'}", at => $item->{'@'} };
	}
	return {};
}


# minimal MessagePack decoder (maps, arrays, strings, integers, nil, booleans)
sub _msgpack {
	my $data = shift;
	my $pos  = 0;
	my $read = sub { my $n = shift; die "short\n" if $pos + $n > length $data; my $r = substr( $data, $pos, $n ); $pos += $n; return $r };
	my $dec;
	$dec = sub {
		my $b = ord( $read->(1) );
		return $b                                   if $b <= 0x7f;
		return { map { ( $dec->(), $dec->() ) } 1 .. ( $b & 0x0f ) } if ( $b & 0xf0 ) == 0x80;
		return [ map { $dec->() } 1 .. ( $b & 0x0f ) ]               if ( $b & 0xf0 ) == 0x90;
		return $read->( $b & 0x1f )                 if ( $b & 0xe0 ) == 0xa0;
		return $b - 256                             if $b >= 0xe0;
		return undef                                if $b == 0xc0;
		return 0                                    if $b == 0xc2;
		return 1                                    if $b == 0xc3;
		return unpack( 'C', $read->(1) )            if $b == 0xcc;
		return unpack( 'n', $read->(2) )            if $b == 0xcd;
		return unpack( 'N', $read->(4) )            if $b == 0xce;
		return unpack( 'c', $read->(1) )            if $b == 0xd0;
		return unpack( 's>', $read->(2) )           if $b == 0xd1;
		return unpack( 'l>', $read->(4) )           if $b == 0xd2;
		return unpack( 'q>', $read->(8) )           if $b == 0xcf || $b == 0xd3;
		return $read->( unpack( 'C', $read->(1) ) ) if $b == 0xd9;
		return $read->( unpack( 'n', $read->(2) ) ) if $b == 0xda;
		return [ map { $dec->() } 1 .. unpack( 'n', $read->(2) ) ] if $b == 0xdc;
		return { map { ( $dec->(), $dec->() ) } 1 .. unpack( 'n', $read->(2) ) } if $b == 0xde;
		die sprintf( "unsupported type 0x%02x\n", $b );
	};
	return $dec->();
}


# seconds of this stream the player has played (without the start offset LMS adds)
sub _streamPosition {
	my ( $client, $playing ) = @_;
	return $client->songElapsedSeconds() if $client->can('songElapsedSeconds');
	my $controller = $client->can('controller') ? $client->controller() : undef;
	return undef unless $controller && $controller->can('playingSongElapsed');
	my $offset = ( $playing->can('startOffset') ? $playing->startOffset() : $playing->{startOffset} ) || 0;
	return $controller->playingSongElapsed() - $offset;
}


# broadcast time of the audio the player is playing now, from the delivered segments
sub _playingBroadcastTime {
	my $self    = shift;
	my $v       = $self->vars;
	my $client  = ${*$self}{'client'};
	my $playing = $client->can('playingSong') ? $client->playingSong() : undef;
	return undef unless $playing && $playing == ${*$self}{'song'} && @{ $v->{'segLog'} || [] };
	my $pos = _streamPosition( $client, $playing );
	return undef unless defined $pos;
	my $hit;
	for my $e ( @{ $v->{'segLog'} } ) {
		last if $e->[0] > $pos;
		$hit = $e;
	}
	return $hit ? $hit->[1] + ( $pos - $hit->[0] ) : undef;
}


# Show new meta data when the audio it belongs to plays. Global sends the meta data
# about half a minute after the change went on air (when the segment is published), so the delay
# depends on the station and cannot be derived from the buffer length. In order of preference:
#  1. the in-band track change for this id in the delivered segments (exact, per station)
#  2. the start of the newest delivered segment (the change is in or near it)
#  3. everything the player has buffered
# $key is the track id from the meta data, '' for "no track" (programme info).
sub _atAudioTime {
	my ( $self, $key, $cb ) = @_;
	my $v = $self->vars;
	$v->{'pendingMeta'} = undef;    # newer meta data replaces a change that is still waiting

	my $change = $self->_findChange($key);
	if ( !defined $change && defined $v->{'id3Key'} ) {
		# the stream carries in-band info but this change is not in a delivered segment yet: wait for it
		my $pending = [ $key, $cb ];
		$v->{'pendingMeta'} = $pending;
		Slim::Utils::Timers::setTimer( ${*$self}{'client'}, time() + 20, sub {
			return unless $v->{'pendingMeta'} && $v->{'pendingMeta'} == $pending;
			return unless $self->_songActive();
			$v->{'pendingMeta'} = undef;
			$self->_scheduleAt( undef, $cb, 'no in-band change found' );
		} );
		return;
	}
	$self->_scheduleAt( $change, $cb, defined $change ? 'in-band' : 'no in-band info' );
	return;
}


# record where the in-band track info changes (called for every delivered segment)
sub _noteInBand {
	my ( $self, $segLine, $id3 ) = @_;
	my $v  = $self->vars;
	my $ti = _id3TrackInfo($id3) or return;
	my $key = $ti->{'id'} // '';
	return if defined $v->{'id3Key'} && $key eq $v->{'id3Key'};

	my $segTime = ( _segEpoch($segLine) || 0 ) / 1000;
	# The playout start time (@) matched what was heard better than the segment start (the item is
	# often only marked on air one or two segments later). But @ is sometimes a minute or more
	# before the segment that first marks it on air; then the segment start is safer.
	my $at = ( $ti->{'at'} && $segTime && $ti->{'at'} <= $segTime + 10 && $ti->{'at'} >= $segTime - 30 ) ? $ti->{'at'} : $segTime;
	$v->{'id3Key'} = $key;
	return unless $at;
	push @{ $v->{'id3Changes'} }, [ $key, $at ];
	shift @{ $v->{'id3Changes'} } while @{ $v->{'id3Changes'} } > 50;
	main::DEBUGLOG && $log->is_debug && $log->debug("In-band track change to '$key' at broadcast time $at");
	$self->_resolvePendingMeta($key);
	return;
}


# true while this stream's song is still playing or being streamed for this player
sub _songActive {
	my $self   = shift;
	my $client = ${*$self}{'client'} or return 0;
	my $song   = ${*$self}{'song'}   or return 0;
	for my $m (qw(playingSong streamingSong)) {
		next unless $client->can($m);
		my $s = $client->$m();
		return 1 if $s && $s == $song;
	}
	return 0;
}


sub _findChange {
	my ( $self, $key ) = @_;
	for my $c ( reverse @{ $self->vars->{'id3Changes'} || [] } ) {
		return $c->[1] if $c->[0] eq $key;
	}
	return undef;
}


sub _resolvePendingMeta {
	my ( $self, $key ) = @_;
	my $v = $self->vars;
	my $pending = $v->{'pendingMeta'};
	return unless $pending && $pending->[0] eq $key;
	$v->{'pendingMeta'} = undef;
	$self->_scheduleAt( $self->_findChange($key), $pending->[1], 'in-band, after waiting' );
}


sub _scheduleAt {
	my ( $self, $changeTime, $cb, $source ) = @_;
	my $v      = $self->vars;
	my $client = ${*$self}{'client'};
	my $now    = $self->_playingBroadcastTime();
	my $delay;

	if ( defined $changeTime && defined $now ) {
		$delay = $changeTime - $now;
	} elsif ( defined $now && @{ $v->{'segLog'} } ) {
		$delay  = $v->{'segLog'}[-1][1] - $now;
		$source = "$source, newest segment";
	}
	if ( !defined $delay || $delay > 600 ) {
		$delay  = Slim::Music::Info::getStreamDelay($client);
		$source = "$source, player buffer";
	}
	$delay = 0 if $delay < 0;

	# A change that is due before, or within 5 s after, one that has not been shown yet replaces it
	# (programme info for a few seconds between two tracks, or messages that crossed).
	my $when = time() + $delay;
	my $prev = $v->{'lastShow'};
	if ( $prev && !$prev->{'done'} && $when <= $prev->{'when'} + 5 ) {
		$prev->{'cancelled'} = 1;
		$source .= ', replaces the previous change';
	}
	my $entry = { when => $when };
	$v->{'lastShow'} = $entry;

	main::DEBUGLOG && $log->is_debug && $log->debug( sprintf( "Meta data shown in %.1f s (%s)", $delay, $source ) );
	Slim::Utils::Timers::setTimer( $client, $when, sub {
		$entry->{'done'} = 1;
		# not after the listener moved to another station or track
		$cb->() unless $entry->{'cancelled'} || !$self->_songActive();
	} );
	return;
}


sub sendHeartBeat {
	my $self 	= shift;
	my $v 		= $self->vars;
	main::DEBUGLOG && $log->is_debug && $log->debug("sending ws heartbeat");
	if ($v->{'trackWS'}) {
		$v->{'trackWS'}->send('heartbeat');
	}
	Slim::Utils::Timers::setTimer($self, time() + 30, \&sendHeartBeat);
}


sub inboundMetaData {
	my $self = shift;
	my $metaData = shift;
	my $v        = $self->vars;
	my $song  = ${*$self}{'song'};
	my $client = ${*$self}{'client'};

	if ( length($metaData) > 5 ) {
		my $json = eval { decode_json($metaData) };    # ignore unreadable messages
		if ( ref $json ne 'HASH' ) {
			$log->warn('Unreadable message from Global ignored: ' . substr( $metaData, 0, 200 ));
			return;
		}
		my $props = generateProps($json);
		main::DEBUGLOG && $log->is_debug && $log->debug("we have m3u8 : ". $props->{m3u8});

		if (   (length $props->{m3u8} && !$v->{'isContinue'})
			|| ($v->{'isContinue'} && length $props->{m3u8} && ( $props->{'finish'} ne $v->{'oldFinishTime'}))) {


			$self->_setProgramme( str2time($props->{'start'}), str2time($props->{'finish'}) );

			$v->{'ws'}->send('{"actions":[{"type":"unsubscribe","service":"' . $v->{'stationId'} . '"}]}');
			$v->{'ws'}->close();

			$v->{'m3u8'} = $props->{m3u8};
			$v->{'havem3u8'} = 1;
			$v->{'tempm3u8'} = 0;
			$v->{'onlyMaster'} = 1;

			$song->pluginData( props   => $props );
			Slim::Control::Request::notifyFromArray( $client, ['newmetadata'] );
			main::DEBUGLOG && $log->is_debug && $log->debug("Closed Initial Web Socket");
			return 1;
		}  else {

			main::DEBUGLOG && $log->is_debug && $log->debug("Creating Temporary m3u8");
			#Let's create a temporary solution so streaming can continue
			my $tempm3u8 = _createTemporarym3u8($props->{m3u8}, $v->{'oldFinishTime'} );


			# the temporary playlist starts where the previous programme finished; its end is a guess
			my $tStart = str2time( $v->{'oldFinishTime'} ) || 0;
			$self->_setProgramme( $tStart, $tStart ? $tStart + 7400 : 0, 7400 );

			$v->{'ws'}->send('{"actions":[{"type":"unsubscribe","service":"' . $v->{'stationId'} . '"}]}');
			$v->{'ws'}->close();

			$v->{'m3u8'} = $tempm3u8;
			$v->{'havem3u8'} = 1;
			$v->{'tempm3u8'} = 1;
			$v->{'onlyMaster'} = 1;

			$song->pluginData( props   => $props );
			main::DEBUGLOG && $log->is_debug && $log->debug("Closed Initial Web Socket");

			main::INFOLOG && $log->is_info && $log->info("Old info.  So carry on with guess...");
			return 1;

		}
	} else {
		main::DEBUGLOG && $log->is_debug && $log->debug("No Meta Data JSON : Could be server ping");    # normal, not a warning
	}
	return;
}

sub _createTemporarym3u8 {
	my $m3u8 = shift;
	my $oldFinishTime = shift;

	my $newm3u8 = $m3u8;
	my $dt = str2time($oldFinishTime);
	$dt += 7400;

	my $iso8601_string = strftime("%Y-%m-%dT%H:%M:%S+00:00", gmtime($dt));

	my $range = $oldFinishTime . '&playlistEndAt=' . $iso8601_string;
	$newm3u8 =~ s/(playlistStartFrom=).*/$1$range/;
	main::DEBUGLOG && $log->is_debug && $log->debug("Temporary m3u8 : $newm3u8 ");

	return $newm3u8;

}


sub sysread {
	use bytes;

	my $self = $_[0];

	# return in $_[1]
	my $maxBytes = $_[2];
	my $v        = $self->vars;
	my $song      = ${*$self}{'song'};
	my $masterUrl = $song->track()->url;

	my @m3u8arr = ();


	if ( !$v->{'fetching'} ) {
		if ($v->{'havem3u8'} && $v->{'m3u8Arr'}) {
			@m3u8arr = @{$v->{'m3u8Arr'}};

			# need more data
			if (   length $v->{'outBuf'} < MIN_OUT
				&& !$v->{'fetching'}
				&& $v->{'streaming'}
				&& ($v->{'arrayPlace'} < scalar @m3u8arr )
				&& ( time() >= $v->{'retryAt'} ) ) {    # honour retry back-off
				main::DEBUGLOG && $log->is_debug && $log->debug("Getting more data");
				$v->{'fetching'} = 1;

				if ( $v->{'firstIn'} ) {

					#Find starting point, always start from live, as we can't continue even if we have paused/rewound
					my $epoch = time() - $v->{'bufferLength'};
					main::DEBUGLOG && $log->is_debug && $log->debug("Initial live time : $epoch ");

					if ($v->{'isSeeking'}) {
						my $props = $song->pluginData('props');
						my $seekepoch = str2time($props->{'start'}) + $v->{'seekOffset'};

						if ($seekepoch < $epoch) {
							$epoch = $seekepoch;
						} else {
							$v->{'isSeeking'} = 0;
						}

						main::DEBUGLOG && $log->is_debug && $log->debug("Seeking and using the time : $epoch ");
					}

					my $placedByEpoch = 0;
					if ( $v->{'pauseEpoch'} ) {
						# resume after a pause: the segment that holds the paused position (at most
						# one segment is heard again), if Global still has it; otherwise live
						my ( $firstEp, $lastEp ) = ( 0, 0 );
						for my $l (@m3u8arr) { my $e = _segEpoch($l) or next; $firstEp ||= $e; $lastEp = $e }
						if ( $firstEp && $v->{'pauseEpoch'} >= $firstEp && $v->{'pauseEpoch'} <= $lastEp + CHUNK_SECONDS * 1000 ) {
							$v->{'arrayPlace'} = _placeAfterEpoch( \@m3u8arr, $v->{'pauseEpoch'} - CHUNK_SECONDS * 1000 );
							$placedByEpoch = 1;
							$v->{'startMode'} = 'resume after pause';
						} else {
							$self->setM3U8Array($epoch);
							$v->{'startMode'} = 'live (paused position no longer available)';
						}
					} elsif ( $v->{'resumeEpoch'} && !$v->{'isSeeking'} ) {
						# after an early end by error start at the later of: right after the last
						# segment the player received (no repeat), or the normal live point (no lag after a
						# long outage; the gap is skipped)
						if ( $v->{'resumeEpoch'} >= $epoch * 1000 ) {
							$v->{'arrayPlace'} = _placeAfterEpoch( \@m3u8arr, $v->{'resumeEpoch'} );
							$placedByEpoch = 1;
							$v->{'startMode'} = 'resume after early end';
						} else {
							$self->setM3U8Array($epoch);
							$v->{'startMode'} = 'live after early end (gap skipped)';
						}
					} elsif ((!$v->{'isContinue'}) || $v->{'isSeeking'} ) {
						$self->setM3U8Array($epoch);
					} else {
						# next programme: start right after the last segment the player received.
						# The previous track runs a few segments past the programme end, and those segments
						# were played again when the next programme started at its first segment.
						my $last = $song->pluginData('lastSegEpoch') || 0;
						my $behind = $last ? time() - $last / 1000 : 0;
						if ( $last && $behind <= $v->{'bufferLength'} + NEXT_LIVE_MARGIN ) {
							$v->{'arrayPlace'} = _placeAfterEpoch( \@m3u8arr, $last );
							$placedByEpoch = 1;
							$v->{'startMode'} = 'continue with next programme after last segment';
						} elsif ($last) {
							# behind live (after a pause or a seek): the old programme played to its
							# end, the new one starts live
							$self->setM3U8Array($epoch);
							$v->{'startMode'} = sprintf( 'live at programme change (was %d s behind)', $behind );
						} else {
							$v->{'arrayPlace'} = 6;
						}
					}

					#if its the last one in the m3u8 it doesn't give enough time and you get a pause, so adjusting
					if (!$v->{'isSeeking'} && !$placedByEpoch && ( $v->{'arrayPlace'} != 6) && (scalar @m3u8arr == ($v->{'arrayPlace'} + 1))) {    # not when placed after the last delivered segment
						$v->{'arrayPlace'} -= 2;
						main::DEBUGLOG && $log->is_debug && $log->debug("Reducing start point to allow startup");
					}

					$self->setTimings( $self->_secondsIn( \@m3u8arr ) );
					$v->{'setTimings'} = 1;

					# log where we start and how far that is behind live
					{
						my $mode = $v->{'startMode'}                         ? $v->{'startMode'}
						         : $v->{'isSeeking'}                         ? "seek to $v->{'seekOffset'} s into programme"
						         : $v->{'isContinue'}                        ? 'continue at start of next programme'
						         :                                             'live';
						my $segEp = _segEpoch( $m3u8arr[ $v->{'arrayPlace'} ] // '' );
						if ( !$segEp ) {
							for ( my $i = $#m3u8arr ; $i >= 6 ; $i-- ) { $segEp = _segEpoch( $m3u8arr[$i] ) and last }
						}
						if ($segEp) {
							my @t = localtime( int( $segEp / 1000 ) );
							$log->warn( sprintf( "Start (%s, %s): first segment from %02d:%02d:%02d, %d s behind live",
								$v->{'origin'} // '?', $mode, @t[ 2, 1, 0 ], time() - $segEp / 1000 ) );
						} else {
							$log->warn("Start ($v->{'origin'}, $mode): no segment time available");
						}
					}

					if (!$v->{'isSeeking'} ) {

						# start listening to track meta data in 15 seconds to give time to see programme
						Slim::Utils::Timers::setTimer($self, time() + 15, \&trackMetaData);
					}
					$v->{'firstIn'} = 0;
				}

				if ((!$v->{'setTimings'}) && $v->{'duration'} ) {
					$self->setTimings( $self->_secondsIn( \@m3u8arr ) );
					$v->{'setTimings'} = 1;
				}

				if ( $v->{'arrayPlace'} >= scalar @m3u8arr ) {
					# resumed at the live edge: next segment not published yet, wait for refresh
					main::DEBUGLOG && $log->is_debug && $log->debug("No segment at $v->{'arrayPlace'} yet, waiting for playlist refresh");
					$v->{'fetching'} = 0;
				} else {

				my $segLine = $m3u8arr[$v->{'arrayPlace'}];

				# safety net: never request a tag line (#...) as a segment, step to the next line
				if ( !_segEpoch($segLine) && $segLine =~ /^#/ ) {
					main::DEBUGLOG && $log->is_debug && $log->debug("Line $v->{'arrayPlace'} is not a segment ($segLine), moving on");
					$v->{'arrayPlace'}++;
					$v->{'fetching'} = 0;
					$! = EINTR;
					return undef;
				}
				my $url = _replaceUrl($v->{'m3u8'},$segLine);
				# real length of this segment from its #EXTINF line
				my $segSecs = ( ( $m3u8arr[ $v->{'arrayPlace'} - 1 ] // '' ) =~ /^#EXTINF:\s*([\d.]+)/ && $1 > 0 ) ? $1 : CHUNK_SECONDS;
				main::DEBUGLOG && $log->is_debug && $log->debug("Now at $v->{'arrayPlace'}");
				main::DEBUGLOG && $log->is_debug && $log->debug("Getting $url");


				$v->{'arrayPlace'} += 2;
				$v->{'prevReqSegEpoch'} = $v->{'reqSegEpoch'};
				$v->{'reqSegEpoch'} = _segEpoch($segLine) || $v->{'reqSegEpoch'};

				Slim::Networking::SimpleAsyncHTTP->new(
					sub {
						my $http = shift;
						main::DEBUGLOG && $log->is_debug && $log->debug("got chunk length: " . length ${ $http->contentRef } . " for $url");

						my %tagshash;
						my $bytesused = Plugins::GlobalPlayerUK::SegmentUtils::getID3frames(\%tagshash,${ $http->contentRef });
						main::DEBUGLOG && $log->is_debug && $log->debug("ID3 Bytes skipped $bytesused");

						my $availbytes = (length(${ $http->contentRef }) - $bytesused);
				
						$v->{'inBuf'} .= substr(${ $http->contentRef }, $bytesused, $availbytes);

						# remember what the player has received, survives into the next track
						if ( my $ep = _segEpoch($segLine) ) {
							$v->{'lastSegEpoch'} = $ep;
							$song->pluginData( lastSegEpoch => $ep );
							# where in the stream this segment starts and when it was broadcast
							push @{ $v->{'segLog'} }, [ $v->{'deliveredSecs'}, $ep / 1000 ];
							shift @{ $v->{'segLog'} } while @{ $v->{'segLog'} } > 200;
						}
						$v->{'deliveredSecs'} += $segSecs;

						# in-band track info: note where the track changes
						$self->_noteInBand( $segLine, substr( ${ $http->contentRef }, 0, $bytesused ) );

						# end of programme by time (a little past the programme end), not by line
						# number: line numbers shift once the playlist is a sliding window
						my $segEnd = ( _segEpoch($segLine) / 1000 ) + $segSecs;
						# or the playlist is final (#EXT-X-ENDLIST) and this was its last segment
						if ( ( $v->{'progEnd'} && _segEpoch($segLine) && $segEnd > $v->{'progEnd'} + END_OVERHANG )
							|| ( $v->{'playlistEnded'} && $v->{'arrayPlace'} >= scalar( @{ $v->{'m3u8Arr'} || [] } ) - 1 ) ) {
							main::DEBUGLOG && $log->is_debug && $log->debug("Programme end reached, end streaming");
							$v->{'streaming'} = 0;
							$song->pluginData( endMark => { reason => 'programme', time => time() } );
						}
						$v->{'retryCount'} = 0;
						$v->{'retryAt'} = 0;
						$v->{'fetching'} = 0;
					},

					# Called when no response was received or an error occurred.
					sub {
						main::DEBUGLOG && $log->is_debug && $log->debug("error: $_[1]");    # the retry line below says it all
						$v->{'retryCount'}++;

						if ($v->{'retryCount'} > RETRY_LIMIT) {
							$log->error("Failed to connect to $url ($_[1]) retry count exceeded ending stream");
							$v->{'streaming'} = 0;
							$song->pluginData( endMark => { reason => 'error', time => time() } );
						} else {
							# wait before retrying instead of hammering the CDN immediately
							my $delay = _retryDelay($v->{'retryCount'});
							$log->warn("Failed to connect to $url ($_[1]) retry $v->{'retryCount'} in $delay s");
							$v->{'retryAt'} = time() + $delay;
							$v->{'arrayPlace'} -= 2;
							$v->{'reqSegEpoch'} = $v->{'prevReqSegEpoch'};    # not delivered
						}

						$v->{'fetching'} = 0;

					}
				)->get($url,'User-Agent' => $uaString);
				}    # end of "segment available" block
			}
		}
	}


	# process all available data
	if ( length $v->{'inBuf'} ) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Procesing In Buffer');
		$v->{'outBuf'} .=   $v->{'inBuf'};
		$v->{'inBuf'} = '';
	}
	if (my $bytes = min( length $v->{'outBuf'}, $maxBytes ) ) {
		main::DEBUGLOG && $log->is_debug && $log->debug('Bytes . ' . $maxBytes . ' . ' . length $v->{'outBuf'});
		$_[1] = substr( $v->{'outBuf'}, 0, $bytes, '' );

		return $bytes;
	} elsif ( $v->{'streaming'} ) {
		if ($v->{'havem3u8'}) {
			if (!$v->{'fetching'} && $v->{'onlyMaster'} && ( time() >= $v->{'retryAt'} ) ) {    # back-off
				$v->{'fetching'} = 1;
				_getRealM3u8(
					$v->{'m3u8'},
					sub {
						my $realM3u8 = shift;
						$v->{'m3u8'} = $realM3u8;
						$v->{'onlyMaster'} = 0;
						main::DEBUGLOG && $log->is_debug && $log->debug("Have real m3u8 $realM3u8");
						$v->{'retryCount'} = 0;
						$v->{'retryAt'} = 0;
						$v->{'fetching'} = 0;
					},
					sub {
						# retry the master playlist with back-off instead of ending the stream at once
						$v->{'retryCount'}++;
						if ($v->{'retryCount'} > RETRY_LIMIT) {
							$log->error("failed to get M3u8 playlist, retry count exceeded ending stream");
							$v->{'streaming'} = 0;
							$song->pluginData( endMark => { reason => 'error', time => time() } );
						} else {
							my $delay = _retryDelay($v->{'retryCount'});
							$log->warn("failed to get M3u8 playlist, retry $v->{'retryCount'} in $delay s");
							$v->{'retryAt'} = time() + $delay;
						}
						$v->{'fetching'} = 0;
					}
				);

			} else {
				if ( !$v->{'fetching'} && (!$v->{'m3u8Arr'} || (($v->{'arrayPlace'} >= scalar @m3u8arr) && ( ($v->{'lastm3u8'} + $v->{'m3u8Delay'}) < time() ))) )  {    # >= : also refresh when exactly at the end
					main::DEBUGLOG && $log->is_debug && $log->debug('Getting Fresh M3u8 ' . Time::HiRes::time());
					$v->{'fetching'} = 1;
					$self->readM3u8(
						$v->{'m3u8'},
						sub {
							my $in=shift;
							main::DEBUGLOG && $log->is_debug && $log->debug('Have Array #' . scalar @{$in});
							$v->{'m3u8Arr'} =$in;
							$v->{'lastm3u8'} = time();

							# Our place in the playlist is always the segment after the last one
							# requested, found by segment time. Line numbers are not stable: they differ between
							# the temporary and the real programme playlist, and once a programme is longer than
							# Global keeps (about 4 hours) the playlist becomes a sliding window.
							if ( $v->{'reqSegEpoch'} ) {
								my $place = _placeAfterEpoch( $in, $v->{'reqSegEpoch'} );
								if ( $place != $v->{'arrayPlace'} ) {
									main::DEBUGLOG && $log->is_debug && $log->debug("Position by segment time: $v->{'arrayPlace'} -> $place");
									$v->{'arrayPlace'} = $place;
								}
							}

							my @lastCheckArr = @{$v->{'m3u8Arr'}};
							main::DEBUGLOG && $log->is_debug && $log->debug('last item  ' . $lastCheckArr[-1]);

							if (@lastCheckArr && ($lastCheckArr[-1] // '') eq END_OF_M3U8) {    # empty playlist
								# the playlist is final: end when no segment is left after our place
								$v->{'playlistEnded'} = 1;
								if ( $v->{'arrayPlace'} >= ( scalar @lastCheckArr ) - 1 ) {
									main::DEBUGLOG && $log->is_debug && $log->debug('Already got last item, ending streaming');
									$v->{'streaming'} = 0;
									$song->pluginData( endMark => { reason => 'programme', time => time() } );
								}

							} else {
								# nothing new when the last line is unchanged (the size stays the same
								# once the playlist is a sliding window)
								if ( ( $lastCheckArr[-1] // '' ) eq $v->{'lastLastItem'} ) {
									main::DEBUGLOG && $log->is_debug && $log->debug('No new segment yet');
									$v->{'m3u8Delay'} = 2;
								} else {
									main::DEBUGLOG && $log->is_debug && $log->debug('standard m3u8 wait');
									$v->{'m3u8Delay'} = 9;
								}
								$v->{'lastLastItem'}  = $lastCheckArr[-1] // '';
								$v->{'playlistEnded'} = 0;
							}
							$v->{'fetching'} = 0;

						},
						sub {
							my $connected = shift;
							main::DEBUGLOG && $log->is_debug && $log->debug('No new M3u8 available');
							$v->{'lastm3u8'} = time();
							if ($connected) {
								$v->{'m3u8Delay'} = 1;
							} else {
								$v->{'m3u8Delay'} = 9;
							}
							$v->{'fetching'} = 0;
						}
					);

				}
			}
		}
		$! = EINTR;
		return undef;
	}

	# end of streaming and make sure timer is not running
	main::INFOLOG && $log->is_info && $log->info("end streaming");


	return 0;
}


sub getBufferLength {
	my $bufferPrefs = $prefs->get('buffer');

	my $buffer = 50;

	if ( $bufferPrefs == 0 ) { #short
		$buffer = 40;
	} elsif ( $bufferPrefs == 2 ) {#long
		$buffer = 60;
	}
	main::INFOLOG && $log->is_info && $log->info("Buffer set to $buffer");
	return $buffer;
}


sub generateProps {
	my $json = shift;

	my $artwork = '';
	if ( $json->{current_show}->{watermarked_artwork} ) {
		$artwork = $json->{current_show}->{watermarked_artwork};
	} else {
		$artwork = $json->{current_show}->{artwork};
	}

	my $props = {
		m3u8 => $json->{current_show}->{live_restart}->{sd_url},
		start => $json->{current_show}->{start},
		finish => $json->{current_show}->{finish},
		title =>  $json->{current_show}->{name},
		realTitle => $json->{current_show}->{name},
		artist => $json->{current_show}->{schedule},
		realArtist =>  $json->{current_show}->{schedule},
		schedule =>  $json->{current_show}->{schedule},
		programmeId =>  $json->{current_show}->{programme_id},
		artwork =>  $artwork,
		realArtwork => $artwork,
	};

	main::DEBUGLOG && $log->is_debug && $log->debug('Props : ' . Dumper($props));
	return $props;

}


sub readM3u8 {
	my ( $self, $m3u8, $cbY, $cbN ) = @_;

	my $v = $self->vars;


		Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $content = ${ $http->contentRef };

			my @m3u8arr = split /\n/, $content;
			main::DEBUGLOG && $log->is_debug && $log->debug('m3u8 array size : ' . scalar @m3u8arr);

			$cbY->(\@m3u8arr);
		},
		sub {

			$log->error("Could not get audio ");
			$cbN->(0);

		}
	)->get($m3u8,  'User-Agent' => $uaString );

	return;
}


sub getMetadataFor {
	my ( $class, $client, $full_url ) = @_;

	my ($url) = $full_url =~ /([^&]*)/;
	my $song = $client->playingSong();

	my $meta = {title => $url};
	if ( $song && $song->currentTrack()->url eq $full_url ) {
		if (my $props = $song->pluginData('props') ) {
			$meta = {
				title => $props->{'title'},
				cover => $props->{'artwork'},
				artist => $props->{'artist'},
				type => 'AAC',
				bitrate => 'VBR',
			};

		}
	}
	return $meta;
}


sub explodePlaylist {
	my ( $class, $client, $uri, $cb ) = @_;

	$log->debug("Entering with $uri");

	if ( $uri =~ /^globalplayer:/) {
		if ( $uri =~ /_playlist_/gm){
			my $id = _getItemId($uri);
			Plugins::GlobalPlayerUK::GlobalPlayerFeeder::getPlaylistStreamUrl(
				$id,
				sub {
					my $stream = shift;

					$cb->([$stream]);
				},
				sub {
					$log->error("Failed to get playlist stream URL");
					$cb->([$uri]);
				}
			);
		} elsif ( $uri =~ /_schedulecatchup_/gm) {
			my $id = _getItemId($uri);
			Plugins::GlobalPlayerUK::GlobalPlayerFeeder::getCatchupStreamUrl(
				$id,
				sub {
					my $stream = shift;

					if ($main::VERSION lt '8.2.0') {
						$cb->([$stream->{url}]);
					} else {


						my $ret ={
							'type'  => 'opml',
							'title' => '',
							'items' => [$stream]
						};

						$cb->($ret);
					}
				},
				sub {
					$log->error("Failed to get playlist stream URL");
					$cb->([$uri]);
				}
			);
		} elsif ( $uri =~ /_podcastepisode_/gm) {
			my $id = _getItemId($uri);
			Plugins::GlobalPlayerUK::GlobalPlayerFeeder::getPlayableStreamUrl(
				$id,
				sub {
					my $stream = shift;

					$cb->([$stream]);

				},
				sub {
					$log->error("Failed to get playlist stream URL");
					$cb->([$uri]);
				}
			);
		} elsif ( $uri =~ /_catchup_|_podcast_/) {
			if ($main::VERSION lt '8.2.0') {
				$log->warn("Global Player Favourites only supported in LMS 8.2.0 and greater");
				$cb->(['Global Player Favourites require LMS 8.2.0 or greater']);
				return;
			}

			my $id = _getItemId($uri);

			if ( $uri =~ /_catchup_/ ) {
				Plugins::GlobalPlayerUK::GlobalPlayerFeeder::callAPI(undef, $cb, undef, { call => 'StationCatchupItems', id => $id } );
			} else { #podcast
				Plugins::GlobalPlayerUK::GlobalPlayerFeeder::callAPI(undef, $cb, undef, { call => 'PodcastEpisodes', id => $id } );
			}


		}else {
			$cb->([$uri]);
		}

	} else {
		$cb->([$uri]);
	}

	return;
}


sub _getItemId {
	my $url  = shift;

	my @id  = split /_/x, $url;
	return $id[2];
}


sub _getRealM3u8 {
	my $parent = shift;
	my $cbY = shift;
	my $cbN = shift;


	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $content = ${ $http->contentRef };
			my @m3u8arr = split /\n/, $content;

			my $m3u8 = $m3u8arr[3];
			my $newm3u8 = _replaceUrl($parent, $m3u8);

			main::DEBUGLOG && $log->is_debug && $log->debug("New m3u8 = $newm3u8 ");
			$cbY->($newm3u8);

		},# Called when no response was received or an error occurred.
		sub {
			$log->error("Could not get audio ");
			$cbN->();

		}
	)->get($parent, 'User-Agent' => $uaString);


}


sub _replaceUrl {
	my $inUrl = shift;
	my $rep = shift;

	my @urlsplit = split('/', $inUrl);
	$urlsplit[-1] = $rep;
	my $newurl = join('/', @urlsplit );

	return $newurl;
}

1;