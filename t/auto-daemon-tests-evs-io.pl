#!/usr/bin/perl

# EVS without the 3GPP EVS codec library: rtpengine can only handle the EVS
# AMR-WB IO mode, using the AMR-WB codecs of libavcodec. These tests pin the
# offer/answer behaviour that makes an EVS phone usable in that setup, and that
# EVS stays untouched where nothing is transcoded.

use strict;
use warnings;
use NGCP::Rtpengine::Test;
use NGCP::Rtpclient::SRTP;
use NGCP::Rtpengine::AutoTest;
use Test::More;


$ENV{RTPENGINE_EXTENDED_TESTS} or exit();

# needs an AMR-WB encoder and decoder in libavcodec (libavcodec-extra)
my $codecs = `../daemon/rtpengine --config-file=none --codecs 2>/dev/null`;
$codecs =~ /EVS: supported in AMR-WB IO mode only/ or exit();


autotest_start(qw(--config-file=none -t -1 -i 203.0.113.1 -i 2001:db8:4321::1
			-n 2223 -f -L 7 -E))
		or die;

my ($sock_a, $sock_b, $port_a, $port_b, $ssrc, $resp);



# A phone offers the EVS primary mode only (TS 26.114: no evs-mode-switch in an
# initial offer). The carrier answers Opus. The answer to the phone must select
# EVS and add evs-mode-switch=1 (TS 26.445 A.3.3.1), otherwise the phone sends
# primary mode frames that cannot be decoded.

($sock_a, $sock_b) = new_call([qw(198.51.100.1 5000)], [qw(198.51.100.3 5002)]);

($port_a) = offer('EVS primary offer, transcode to carrier codecs',
	{ codec => { transcode => ['opus', 'G722', 'PCMA', 'PCMU'] } }, <<SDP);
v=0
o=SAMSUNG-IMS-UE 329627059146 0 IN IP4 198.51.100.1
s=SS VOIP
c=IN IP4 198.51.100.1
t=0 0
m=audio 5000 RTP/AVP 112 116 111
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1
a=rtpmap:116 AMR-WB/16000/1
a=fmtp:116 mode-change-capability=2;max-red=220
a=rtpmap:111 telephone-event/16000
a=fmtp:111 0-15
a=sendrecv
a=ptime:20
--------------------------------------
v=0
o=SAMSUNG-IMS-UE 329627059146 0 IN IP4 198.51.100.1
s=SS VOIP
t=0 0
m=audio PORT RTP/AVP 112 116 96 9 8 0 97 98 111
c=IN IP4 203.0.113.1
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1
a=rtpmap:116 AMR-WB/16000
a=fmtp:116 mode-change-capability=2;max-red=220
a=rtpmap:96 opus/48000/2
a=fmtp:96 useinbandfec=1
a=rtpmap:9 G722/8000
a=rtpmap:8 PCMA/8000
a=rtpmap:0 PCMU/8000
a=rtpmap:97 telephone-event/8000
a=fmtp:97 0-15
a=rtpmap:98 telephone-event/48000
a=fmtp:98 0-15
a=rtpmap:111 telephone-event/16000
a=fmtp:111 0-15
a=sendrecv
a=rtcp:PORT
a=ptime:20
SDP

($port_b) = answer('EVS primary offer, transcode to carrier codecs', { }, <<SDP);
v=0
o=- 1321253099 1321253099 IN IP4 198.51.100.3
s=sGW
t=0 0
m=audio 5002 RTP/AVP 96 98
c=IN IP4 198.51.100.3
a=rtpmap:96 opus/48000/2
a=fmtp:96 useinbandfec=1
a=rtpmap:98 telephone-event/48000
a=fmtp:98 0-15
a=sendrecv
a=ptime:20
----------------------------------
v=0
o=- 1321253099 1321253099 IN IP4 198.51.100.3
s=sGW
t=0 0
m=audio PORT RTP/AVP 112 111
c=IN IP4 203.0.113.1
a=rtpmap:112 EVS/16000
a=fmtp:112 evs-mode-switch=1; br=5.9-24.4; bw=nb-swb
a=rtpmap:111 telephone-event/16000
a=fmtp:111 0-15
a=sendrecv
a=rtcp:PORT
a=ptime:20
SDP

# carrier -> phone: Opus (silence frame) becomes a compact AMR-WB IO 12.65 frame
# (32 bytes) without a CMR (upper three bits set)
snd($sock_b, $port_a, rtp(96, 1000, 3000, 0x1234, "\xf8\xff\xfe"));
snd($sock_b, $port_a, rtp(96, 1001, 3960, 0x1234, "\xf8\xff\xfe"));
snd($sock_b, $port_a, rtp(96, 1002, 4920, 0x1234, "\xf8\xff\xfe"));
($ssrc) = rcv($sock_a, $port_b, rtpmre(112, -1, -1, -1, '[\xe0-\xff].{31}'));

