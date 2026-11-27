#include "codeclib.h"
#include "str.h"
#include "fix_frame_channel_layout.compat"
#include "main.h"
#include <string.h>
#include <stdio.h>
#include <math.h>

// EVS without the 3GPP EVS codec library: the AMR-WB codecs of libavcodec must
// be able to carry a call in the EVS AMR-WB IO mode, because that is the only
// way an EVS phone can be transcoded without the licensed codec. This test runs
// WITHOUT the .so and checks the media path, not the SDP.

struct rtpengine_config rtpe_config;
struct rtpengine_config initial_rtpe_config;

#define CHECK(cond, msg) do { \
		if (!(cond)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, msg); exit(1); } \
	} while (0)

static const format_t fmt = { .clockrate = 16000, .channels = 1, .format = AV_SAMPLE_FMT_S16 };

// collects what the encoder and the decoder produce
struct state {
	decoder_t *dec;
	unsigned char last[256];
	size_t last_len;
	unsigned int packets;
	unsigned long samples;
	double energy;
	int cmr_event; // mode requested with CE_EVS_SEND_CMR, or -1
};

static int frame_cb(decoder_t *dec, AVFrame *frame, void *u1, void *u2) {
	struct state *st = u1;
	int16_t *s = (void *) frame->data[0];
	for (int i = 0; i < frame->nb_samples; i++)
		st->energy += abs(s[i]);
	st->samples += frame->nb_samples;
	av_frame_free(&frame);
	return 0;
}

static int enc_cb(encoder_t *e, void *u1, void *u2) {
	struct state *st = u1;
	char payload[256];
	str inout = STR_LEN(payload, sizeof(payload));
	int64_t pts, dur;
	bool mark;
	if (e->def->packetizer->fn(e->avpkt, &inout, sizeof(payload), e, &pts, &dur, &mark))
		return 0;
	CHECK(dur == 320, "an EVS AMR-WB IO packet must carry 20 ms at 16 kHz");
	memcpy(st->last, inout.s, inout.len);
	st->last_len = inout.len;
	st->packets++;
	if (st->dec)
		CHECK(decoder_input_data(st->dec, &inout, pts, false, frame_cb, st, NULL) == 0,
				"decoder rejected a packet of our own encoder");
	return 0;
}

static int event_cb(enum codec_event event, void *ptr, void *data) {
	struct state *st = data;
	if (event == CE_EVS_SEND_CMR)
		st->cmr_event = GPOINTER_TO_UINT(ptr);
	return 0;
}

static void encode_tone(encoder_t *e, struct state *st, int frames) {
	static int64_t pts;
	static double phase;
	AVFrame *frame = av_frame_alloc();
	frame->nb_samples = 320;
	frame->format = fmt.format;
	frame->sample_rate = fmt.clockrate;
	DEF_CH_LAYOUT(&frame->CH_LAYOUT, 1);
	CHECK(av_frame_get_buffer(frame, 0) >= 0, "frame buffer");
	for (int f = 0; f < frames; f++) {
		int16_t *s = (void *) frame->data[0];
		for (int i = 0; i < 320; i++, phase += 2 * M_PI * 1000 / 16000)
			s[i] = 8000 * sin(phase);
		frame->pts = pts;
		pts += 320;
		CHECK(encoder_input_data(e, frame, enc_cb, st, NULL) == 0, "encoder failed");
	}
	av_frame_free(&frame);
}

