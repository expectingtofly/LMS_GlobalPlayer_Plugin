package Plugins::GlobalPlayerUK::simpleAsyncWS;

# Lyrion Music Server Copyright 2024 Lyrion Community.
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License,
# version 2.

# This class provides a non-blocking WebSockets client connection from Lyrion Music Server.

# This class is intended for plugins and other code needing simply to
# handle a persistent websockets connections.  If you have more complex
# needs consider writing a fuller implementation.

# more documentation at end of file.

use strict;

use IO::Socket;
use IO::Socket::SSL;
use IO::Select;
use Protocol::WebSocket::Client;

use Data::Dumper;

use Slim::Utils::Log;
use Slim::Utils::Prefs;

my $log = logger('plugin.globalplayeruk');

sub init {}

sub new {
	my ( $class, $url, $cbConnected, $cbConnectFailed) = @_;

	my $self = {
		client     => 0,
		tcp_socket   => 0,
		socket_open  => 0,
		pong_count   => 0,
		continue_listening => 0,
		cb_Read  => 0,
		cb_Read_Failed => 0,
	};

	bless $self, $class;

	$self->_connect( $url, $cbConnected, $cbConnectFailed );

	return $self;
}

sub isOpen {
	my ($self) = @_;

	return $self->{socket_open};
}