# phone -> carrier: an AMR-WB IO frame is decoded and sent on as Opus
snd($sock_a, $port_b, rtp(112, 2000, 4000, 0x5678, "\xe0" . ("\x00" x 31)));
snd($sock_a, $port_b, rtp(112, 2001, 4320, 0x5678, "\xe0" . ("\x00" x 31)));
snd($sock_a, $port_b, rtp(112, 2002, 4640, 0x5678, "\xe0" . ("\x00" x 31)));
rcv($sock_b, $port_a, rtpmre(96, -1, -1, -1, '.+'));



# A carrier offers Opus and G.711. EVS added for the phone side must be offered
# in the AMR-WB IO mode, ahead of nothing else being decodable.

($sock_a, $sock_b) = new_call([qw(198.51.100.5 5004)], [qw(198.51.100.7 5006)]);

($port_a) = offer('carrier offer, EVS added in AMR-WB IO mode',
	{ codec => { transcode => ['EVS', 'AMR-WB'] } }, <<SDP);
v=0
o=- 1321253099 1321253099 IN IP4 198.51.100.5
s=sGW
t=0 0
m=audio 5004 RTP/AVP 107 8
c=IN IP4 198.51.100.5
a=rtpmap:107 opus/48000/2
a=fmtp:107 useinbandfec=1
a=rtpmap:8 PCMA/8000
a=sendrecv
--------------------------------------
v=0
o=- 1321253099 1321253099 IN IP4 198.51.100.5
s=sGW
t=0 0
m=audio PORT RTP/AVP 107 8 96 97
c=IN IP4 203.0.113.1
a=rtpmap:107 opus/48000/2
a=fmtp:107 useinbandfec=1
a=rtpmap:8 PCMA/8000
a=rtpmap:96 EVS/16000
a=fmtp:96 evs-mode-switch=1
a=rtpmap:97 AMR-WB/16000
a=fmtp:97 octet-align=1;mode-change-capability=2
a=sendrecv
a=rtcp:PORT
SDP

($port_b) = answer('carrier offer, EVS added in AMR-WB IO mode', { }, <<SDP);
v=0
o=SAMSUNG-IMS-UE 329627059146 0 IN IP4 198.51.100.7
s=SS VOIP
c=IN IP4 198.51.100.7
t=0 0
m=audio 5006 RTP/AVP 96
a=rtpmap:96 EVS/16000
a=fmtp:96 evs-mode-switch=1
a=sendrecv
----------------------------------
v=0
o=SAMSUNG-IMS-UE 329627059146 0 IN IP4 198.51.100.7
s=SS VOIP
t=0 0
m=audio PORT RTP/AVP 107
c=IN IP4 203.0.113.1
a=rtpmap:107 opus/48000/2
a=fmtp:107 stereo=0; useinbandfec=1
a=sendrecv
a=rtcp:PORT
SDP

snd($sock_b, $port_a, rtp(96, 2000, 4000, 0x5678, "\xe0" . ("\x00" x 31)));
snd($sock_b, $port_a, rtp(96, 2001, 4320, 0x5678, "\xe0" . ("\x00" x 31)));
snd($sock_b, $port_a, rtp(96, 2002, 4640, 0x5678, "\xe0" . ("\x00" x 31)));
rcv($sock_a, $port_b, rtpmre(107, -1, -1, -1, '.+'));



# Nothing is transcoded: EVS must pass with its fmtp exactly as received, in
# both directions, including parameters rtpengine does not know.

new_call;

offer('EVS passthrough keeps the fmtp', { }, <<SDP);
v=0
o=- 1545997027 1 IN IP4 198.51.100.9
s=tester
t=0 0
m=audio 5008 RTP/AVP 112 116
c=IN IP4 198.51.100.9
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1
a=rtpmap:116 AMR-WB/16000/1
a=sendrecv
--------------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.9
s=tester
t=0 0
m=audio PORT RTP/AVP 112 116
c=IN IP4 203.0.113.1
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1
a=rtpmap:116 AMR-WB/16000
a=sendrecv
a=rtcp:PORT
SDP

answer('EVS passthrough keeps the fmtp', { }, <<SDP);
v=0
o=- 1545997027 1 IN IP4 198.51.100.11
s=tester
t=0 0
m=audio 5010 RTP/AVP 112
c=IN IP4 198.51.100.11
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1;max-red=0
a=sendrecv
----------------------------------
v=0
o=- 1545997027 1 IN IP4 198.51.100.11
s=tester
t=0 0
m=audio PORT RTP/AVP 112
c=IN IP4 203.0.113.1
a=rtpmap:112 EVS/16000
a=fmtp:112 br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1;max-red=0
a=sendrecv
a=rtcp:PORT
SDP



done_testing();