int main(void) {
	rtpe_common_config_ptr = &rtpe_config.common;
	codeclib_init(0); // no EVS .so

	str name = STR("EVS");
	codec_def_t *def = codec_find(&name, MT_AUDIO);
	CHECK(def, "EVS codec definition missing");
	if (!def->evs_io) {
		printf("no AMR-WB encoder and decoder in libavcodec - skipping test\n");
		return 0;
	}

	// An EVS payload type that rtpengine adds to an offer must announce the
	// AMR-WB IO mode: nothing else can be decoded without the codec library.
	CHECK(def->support_encoding && def->support_decoding, "EVS must be usable for transcoding");
	CHECK(!strcmp(def->default_fmtp, "evs-mode-switch=1"), "default fmtp must select AMR-WB IO");

	// The fmtp is the one of a phone that offered the primary mode only: the
	// media must be AMR-WB IO regardless of it.
	str fmtp = STR("br=5.9-24.4;bw=nb-swb;ch-aw-recv=-1");
	struct state st = { .cmr_event = -1 };

	st.dec = decoder_new_fmtp(def, &fmt, 0, &fmt, NULL, &fmtp, NULL);
	CHECK(st.dec, "decoder");
	st.dec->event_func = event_cb;
	st.dec->event_data = &st;

	encoder_t *e = encoder_new();
	format_t actual;
	CHECK(encoder_config_fmtp(e, def, def->default_bitrate, 20, &fmt, &fmt, &actual, NULL, &fmtp, NULL) == 0,
			"encoder");
	CHECK(actual.clockrate == 16000, "the AMR-WB IO mode runs at 16 kHz");

	// 1. speech survives encoder -> EVS AMR-WB IO payload -> decoder
	encode_tone(e, &st, 20);
	CHECK(st.packets >= 18, "encoder produced too few packets");
	// 12.65 kbit/s compact: 3 bits CMR + 253 speech bits
	CHECK(st.last_len == 32, "expected a compact AMR-WB IO 12.65 frame of 32 bytes");
	CHECK((st.last[0] >> 5) == 7, "no CMR must be sent while the peer behaves");
	CHECK(st.samples >= 320 * 15, "decoder produced too few samples");
	CHECK(st.energy / st.samples > 500, "decoded audio is silent: the tone was lost");

	// 2. a CMR of the phone for an AMR-WB IO mode is followed (6.60: 3 + 132 bits)
	e->callback.evs.cmr_in = 0x90;
	e->callback.evs.cmr_in_ts = 1;
	encode_tone(e, &st, 3);
	CHECK(st.last_len == 17, "encoder did not follow the CMR for AMR-WB IO 6.60");
	// a CMR for a primary mode (WB 13.2) cannot be followed and changes nothing
	e->callback.evs.cmr_in = 0xa4;
	e->callback.evs.cmr_in_ts = 2;
	encode_tone(e, &st, 3);
	CHECK(st.last_len == 17, "a CMR for an EVS primary mode must be ignored");

	// 3. a primary mode frame (13.2 kbit/s compact, 33 bytes) is never decoded:
	// it is dropped and the phone is asked for the AMR-WB IO mode
	unsigned char primary[33] = { 0 };
	unsigned long before = st.samples;
	CHECK(decoder_input_data(st.dec, &STR_LEN((char *) primary, sizeof(primary)), 100000, false,
				frame_cb, &st, NULL) == 0, "primary frame must be dropped, not fail");
	CHECK(st.samples == before, "a primary mode frame produced audio");
	CHECK(st.cmr_event == 2, "no CMR for AMR-WB IO 12.65 was requested");
	e->callback.evs.cmr_out = st.cmr_event;
	e->callback.evs.cmr_out_ts = 1;
	encode_tone(e, &st, 1);
	CHECK((st.last[0] >> 5) == 2, "the CMR for AMR-WB IO 12.65 was not sent");

	// 4. SID (header-full with CMR byte) is accepted
	unsigned char sid_amr[7] = { 0xf0, (9 << 3) | (1 << 2) };
	char sid_evs[16];
	int sid_len = codec_amr_wb_to_evs_io(&STR_LEN((char *) sid_amr, sizeof(sid_amr)), sid_evs,
			sizeof(sid_evs), true, false);
	CHECK(sid_len == 7, "SID must be sent header-full with a CMR byte");
	CHECK(decoder_input_data(st.dec, &STR_LEN(sid_evs, sid_len), 200000, false,
				frame_cb, &st, NULL) == 0, "SID frame rejected");

	encoder_free(e);
	decoder_close(st.dec);

	printf("all EVS AMR-WB IO tests passed\n");
	return 0;
}