sub close {
	my ($self) = @_;

	# tolerate a socket that was never opened
	main::INFOLOG && $log->is_info && $log->info("Close web socket connect with status: " . ($self->{tcp_socket} ? ($self->{tcp_socket}->connected() // 0) : 'never opened') );

	$self->{continue_listening} = 0;
	$self->{client}->disconnect if $self->{client};
	$self->{tcp_socket}->close if $self->{socket_open};
	$self->{socket_open} =0;

	return;
}


sub _connect {
	my ( $self, $url, $cbConnected, $cbConnectFailed ) = @_;

	main::DEBUGLOG && $log->is_debug && $log->debug("Connecting to webSocket $url");

	my ($proto, $host, $port, $path);
	if ($url =~ m/^(?:(?<proto>ws|wss):\/\/)?(?<host>[^\/:]+)(?::(?<port>\d+))?(?<path>\/.*)?$/){
		$host = $+{host};
		$path = $+{path};
		if (defined $+{proto} && defined $+{port}) {
			$proto = $+{proto};
			$port = $+{port};
		} elsif (defined $+{port}) {
			$port = $+{port};
			if ($port == 443) { $proto = 'wss' }
			else { $proto = 'ws' }
		} elsif (defined $+{proto}) {
			$proto = $+{proto};
			if ($proto eq 'wss') { $port = 443 }
			else { $port = 80 }
		} else {
			$proto = 'ws';
			$port = 80;
		}
	} else {
		$log->warn("Failed to parse $url");
		$cbConnectFailed->("Failed to parse Host/Port from URL $url");
	}

	main::INFOLOG && $log->is_info && $log->info("Attempting to open socket to $proto://$host:$port...");

	if ($proto eq 'wss') {
		IO::Socket::SSL::set_defaults(SSL_verify_mode => Net::SSLeay::VERIFY_NONE())
		  if preferences('server')->get('insecureHTTPS');

		$self->{tcp_socket} = IO::Socket::SSL->new(
			PeerAddr => $host,
			PeerPort => "$proto($port)",
			Proto => 'tcp',
			Blocking => 1,
			Timeout => 10,    # never block LMS longer than this on connect
			SSL_startHandshake => 1,
		);
	} else {
		$self->{tcp_socket} = IO::Socket::INET->new(
			PeerAddr => $host,
			PeerPort => "$proto($port)",
			Proto => 'tcp',
			Blocking => 1,
			Timeout => 10,
		);
	}

	# stop here if the socket could not be opened, instead of carrying on with an
	# undefined socket (which marked the connection as open and called the failure callback twice)
	if (!$self->{tcp_socket}) {
		my $err = ($proto eq 'wss') ? "$!,$IO::Socket::SSL::SSL_ERROR" : "$!";
		$self->{socket_open} = 0;
		$cbConnectFailed->("Failed to connect to socket: $err");
		return;
	}


	main::INFOLOG && $log->is_info && $log->info("Trying to create Protocol::WebSocket::Client handler for $url...");
	$self->{client} = Protocol::WebSocket::Client->new(url => $url);
	$self->{socket_open} = 1;

	# Set up the various methods for the WS Protocol handler
	#  On Write: take the buffer (WebSocket packet) and send it on the socket.
	$self->{client}->on(
		write => sub {
			my $client = shift;
			my ($buf) = @_;

			main::DEBUGLOG && $log->is_debug && $log->debug("Sending $buf ...");

			syswrite $self->{tcp_socket}, $buf if $self->{socket_open};
		}
	);

	# On Connect: this is what happens after the handshake succeeds, and we
	#  are "connected" to the service.
	$self->{client}->on(
		connect => sub {
			my $client = shift;
			main::INFOLOG && $log->is_info && $log->info("Successfully Connected to $url...");
			$cbConnected->();

		}
	);

	$self->{client}->on(
		error => sub {
			my $client = shift;
			my ($buf) = @_;

			$log->error("ERROR ON WEBSOCKET: $buf");
			$self->_readFailed();			
		}
	);

	$self->{client}->on(
		read => sub {
			my $client = shift;
			my ($buf) = @_;
			main::INFOLOG && $log->is_info && $log->info("Message Recieved : $buf");
			$self->_read($buf);
		}
	);


	$self->{client}->on(
		ping => sub {
			my $client = shift;
			my ($buf) = @_;
			main::DEBUGLOG && $log->is_debug && $log->debug("Ping sent, sending pong : " . sprintf("%v02X", $buf));
			$client->pong($buf);
		}
	);

	main::INFOLOG && $log->is_info && $log->info("connecting to client");
	$self->{client}->connect;

	# read until handshake is complete.
	while (!$self->{client}->{hs}->is_done){
		my $recv_data;

		my $bytes_read = sysread $self->{tcp_socket}, $recv_data, 16384;

		if (!defined $bytes_read) {
			$log->error("sysread on tcp_socket failed: $!");
			$cbConnectFailed->("WS Handshake failed");
			return;
		}elsif ($bytes_read == 0) {
			$log->error("Connection terminated.");
			$cbConnectFailed->("WS Handshake failed");
			return;
		}

		$self->{client}->read($recv_data);
	}

	return;
}


sub _read {
	my ($self, $buf) = @_;

	$self->{cb_Read}->($buf);

	return;
}

sub _readFailed {
	my ($self) = @_;
	
	$self->{continue_listening} = 0;
	main::INFOLOG && $log->is_info && $log->info("Read errored so attempting callback");
	$self->{cb_Read_Failed}->();

	return;
}


sub listenAsync {
	my ($self, $cbRead, $cbReadFailed ) = @_;

	main::INFOLOG && $log->is_info && $log->info("Starting To Listen Async");

	$self->{cb_Read} = $cbRead;
	$self->{cb_Read_Failed} = $cbReadFailed;

	$self->{continue_listening} = 1;

	$self->_receiveAsync();

	return;
}


sub endListenAsync {
	my ($self) = @_;

	main::INFOLOG && $log->is_info && $log->info("Ending To Listen Async");

	$self->{continue_listening} = 0;

	return;
}


sub _receiveAsync {
	my ($self) = @_;

	$self->_receive(1);

	return;
}


sub receiveSync {
	my ($self, $timeout, $cbRead, $cbReadFailed ) = @_;

	main::INFOLOG && $log->is_info && $log->info("Single Receive sync timeout : $timeout");

	#Set callack on object
	$self->{cb_Read} = $cbRead;
	$self->{cb_Read_Failed} = $cbReadFailed;
	$self->{continue_listening} = 0;

	$self->_receive(0, $timeout);

	return;
}


sub _receive {
	my ($self, $isAsync, $timeout) = @_;
	main::DEBUGLOG && $log->is_debug && $log->debug("Starting Listening");

	#Operation to check on the socket reading
	#if isAsync is true it will check in a non-blocking way and initiate a future check asynchronously for continuose listening.
	#if isAync is false it will wait for something to arrive for $timeout length. This is blocking so suggest this is < 1 second.  This is a single read.

	if ( !$isAsync || ($isAsync && $self->{continue_listening}) ) {

		my $s = IO::Select->new();
		$s->add($self->{tcp_socket});
		$! = 0;

		main::DEBUGLOG && $log->is_debug && $log->debug("Checking the socket for something to read");
		my @ready = $isAsync ? $s->can_read(0) : $s->can_read($timeout);

		if (@ready) {
			my $recv_data;
			my $bytes_read = sysread $ready[0], $recv_data, 16384;
			if (!defined $bytes_read) {

				$log->error("Error reading from socket : $!");
				$self->{cb_Read_Failed}->();

				# poll again in 1 second
				$self->_continueListen(1) if $isAsync;

			} elsif ($bytes_read == 0) {

				# Remote socket closed
				$log->error("Connection terminated by remote. $!");

				$self->{cb_Read_Failed}->();

				# We will not continue (if ASync)

			} else {

				main::DEBUGLOG && $log->is_debug && $log->debug("Received data : " . Dumper($recv_data));
				$self->{client}->read($recv_data);

				# if Async poll immediately so that we pull everything off the socket if something is there.
				$self->_continueListen(0) if $isAsync;

			}

		} else {

			main::DEBUGLOG && $log->is_debug && $log->debug("No Data Present, continue listening");

			# poll again in 1 second
			$self->_continueListen(1) if $isAsync;

		}
	}

	return;
}


sub _continueListen {
	my ($self, $pollTimeSeconds) = @_;

	Slim::Utils::Timers::setTimer($self, time() + $pollTimeSeconds, \&_receiveAsync);

	return;
}


sub send {
	my ($self, $buf) = @_;

	main::INFOLOG && $log->is_info && $log->info("Sending on web socket : " . Dumper($buf));
	$self->{client}->write($buf);

	return;
}

1;

__END__

=head1 NAME

Slim::Networking::SimpleAsyncWS - Simple WS Client with asynchronous non-blocking socket listening

=head1 SYNOPSIS

use Slim::Networking::SimpleAsyncWS

sub exampleErrorCallback {  

    print("Oh no! An error!\n");
}

sub exampleWeAreConnected {  

    print("We are connected");
}

sub exampleCallback {
    my $buf = shift;   

    print("Got the message.\n");
	print($buf);
}

my $ws = Slim::Networking::SimpleAsyncHTTP->new(
	'wss://ws.sample.com/whats-occurring'
	\&exampleWeAreConnected,
	\&exampleErrorCallback
);

# we can continually listen in a non-blocking way to this websocket
# Every time something arrives on the socket the callback will be called
$ws->listenAsync(
	\&exampleCallback,
	\&exampleErrorCallback
);

#We can send something to the server
$ws->send("subcribe!");

#......Some time later close the web socket when you have finished listening
$ws->close();


=head1 DESCRIPTION

This class provides a way within the Lyrion Music Server to listen on a web socket
in an asynchronous, non-blocking way.  

=cut


1;