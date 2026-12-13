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
use Slim::Utils::Timers;
use Slim::Networking::Select;
use Slim::Networking::Async;
use Slim::Networking::Async::Socket;
use Errno ();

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

	# asynchronous connection: stop a pending connect or close the open socket
	if ( $self->{async} ) {
		$self->{closed} = 1;
		$self->{continue_listening} = 0;
		$self->{client}->disconnect if $self->{client} && $self->{socket_open};
		$self->_asyncTeardown();
		return;
	}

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
	# with a deadline: a server that accepts the connection but never answers
	# the handshake would otherwise block LMS indefinitely
	my $deadline = time() + 10;
	my $sel      = IO::Select->new( $self->{tcp_socket} );
	while (!$self->{client}->{hs}->is_done){
		my $recv_data;

		my $left = $deadline - time();
		my $sslPending = ( $proto eq 'wss' ) && $self->{tcp_socket}->pending;
		if ( !$sslPending && ( $left <= 0 || !$sel->can_read($left) ) ) {
			$log->error("No web socket handshake answer from $host within 10 s");
			$self->{socket_open} = 0;
			$self->{tcp_socket}->close;
			$cbConnectFailed->("WS Handshake timed out");
			return;
		}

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

	# a message that arrives together with the handshake, before anyone listens,
	# is kept for listenAsync() instead of calling an unset callback (which died)
	if ( ref $self->{cb_Read} ne 'CODE' ) {
		push @{ $self->{early} }, $buf;
		return;
	}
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

	# messages that arrived together with the handshake are delivered now
	while ( $self->{continue_listening} && @{ $self->{early} || [] } ) {
		$cbRead->( shift @{ $self->{early} } );
	}

	# asynchronous connection: LMS calls us when data arrives, no polling
	return if $self->{async};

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



# ---------------------------------------------------------------------------------------------
# Asynchronous connection. DNS (LMS's async resolver), the TCP connect and the TLS
# handshake do not block the server, and once connected LMS calls us when data arrives instead of
# polling every second. connectAsync() returns at once; $cbConnected->($ws) is called when the
# WebSocket handshake is done, $cbConnectFailed->($reason) when it cannot be set up.
# If the asynchronous path fails before the handshake, it falls back once to the blocking
# connect above (as before this change), so it can never do worse than the old code.
# The blocking new() is also kept for callers that need it (radio favourites lookup).

use constant ASYNC_TIMEOUT => 10;

sub connectAsync {
	my ( $class, $url, $cbConnected, $cbConnectFailed ) = @_;

	my $self = bless {
		client             => 0,
		tcp_socket         => 0,
		socket_open        => 0,
		pong_count         => 0,
		continue_listening => 0,
		cb_Read            => 0,
		cb_Read_Failed     => 0,
		async              => 1,
		closed             => 0,
		url                => $url,
		cb_Connected       => $cbConnected,
		cb_ConnectFailed   => $cbConnectFailed,
	}, $class;

	my ( $proto, $host, $port ) = _parseUrl($url);
	if ( !$host ) {
		$log->warn("Failed to parse $url");
		delete $self->{cb_ConnectFailed};
		$cbConnectFailed->("Failed to parse $url");
		return $self;
	}
	@{$self}{qw(proto host port)} = ( $proto, $host, $port );

	main::DEBUGLOG && $log->is_debug && $log->debug("Connecting asynchronously to $proto://$host:$port");

	Slim::Utils::Timers::setTimer( $self, time() + ASYNC_TIMEOUT * 2, \&_asyncTimeout );

	$self->{async_conn} = Plugins::GlobalPlayerUK::simpleAsyncWS::Async->new;
	$self->{async_conn}->open( {
		Host      => $host,
		PeerPort  => $port,
		Timeout   => ASYNC_TIMEOUT,
		onConnect => sub { $self->_asyncTcpConnected() },
		onError   => sub { my ( undef, $err ) = @_; $self->_asyncFailed( 'connect: ' . ( $err // '?' ) ) },
	} );

	return $self;
}


sub _parseUrl {
	my $url = shift;
	return unless defined $url && $url =~ m{^(?:(ws|wss)://)?([^/:]+)(?::(\d+))?(/.*)?$};
	my ( $proto, $host, $port ) = ( $1, $2, $3 );
	$proto ||= ( $port && $port == 443 ) ? 'wss' : 'ws';
	$port  ||= ( $proto eq 'wss' ) ? 443 : 80;
	return ( $proto, $host, $port );
}


# TCP is connected: for wss do the TLS handshake (non-blocking), then the WebSocket handshake
sub _asyncTcpConnected {
	my $self = shift;

	my $sock = $self->{async_conn} ? $self->{async_conn}->socket : undef;
	return $self->_asyncTeardown() if $self->{closed} || !$sock;
	$self->{tcp_socket} = $sock;

	if ( $self->{proto} ne 'wss' ) {
		return $self->_asyncStartWebSocket();
	}

	my %ssl = ( SSL_startHandshake => 0, SSL_hostname => $self->{host} );
	$ssl{SSL_verify_mode} = Net::SSLeay::VERIFY_NONE() if preferences('server')->get('insecureHTTPS');
	if ( !IO::Socket::SSL->start_SSL( $sock, %ssl ) ) {
		return $self->_asyncFailed( 'TLS: ' . ( $IO::Socket::SSL::SSL_ERROR // $! ) );
	}
	$self->{ssl} = 1;
	$self->_asyncTlsStep();

	return;
}


sub _asyncTlsStep {
	my $self = shift;
	my $sock = $self->{tcp_socket} or return;

	Slim::Networking::Select::removeRead($sock);
	Slim::Networking::Select::removeWrite($sock);
	return if $self->{closed};

	if ( $sock->connect_SSL ) {
		main::DEBUGLOG && $log->is_debug && $log->debug("TLS connected to $self->{host}");
		return $self->_asyncStartWebSocket();
	}

	my $err = $IO::Socket::SSL::SSL_ERROR;
	if ( $err == IO::Socket::SSL::SSL_WANT_READ() ) {
		Slim::Networking::Select::addRead( $sock, sub { $self->_asyncTlsStep() } );
	} elsif ( $err == IO::Socket::SSL::SSL_WANT_WRITE() ) {
		Slim::Networking::Select::addWrite( $sock, sub { $self->_asyncTlsStep() } );
	} else {
		$self->_asyncFailed("TLS handshake: $err");
	}

	return;
}


sub _asyncStartWebSocket {
	my $self = shift;
	my $sock = $self->{tcp_socket};
	my $url  = $self->{url};

	$self->{socket_open} = 1;
	$self->{wbuf}        = '';

	my $client = Protocol::WebSocket::Client->new( url => $url );
	$self->{client} = $client;

	$client->on( write => sub {
		my ( undef, $buf ) = @_;
		$self->_asyncWrite($buf);
	} );

	$client->on( connect => sub {
		Slim::Utils::Timers::killTimers( $self, \&_asyncTimeout );
		$self->{handshake_done} = 1;
		delete $self->{cb_ConnectFailed};
		main::INFOLOG && $log->is_info && $log->info("Successfully Connected to $url...");
		( delete $self->{cb_Connected} )->($self);
	} );

	$client->on( error => sub {
		my ( undef, $buf ) = @_;
		$log->error("ERROR ON WEBSOCKET: $buf");
		$self->_asyncFailed("WebSocket error: $buf");
	} );

	$client->on( read => sub {
		my ( undef, $buf ) = @_;
		main::INFOLOG && $log->is_info && $log->info("Message Recieved : $buf");
		if ( $self->{continue_listening} && $self->{cb_Read} ) {
			$self->{cb_Read}->($buf);
		} else {
			push @{ $self->{early} }, $buf;    # arrived before listenAsync(): keep it for then
		}
	} );

	$client->on( ping => sub {
		my ( $c, $buf ) = @_;
		main::DEBUGLOG && $log->is_debug && $log->debug('Ping sent, sending pong');
		$c->pong($buf);
	} );

	Slim::Networking::Select::addRead( $sock, sub { $self->_asyncReadable() } );

	$client->connect;    # sends the HTTP upgrade request; the answer arrives in _asyncReadable

	return;
}


# non-blocking write with a small queue (WebSocket messages here are tiny)
sub _asyncWrite {
	my ( $self, $buf ) = @_;
	return unless $self->{socket_open} && $self->{tcp_socket};

	$self->{wbuf} .= $buf if defined $buf;
	return unless length $self->{wbuf};

	my $sock = $self->{tcp_socket};
	my $n    = $self->{ssl} ? $sock->syswrite( $self->{wbuf} ) : syswrite( $sock, $self->{wbuf} );

	if ( !defined $n ) {
		if ( !( $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR} ) ) {
			return $self->_asyncFailed("write error: $!");
		}
		$n = 0;
	}
	substr( $self->{wbuf}, 0, $n, '' );

	if ( length $self->{wbuf} ) {
		Slim::Networking::Select::addWrite( $sock, sub { $self->_asyncWrite() } );
	} else {
		Slim::Networking::Select::removeWrite($sock);
	}

	return;
}


sub _asyncReadable {
	my $self = shift;

	while ( my $sock = $self->{tcp_socket} ) {
		my $buf = '';
		my $n   = $self->{ssl} ? $sock->sysread( $buf, 16384 ) : sysread( $sock, $buf, 16384 );

		if ( !defined $n ) {
			return if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};    # nothing complete yet
			return $self->_asyncFailed("read error: $!");
		}
		if ( $n == 0 ) {
			return $self->_asyncFailed('connection closed by remote');
		}

		$self->{client}->read($buf);

		# TLS can hold decrypted data that select() does not see
		last unless $self->{ssl} && $self->{tcp_socket} && $self->{tcp_socket}->pending;
	}

	return;
}


sub _asyncTimeout {
	my $self = shift;
	return if $self->{handshake_done} || $self->{closed};
	$self->_asyncFailed('timed out');
	return;
}


sub _asyncFailed {
	my ( $self, $reason ) = @_;

	return if $self->{closed} || $self->{failed};
	my $wasConnected = $self->{handshake_done};
	my $listening    = $self->{continue_listening};
	$self->_asyncTeardown();

	if ( !$wasConnected ) {
		# fall back to the blocking connect, as before this change
		$log->warn("Asynchronous web socket connect to $self->{url} failed ($reason), trying blocking connect");
		my $cbOk   = delete $self->{cb_Connected};
		my $cbFail = delete $self->{cb_ConnectFailed};
		my $ok     = 0;
		my $ws     = Plugins::GlobalPlayerUK::simpleAsyncWS->new( $self->{url}, sub { $ok = 1 }, sub { } );
		$self->{failed} = 1;
		if ( $ok && $ws->isOpen ) {
			$cbOk->($ws) if $cbOk;    # the caller continues with the blocking connection object
		} else {
			$ws->close if $ws->isOpen;
			$cbFail->($reason) if $cbFail;
		}
		return;
	}

	$self->{failed} = 1;
	$log->error("Web socket to $self->{url} lost: $reason");
	if ( $listening && $self->{cb_Read_Failed} ) {
		$self->{continue_listening} = 0;
		$self->{cb_Read_Failed}->();
	}

	return;
}


sub _asyncTeardown {
	my $self = shift;

	Slim::Utils::Timers::killTimers( $self, \&_asyncTimeout );
	if ( my $sock = $self->{tcp_socket} ) {
		Slim::Networking::Select::removeRead($sock);
		Slim::Networking::Select::removeWrite($sock);
		$sock->close;
	}
	$self->{socket_open} = 0;
	$self->{tcp_socket}  = 0;
	$self->{async_conn}->socket(undef) if $self->{async_conn};

	return;
}


sub send {
	my ($self, $buf) = @_;

	main::INFOLOG && $log->is_info && $log->info("Sending on web socket : " . Dumper($buf));
	return unless $self->{client} && $self->{socket_open};
	$self->{client}->write($buf);

	return;
}


# LMS async connection (async DNS + non-blocking TCP connect) with a plain socket;
# TLS is added afterwards with IO::Socket::SSL->start_SSL
package Plugins::GlobalPlayerUK::simpleAsyncWS::Async;

use base qw(Slim::Networking::Async);

sub new_socket {
	my ( $self, %args ) = @_;
	return Plugins::GlobalPlayerUK::simpleAsyncWS::Socket->new(
		PeerAddr => $args{PeerAddr} || $args{Host},
		PeerPort => $args{PeerPort},
	);
}


package Plugins::GlobalPlayerUK::simpleAsyncWS::Socket;

use base qw(IO::Socket::INET Slim::Networking::Async::Socket);

sub new {
	my ( $class, %args ) = @_;
	# non-blocking connect: returns at once, LMS's select loop tells when it is connected
	return $class->SUPER::new( %args, Proto => 'tcp', Blocking => 0 );
}

sub close {
	my $self = shift;
	Slim::Networking::Select::removeError($self);
	Slim::Networking::Select::removeRead($self);
	Slim::Networking::Select::removeWrite($self);
	return $self->SUPER::close(@_);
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