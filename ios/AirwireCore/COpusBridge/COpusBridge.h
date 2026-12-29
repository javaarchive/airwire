#ifndef COPUS_BRIDGE_H
#define COPUS_BRIDGE_H

#include <stdint.h>
#include <opus/opus.h>

#ifdef __cplusplus
extern "C" {
#endif

int airwire_opus_set_bitrate(OpusEncoder *enc, opus_int32 bitrate);
int airwire_opus_set_inband_fec(OpusEncoder *enc, opus_int32 fec);
int airwire_opus_set_vbr(OpusEncoder *enc, opus_int32 vbr);
int airwire_opus_set_packet_loss_perc(OpusEncoder *enc, opus_int32 perc);
int airwire_opus_set_complexity(OpusEncoder *enc, opus_int32 complexity);
int airwire_opus_decoder_set_gain(OpusDecoder *dec, opus_int32 gain_q8_db);

#ifdef __cplusplus
}
#endif

#endif /* COPUS_BRIDGE_H */
