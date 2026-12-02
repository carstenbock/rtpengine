#!/usr/bin/perl

# volte.io: --one-way-timeout / --one-way-url.
#
# A UE that leaves coverage during a call sends no BYE; the other party keeps
# sending, so the ordinary --timeout (every stream silent) never fires. With
# --one-way-timeout the daemon reports a call in which one audio stream that
# should receive media has been silent, and leaves the decision to the SIP
# proxy. It must not report a call with media in both directions, nor a side
# that is on hold.

use strict;
use warnings;
use NGCP::Rtpengine::Test;
use NGCP::Rtpclient::SRTP;
use NGCP::Rtpengine::AutoTest;
use Test::More;
use IO::Socket::INET;
use File::Temp qw(tempfile);
use JSON;
use POSIX ();
use Time::HiRes qw(sleep);


# receiver of the reports: appends one line per POST body to a file
my (undef, $reports_file) = tempfile(UNLINK => 1);
my $listener = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 6677,
		ReuseAddr => 1) or die "listen: $!";
my $receiver = fork() // die;
if (!$receiver) {
	$SIG{TERM} = sub { POSIX::_exit(0) };
	while (my $conn = $listener->accept()) {
		my ($head, $len) = ('', 0);
		while (my $line = <$conn>) {
			$len = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
			last if $line =~ /^\r?\n$/;
		}
		my $body = '';
		read($conn, $body, $len) if $len;
		open(my $fh, '>>', $reports_file) or die;
		print $fh "$body\n";
		close($fh);
		print $conn "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
		close($conn);
	}
	exit;
}
# The parent keeps its copy of the listening socket open: under the test
# preload library a close() removes the socket file the daemon connects to.
END {
	if ($receiver) {
		kill('TERM', $receiver);
		waitpid($receiver, 0);
		close($listener);
	}
}

sub reports_for {
	my ($call_id) = @_;
	open(my $fh, '<', $reports_file) or return ();
	my @all = map { decode_json($_) } grep { /\S/ } <$fh>;
	return grep { $_->{'call-id'} eq $call_id } @all;
}


autotest_start(qw(--config-file=none -t -1 -i 203.0.113.1
			-n 2223 -f -L 7 -E --one-way-timeout=2
			--one-way-url=http://127.0.0.1:6677/report))
		or die;


my ($sock_a, $sock_b, $port_a, $port_b, $seq);

sub sdp {
	my ($ip, $port, $dir) = @_;
	return <<SDP;
v=0
o=- 1545997027 1 IN IP4 $ip
s=tester
t=0 0
m=audio $port RTP/AVP 0
c=IN IP4 $ip
a=$dir
SDP
}

# $seconds of media: A always sends, B only when $b_sends
sub talk {
	my ($seconds, $b_sends) = @_;
	for (1 .. $seconds * 4) {
		$seq++;
		snd($sock_a, $port_b, rtp(0, $seq, 3000 + $seq * 160, 0x1234, "\x00" x 160));
		rcv($sock_b, $port_a, rtpm(0, $seq, 3000 + $seq * 160, 0x1234, "\x00" x 160));
		if ($b_sends) {
			snd($sock_b, $port_a, rtp(0, $seq, 4000 + $seq * 160, 0x5678, "\x00" x 160));
			rcv($sock_a, $port_b, rtpm(0, $seq, 4000 + $seq * 160, 0x5678, "\x00" x 160));
		}
		sleep(0.25);
	}
}


# one side vanishes: B answered and never sends

($sock_a, $sock_b) = new_call([qw(198.51.100.1 3000)], [qw(198.51.100.3 3002)]);

($port_a) = offer('silent callee', { }, sdp('198.51.100.1', 3000, 'sendrecv') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.1
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=sendrecv
a=rtcp:PORT
SDP

($port_b) = answer('silent callee', { }, sdp('198.51.100.3', 3002, 'sendrecv') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.3
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=sendrecv
a=rtcp:PORT
SDP

my $silent_call = cid();
my $silent_tag = tt();
$seq = 1000;
talk(5, 0);

my @reports = reports_for($silent_call);
ok(scalar(@reports) >= 1, 'a call with one silent side is reported');
is($reports[0]{event}, 'one-way-timeout', 'event name');
is($reports[0]{'silent-tag'}, $silent_tag, 'the silent side is named, not the one that sends');
ok($reports[0]{'silent-seconds'} >= 2, 'silence of at least the configured time');
ok(scalar(@reports) <= 3, 'reported once per interval, not on every timer run');

# the daemon only reports: the call is still there and still relays
talk(1, 0);
rtpe_req('delete', 'delete silent call');


# media in both directions: nothing to report

($sock_a, $sock_b) = new_call([qw(198.51.100.1 3010)], [qw(198.51.100.3 3012)]);

($port_a) = offer('both talk', { }, sdp('198.51.100.1', 3010, 'sendrecv') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.1
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=sendrecv
a=rtcp:PORT
SDP

($port_b) = answer('both talk', { }, sdp('198.51.100.3', 3012, 'sendrecv') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.3
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=sendrecv
a=rtcp:PORT
SDP

my $good_call = cid();
$seq = 2000;
talk(5, 1);
is(scalar(reports_for($good_call)), 0, 'a call with media in both directions is not reported');
rtpe_req('delete', 'delete good call');


# hold: A sends only (music on hold), B is not expected to send

($sock_a, $sock_b) = new_call([qw(198.51.100.1 3020)], [qw(198.51.100.3 3022)]);

($port_a) = offer('hold', { }, sdp('198.51.100.1', 3020, 'sendonly') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.1
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=sendonly
a=rtcp:PORT
SDP

($port_b) = answer('hold', { }, sdp('198.51.100.3', 3022, 'recvonly') . <<SDP);
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.3
s=tester
t=0 0
m=audio PORT RTP/AVP 0
c=IN IP4 203.0.113.1
a=rtpmap:0 PCMU/8000
a=recvonly
a=rtcp:PORT
SDP

my $hold_call = cid();
$seq = 3000;
talk(5, 0);
is(scalar(reports_for($hold_call)), 0, 'a side put on hold is not reported as silent');
rtpe_req('delete', 'delete held call');


done_testing();
