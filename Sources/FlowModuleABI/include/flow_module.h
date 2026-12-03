// Flow module ABI: the C interface a third-party module implements and Flow calls, loaded in process from a
// .flowmodule bundle (docs/architecture/modules.md#外部模組). Pure C11 or C++; Swift imports it as FlowModuleABI.
// Each struct mirrors the FlowModuleAPI type named in its comment and keeps its semantics.
//
// Rules. ABI 0 is a preview: anything may change in any release.
// - Entry: a module exports flow_module_v<major> for each major it supports; Flow calls the newest it knows.
// - Capabilities: features are FLOW_CAP_* strings. Flow lists its own in FlowHost, the module those it uses in
//   FlowModule.uses; both use only the intersection, and Flow refuses components outside it (FLOW_ERROR_INCOMPATIBLE).
//   Capabilities starting with `x-` carry no stability promise.
// - Structs start with `uint32_t size` and gain fields only at the end, each at or after the struct's previous sizeof.
//   The writer sets `size` to the size it knows; a reader reads only fields that end within it and takes the rest as
//   zero. A field or function added later belongs to a capability: read it only when both sides list the capability,
//   then check `size`, since tail padding can hide a small new field from `size` alone. For a struct the callee fills,
//   the caller zeroes it and sets `size`, and the callee writes only fields within it. FlowStr and FlowTime never
//   change and have no `size`.
// - Vtables hold `size`, `ctx` (passed back as the first argument), function pointers, and `destroy` for objects the
//   module makes; an optional function the module does not implement is NULL. `destroy` runs once, on any thread,
//   after every other call returned; the object calls no sink after it returns.
// - Values: fixed-width numbers, FlowStr, FlowTime, CF objects, and external standard numbers: FourCC, ITU-T H.273
//   code points, FFmpeg codec names. Media descriptions and the data plane are structs; nothing is allocated for them.
//   The control plane (property values, plans) is UTF-8 JSON.
// - Ownership: arguments are valid only during the call unless noted. CF objects follow CF rules: Get borrows,
//   Create and Copy return +1. Swift errors and C++ exceptions never cross the boundary.
// - Errors: a function that can fail returns FLOW_OK or a FLOW_ERROR_*, and may describe it with FlowHost.error_set.
//   A `FlowError *` argument is never NULL.
// - Threads: each function keeps the thread and blocking rules of the method it mirrors. A method that is `async`
//   there takes a completion here, called exactly once, on any thread.
#ifndef FLOW_MODULE_H
#define FLOW_MODULE_H

#include <CoreVideo/CVPixelBuffer.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FLOW_MODULE_ABI_MAJOR 0

// MARK: Capabilities (`<domain>.<component>[.<feature>]`)

#define FLOW_CAP_MEDIA_SOURCE "media.source"
#define FLOW_CAP_MEDIA_DEMUXER "media.demuxer"
#define FLOW_CAP_VIDEO_DECODER "video.decoder"
#define FLOW_CAP_AUDIO_DECODER "audio.decoder"
#define FLOW_CAP_SUBTITLES_DECODER "subtitles.decoder"

// MARK: Values

/// UTF-8 text, not NUL-terminated. Empty (`data` may be NULL) also means none where the value is optional.
typedef struct FlowStr {
    const char *data;
    uint64_t length;
} FlowStr;

/// Initializer of a FlowStr from a string literal, e.g. `static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_VIDEO_DECODER)};`.
#define FLOW_STR(literal) {(literal), sizeof(literal) - 1}

/// MediaTime: `value / timescale` seconds. `timescale` 0 means none.
typedef struct FlowTime {
    int64_t value;
    int32_t timescale;
} FlowTime;

// MARK: Errors

#define FLOW_OK 0
/// Not an error: FlowDemuxer.read_packet at the end of the stream.
#define FLOW_END_OF_STREAM 1
#define FLOW_ERROR_FAILED (-1)
/// VideoDecoderError.resetRequired: the decoder recovered but lost its reference frames.
#define FLOW_ERROR_RESET_REQUIRED (-2)
/// RegistrationError.duplicate.
#define FLOW_ERROR_DUPLICATE (-3)
/// RegistrationError.revoked: the module was deactivated.
#define FLOW_ERROR_REVOKED (-4)
/// A capability is missing from Flow or from FlowModule.uses.
#define FLOW_ERROR_INCOMPATIBLE (-5)

/// Why a call failed. Starts zeroed; only FlowHost.error_set writes it. Flow frees the message of an error it passed;
/// the module frees one it passed to Flow with FlowHost.error_clear.
typedef struct FlowError {
    uint32_t size;
    /// A short English phrase for logs and PlayerError.detail.
    FlowStr message;
} FlowError;

// MARK: Host

/// A host-counted reference to a module's object, e.g. FlowPacket.owner.
typedef struct FlowRef FlowRef;

#define FLOW_LOG_DEBUG 0
#define FLOW_LOG_INFO 1
#define FLOW_LOG_DEFAULT 2
#define FLOW_LOG_ERROR 3
#define FLOW_LOG_FAULT 4

/// What Flow gives a module; valid for the life of the process. Every function may be called on any thread.
typedef struct FlowHost {
    uint32_t size;
    void *ctx;
    /// FLOW_CAP_* Flow implements.
    const FlowStr *capabilities;
    uint32_t capability_count;
    /// Writes `message` to Flow's log at a FLOW_LOG_* level, under the module's id.
    void (*log)(void *ctx, int32_t level, FlowStr message);
    /// Copies `message` into `error`, replacing a message set before.
    void (*error_set)(void *ctx, FlowError *error, FlowStr message);
    /// A reference of count 1 to `object`; `release(object)` runs on any thread when the count drops to 0. Call it only
    /// during a call from Flow or while an object Flow holds is alive, never after FlowModule.destroy may have run.
    FlowRef *(*ref_make)(void *ctx, void *object, void (*release)(void *object));
    void (*ref_retain)(void *ctx, FlowRef *ref);
    void (*ref_release)(void *ctx, FlowRef *ref);
    /// Frees the message Flow set in `error` and zeroes it: for an error the module passed to a function of Flow's.
    void (*error_clear)(void *ctx, FlowError *error);
    /// ModuleContext.storage, from the first FlowModule.activate on: the module's own directory, made on the first call,
    /// as a path valid for the life of the process. Fails where Flow keeps no files for modules.
    int32_t (*storage_directory)(void *ctx, FlowStr *path, FlowError *error);
} FlowHost;

// MARK: Media descriptions

#define FLOW_CHROMA_UNKNOWN 0
#define FLOW_CHROMA_MONOCHROME 1
#define FLOW_CHROMA_SUBSAMPLED 2

#define FLOW_COLOR_RANGE_LIMITED 0
#define FLOW_COLOR_RANGE_FULL 1
#define FLOW_CHROMA_LOCATION_UNSPECIFIED 255

/// HDRMetadata: SMPTE ST 2086 mastering display and CTA-861.3 content light level.
typedef struct FlowHDRMetadata {
    uint32_t size;
    /// cd/m²; 0 if unknown.
    int32_t max_cll;
    int32_t max_fall;
    /// Red, green, and blue primaries, then the white point, as CIE 1931 x, y; all 0 if not signaled.
    double display_primaries[8];
    /// cd/m²; both 0 if not signaled.
    double display_luminance_min;
    double display_luminance_max;
} FlowHDRMetadata;

/// VideoFormat: compressed video stream parameters.
typedef struct FlowVideoFormat {
    uint32_t size;
    /// Container's FourCC for the codec (FFmpeg's codec_tag); 0 if none.
    uint32_t codec_tag;
    /// FFmpeg codec name, e.g. `hevc`.
    FlowStr codec;
    /// As the bitstream signals it (H.264 profile_idc, HEVC general_profile_idc, VP9 profile); -1 if unknown.
    int32_t profile;
    int32_t level;
    /// Luma bit depth.
    int32_t bit_depth;
    /// 0 if unknown or monochrome.
    int32_t chroma_bit_depth;
    /// Picture size after cropping, in stored orientation.
    int32_t width;
    int32_t height;
    /// Clockwise degrees (0, 90, 180, 270), applied after `mirrored`.
    int32_t rotation;
    /// Displayed width of one stored pixel ÷ its height; 1:1 for square pixels.
    int32_t pixel_aspect_numerator;
    int32_t pixel_aspect_denominator;
    /// Nominal frames per second; 0/0 if unknown or variable.
    int32_t frame_rate_numerator;
    int32_t frame_rate_denominator;
    /// H.264 max_num_reorder_frames, HEVC sps_max_num_reorder_pics; -1 if unknown.
    int32_t reorder_depth;
    /// FLOW_CHROMA_*; for FLOW_CHROMA_SUBSAMPLED, log2 of luma samples per chroma sample (4:2:0 is 1, 1).
    uint8_t chroma_format;
    uint8_t chroma_log2_horizontal;
    uint8_t chroma_log2_vertical;
    /// H.273 ColourPrimaries, TransferCharacteristics, and MatrixCoefficients; 2 if unspecified.
    uint8_t color_primaries;
    uint8_t color_transfer;
    uint8_t color_matrix;
    /// FLOW_COLOR_RANGE_*.
    uint8_t color_range;
    /// H.273 Chroma420SampleLocType, or FLOW_CHROMA_LOCATION_UNSPECIFIED.
    uint8_t chroma_location;
    /// Horizontal flip of the stored picture: 0 or 1.
    uint8_t mirrored;
    /// Static HDR metadata; NULL if none.
    const FlowHDRMetadata *hdr;
    /// Codec configuration record: avcC, hvcC, av1C; for VP9 the vpcC box payload.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowVideoFormat;

/// AudioFormat: compressed audio stream parameters.
typedef struct FlowAudioFormat {
    uint32_t size;
    uint32_t codec_tag;
    FlowStr codec;
    int32_t sample_rate;
    int32_t channel_count;
    /// Speaker positions, bit n FFmpeg's AVChannel n (bits 0–17 are WAVEFORMATEXTENSIBLE's dwChannelMask), channels in
    /// bit order; 0 if unknown or not in bit order.
    uint64_t channel_mask;
    /// Bytes per coded block (FFmpeg's block_align); 0 if none.
    int32_t block_align;
    /// AudioSpecificConfig, magic cookie.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowAudioFormat;

/// SubtitleFormat.
typedef struct FlowSubtitleFormat {
    uint32_t size;
    uint32_t codec_tag;
    FlowStr codec;
    /// Canvas of bitmap subtitles or the text box of timed text; 0 × 0 if none.
    int32_t width;
    int32_t height;
    /// tx3g sample description, ASS header, VobSub palette.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowSubtitleFormat;

#define FLOW_TRACK_OTHER 0
#define FLOW_TRACK_VIDEO 1
#define FLOW_TRACK_AUDIO 2
#define FLOW_TRACK_SUBTITLE 3

/// Track: one stream of a container.
typedef struct FlowTrack {
    uint32_t size;
    /// Matches FlowPacket.track_index.
    int32_t index;
    /// FLOW_TRACK_*; the format of that kind is set, the others are NULL.
    int32_t kind;
    uint8_t is_default;
    const FlowVideoFormat *video;
    const FlowAudioFormat *audio;
    const FlowSubtitleFormat *subtitle;
    FlowTime duration;
    /// BCP 47 or ISO 639 code from the container.
    FlowStr language;
    FlowStr title;
} FlowTrack;

/// Attachment: a file embedded in the container, e.g. a font for subtitles.
typedef struct FlowAttachment {
    uint32_t size;
    FlowStr name;
    FlowStr mime_type;
    const uint8_t *data;
    uint64_t data_size;
} FlowAttachment;

// MARK: Data plane

/// Packet: a compressed access unit.
typedef struct FlowPacket {
    uint32_t size;
    int32_t track_index;
    FlowTime pts;
    FlowTime dts;
    FlowTime duration;
    const uint8_t *bytes;
    uint64_t byte_count;
    /// Keeps `bytes` alive. A decoder retains it to use `bytes` after `decode` returns, and may release it on any thread.
    FlowRef *owner;
    /// Audio sample frames to drop from the start and end of the decoded output (encoder delay, padding).
    int32_t trim_start;
    int32_t trim_end;
    /// Zeroed bytes readable after `bytes`.
    int32_t padding;
    /// Seek generation, set by Flow; decoders copy it to their frames.
    uint32_t generation;
    uint8_t is_keyframe;
    /// Decode for reference only and drop the output.
    uint8_t is_discardable;
} FlowPacket;

/// VideoFrame: a decoded picture.
typedef struct FlowVideoFrame {
    uint32_t size;
    uint32_t generation;
    /// IOSurface-backed, in the decoder's output layout. Borrowed: Flow retains it.
    CVPixelBufferRef pixel_buffer;
    FlowTime pts;
    FlowTime duration;
    /// As in FlowVideoFormat.
    int32_t rotation;
    int32_t pixel_aspect_numerator;
    int32_t pixel_aspect_denominator;
    uint8_t color_primaries;
    uint8_t color_transfer;
    uint8_t color_matrix;
    uint8_t color_range;
    uint8_t chroma_location;
    uint8_t mirrored;
} FlowVideoFrame;

// MARK: Media sources

/// MediaSource: random-access bytes.
typedef struct FlowMediaSource {
    uint32_t size;
    void *ctx;
    /// Stable; valid until `destroy`.
    FlowStr (*url)(void *ctx);
    uint8_t (*is_seekable)(void *ctx);
    /// Total size; -1 if unknown (live).
    int64_t (*length)(void *ctx);
    /// Demux thread, may block on I/O: reads up to `count` bytes at `offset`. Returns the count, 0 at end of file, or a
    /// FLOW_ERROR_*.
    int64_t (*read)(void *ctx, void *buffer, uint64_t count, int64_t offset, FlowError *error);
    /// Any thread: makes a blocked `read` return soon and every later one fail. Cannot be undone. NULL if reads never
    /// block for long.
    void (*cancel)(void *ctx);
    /// NULL in sources Flow passes to a demuxer.
    void (*destroy)(void *ctx);
} FlowMediaSource;

/// MediaSourceFactory.
typedef struct FlowMediaSourceFactory {
    uint32_t size;
    void *ctx;
    /// Control plane, may block on I/O: opens `url` into `source`. Fail to let the next factory try.
    int32_t (*open)(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error);
    void (*destroy)(void *ctx);
} FlowMediaSourceFactory;

/// MediaOpener, from Flow: for demuxers that open further URLs (playlists, segments).
typedef struct FlowMediaOpener {
    uint32_t size;
    void *ctx;
    /// Control plane, may block on I/O: opens `url` through the registered media sources into `source`, which the
    /// caller destroys.
    int32_t (*open)(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error);
} FlowMediaOpener;

// MARK: Demuxers

#define FLOW_PROBE_UNSUPPORTED 0
/// Matched by file extension only.
#define FLOW_PROBE_FILE_EXTENSION 50
/// Matched by content signature.
#define FLOW_PROBE_CERTAIN 100

#define FLOW_SEEK_KEYFRAME 0
#define FLOW_SEEK_EXACT 1

/// Demuxer: every function but `cancel` and `destroy` runs on the Demux thread.
typedef struct FlowDemuxer {
    uint32_t size;
    void *ctx;
    /// Stable; what a track points to stays valid until `destroy`.
    uint32_t (*track_count)(void *ctx);
    void (*track)(void *ctx, uint32_t index, FlowTrack *track);
    /// Embedded files; stable, valid until `destroy`. NULL if none.
    uint32_t (*attachment_count)(void *ctx);
    void (*attachment)(void *ctx, uint32_t index, FlowAttachment *attachment);
    /// Before the first `read_packet`, and again when the subtitle track changes; packets of other tracks need not be
    /// read. A track enabled later delivers packets from the next `seek` on.
    void (*set_enabled_tracks)(void *ctx, const int32_t *indices, uint32_t count);
    /// The next packet in file order: FLOW_OK, FLOW_END_OF_STREAM, or an error, which ends the playback. The packet's
    /// `owner` reference passes to Flow.
    int32_t (*read_packet)(void *ctx, FlowPacket *packet, FlowError *error);
    /// Repositions so the next packets start at the keyframe at or before `time` for every enabled track; enabled
    /// subtitle tracks also send again the packets still showing there. `mode` is FLOW_SEEK_*; Flow trims to `time`
    /// itself for FLOW_SEEK_EXACT.
    int32_t (*seek)(void *ctx, FlowTime time, int32_t mode, FlowError *error);
    /// Any thread, also during `read_packet` or `seek`: makes them return soon and every later call fail. Flow then
    /// cancels the demuxer's source; the demuxer cancels sources it opened itself. NULL if it blocks only in its source.
    void (*cancel)(void *ctx);
    void (*destroy)(void *ctx);
} FlowDemuxer;

/// DemuxerFactory.
typedef struct FlowDemuxerFactory {
    uint32_t size;
    void *ctx;
    /// Control plane: FLOW_PROBE_* or between; higher wins.
    int32_t (*probe)(void *ctx, const FlowMediaSource *source);
    /// Control plane: `source` and `opener` stay valid until the demuxer is destroyed.
    int32_t (*make)(void *ctx, const FlowMediaSource *source, const FlowMediaOpener *opener, FlowDemuxer *demuxer,
                    FlowError *error);
    void (*destroy)(void *ctx);
} FlowDemuxerFactory;

// MARK: Decoders

/// DecoderSupport; FLOW_SUPPORT_HARDWARE is preferred over FLOW_SUPPORT_SOFTWARE.
#define FLOW_SUPPORT_NONE 0
#define FLOW_SUPPORT_SOFTWARE 1
#define FLOW_SUPPORT_HARDWARE 2

/// VideoPixelFormat: decoded Y'CbCr layouts in IOSurface-backed CVPixelBuffers, named by the CoreVideo pixel format
/// type of the video range. A full-range frame's buffer has CoreVideo's full-range type where one exists (`420f`,
/// `xf20`, `f420`); its range is FlowVideoFrame.color_range. Samples wider than 8 bits are 16-bit little-endian.
/// 8-bit 4:2:0, Y' plane and interleaved CbCr plane (`420v`).
#define FLOW_PIXEL_FORMAT_NV12 0x34323076u
/// 10-bit 4:2:0, bi-planar, in the high bits (`x420`).
#define FLOW_PIXEL_FORMAT_P010 0x78343230u
/// 8-bit 4:2:2, bi-planar (`422v`).
#define FLOW_PIXEL_FORMAT_NV16 0x34323276u
/// 10-bit 4:2:2, bi-planar, in the high bits (`x422`).
#define FLOW_PIXEL_FORMAT_P210 0x78343232u
/// 8-bit 4:4:4, bi-planar (`444v`).
#define FLOW_PIXEL_FORMAT_NV24 0x34343476u
/// 10-bit 4:4:4, bi-planar, in the high bits (`x444`).
#define FLOW_PIXEL_FORMAT_P410 0x78343434u
/// 8-bit luma only; chroma is neutral (`L008`).
#define FLOW_PIXEL_FORMAT_GRAY 0x4C303038u
/// 10-bit luma only, in the high bits (`L010`).
#define FLOW_PIXEL_FORMAT_GRAY10 0x4C303130u
/// 8-bit 4:2:0, Y', Cb, and Cr planes, FFmpeg's yuv420p (`y420`).
#define FLOW_PIXEL_FORMAT_YUV420P 0x79343230u
/// 8-bit 4:2:2, three planes, FFmpeg's yuv422p (Flow's `Fy22`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV422P 0x46793232u
/// 8-bit 4:4:4, three planes, FFmpeg's yuv444p (Flow's `Fy44`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV444P 0x46793434u
/// 10-bit 4:2:0, three planes, in the low bits, FFmpeg's yuv420p10le (Flow's `Fx20`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV420P10 0x46783230u
/// 10-bit 4:2:2, three planes, in the low bits, FFmpeg's yuv422p10le (Flow's `Fx22`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV422P10 0x46783232u
/// 10-bit 4:4:4, three planes, in the low bits, FFmpeg's yuv444p10le (Flow's `Fx44`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV444P10 0x46783434u

/// VideoDecoderLimits.maxOutputDelay.
#define FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY 24

/// FrameSink, from Flow; never blocks. Valid until the decoder is destroyed.
typedef struct FlowFrameSink {
    uint32_t size;
    void *ctx;
    /// Video decode thread or the decoder's callback, one at a time, in increasing PTS order.
    void (*push)(void *ctx, const FlowVideoFrame *frame);
    /// Decoder's callback, after `frames_in_flight` dropped without a `push` in the same callback, so Flow can resume
    /// decoding. Extra calls are harmless.
    void (*frames_in_flight_did_decrease)(void *ctx);
} FlowFrameSink;

/// VideoDecoder: every function but `destroy` runs on the Video decode thread. Frames are IOSurface-backed in
/// `output_format`, with their color filled in and not converted, in increasing PTS order, with the packet's
/// generation; a discardable packet yields no frame.
typedef struct FlowVideoDecoder {
    uint32_t size;
    void *ctx;
    /// Stable: the FLOW_PIXEL_FORMAT_* of every frame, one of FlowVideoDecoderConfiguration.accepting.
    uint32_t (*output_format)(void *ctx);
    /// Stable: 0 if the decoder converts its native layout to `output_format`.
    uint8_t (*output_is_native)(void *ctx);
    /// Packets accepted without a frame, drop, or error back yet; 0 after `drain` and `flush`. Cheap (an atomic load).
    /// NULL for decoders that push every frame before `decode` returns.
    int32_t (*frames_in_flight)(void *ctx);
    /// Stable: most frames kept after a call returns besides those in flight; at most
    /// FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY.
    int32_t (*output_delay)(void *ctx);
    /// May return before the frame is out. Fail only when decoding cannot go on (skip corrupt packets).
    int32_t (*decode)(void *ctx, const FlowPacket *packet, FlowError *error);
    /// At end of stream: pushes every pending frame before returning.
    int32_t (*drain)(void *ctx, FlowError *error);
    /// Drops pending frames and state, keeps resources; no frame may be pushed after it returns.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowVideoDecoder;

/// What VideoDecoderFactory.make takes.
typedef struct FlowVideoDecoderConfiguration {
    uint32_t size;
    const FlowVideoFormat *format;
    /// FLOW_PIXEL_FORMAT_* the display samples; the decoder outputs its preferred one of them.
    const uint32_t *accepting;
    uint32_t accepting_count;
    /// Most pushed frames Flow holds at once; a decoder with a bounded pool needs them plus its own references.
    int32_t held_frames;
    /// 1 for frames nobody waits on in real time (thumbnails): decode at a lower priority where possible.
    uint8_t background;
} FlowVideoDecoderConfiguration;

/// VideoDecoderFactory.
typedef struct FlowVideoDecoderFactory {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*. For FLOW_SUPPORT_NONE, also when none of the layouts it can output is in `accepting`, a reason
    /// in `reason`, e.g. "12-bit is not supported".
    int32_t (*support)(void *ctx, const FlowVideoFormat *format, const uint32_t *accepting, uint32_t accepting_count,
                       FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowVideoDecoderConfiguration *configuration, const FlowFrameSink *sink,
                    FlowVideoDecoder *decoder, FlowError *error);
    void (*destroy)(void *ctx);
} FlowVideoDecoderFactory;

/// PCMFormat: interleaved native-endian Float32 samples.
typedef struct FlowPCMFormat {
    uint32_t size;
    int32_t sample_rate;
    int32_t channel_count;
    /// For passthrough, the FFmpeg codec name of the IEC 61937 bursts the samples carry; empty for decoded audio.
    FlowStr passthrough;
} FlowPCMFormat;

/// PCMSink, from Flow: the PCM ring. Valid until the decoder is destroyed.
typedef struct FlowPCMSink {
    uint32_t size;
    void *ctx;
    /// Audio decode thread, only inside `decode` or `drain`: `sample_count` floats (frames × `channel_count`),
    /// interleaved in the output format; `pts` is the first frame's media time, or none to continue right after the
    /// previous write.
    void (*write)(void *ctx, const float *samples, uint64_t sample_count, FlowTime pts);
} FlowPCMSink;

/// AudioDecoder: every function but `destroy` runs on the Audio decode thread. Applies the packet's trim and
/// discardable flag to the output.
typedef struct FlowAudioDecoder {
    uint32_t size;
    void *ctx;
    /// Writes the PCM to the sink before returning. Fail only when decoding cannot go on.
    int32_t (*decode)(void *ctx, const FlowPacket *packet, FlowError *error);
    /// At end of stream: writes buffered samples (decoder delay, resampler tail).
    int32_t (*drain)(void *ctx, FlowError *error);
    /// Drops buffered samples and state; keeps resources.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowAudioDecoder;

/// What AudioDecoderFactory.make takes.
typedef struct FlowAudioDecoderConfiguration {
    uint32_t size;
    const FlowAudioFormat *format;
    /// Decoded audio is resampled to it; with `passthrough` set, the packets are written as IEC 61937 bursts in it.
    const FlowPCMFormat *output;
} FlowAudioDecoderConfiguration;

/// AudioDecoderFactory.
typedef struct FlowAudioDecoderFactory {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*, with a reason for FLOW_SUPPORT_NONE.
    int32_t (*support)(void *ctx, const FlowAudioFormat *format, FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowAudioDecoderConfiguration *configuration, const FlowPCMSink *sink,
                    FlowAudioDecoder *decoder, FlowError *error);
    /// Control plane: 1 with the format of `format`'s IEC 61937 bursts in `output` if `make` packs them for
    /// passthrough, else 0. `output->passthrough` stays valid until `destroy`. NULL if never.
    uint8_t (*passthrough_format)(void *ctx, const FlowAudioFormat *format, FlowPCMFormat *output);
    void (*destroy)(void *ctx);
} FlowAudioDecoderFactory;

/// SubtitleKind.
#define FLOW_SUBTITLE_ASS 0
#define FLOW_SUBTITLE_BITMAP 1

/// ASSEvent.
typedef struct FlowASSEvent {
    uint32_t size;
    FlowTime pts;
    /// None: until the next event.
    FlowTime duration;
    /// Matroska event line `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`.
    FlowStr line;
} FlowASSEvent;

/// BitmapRect: premultiplied BGRA rows of `stride` bytes.
typedef struct FlowBitmapRect {
    uint32_t size;
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
    int32_t stride;
    const uint8_t *pixels;
} FlowBitmapRect;

/// BitmapEvent.
typedef struct FlowBitmapEvent {
    uint32_t size;
    FlowTime pts;
    /// None: until the next event (always for PGS).
    FlowTime duration;
    /// Coordinate space of the rects.
    int32_t canvas_width;
    int32_t canvas_height;
    /// None clears the screen.
    const FlowBitmapRect *const *rects;
    uint32_t rect_count;
} FlowBitmapEvent;

/// Where SubtitleDecoder.decode appends events, from Flow; Flow copies them.
typedef struct FlowSubtitleEventSink {
    uint32_t size;
    void *ctx;
    void (*add_ass)(void *ctx, const FlowASSEvent *event);
    void (*add_bitmap)(void *ctx, const FlowBitmapEvent *event);
} FlowSubtitleEventSink;

/// SubtitleDecoder: every function but `destroy` runs on the Subtitle thread.
typedef struct FlowSubtitleDecoder {
    uint32_t size;
    void *ctx;
    /// Stable: FLOW_SUBTITLE_*, which picks the renderer.
    int32_t (*kind)(void *ctx);
    /// Styles and script info of a text track, valid until `destroy`; empty for bitmap subtitles.
    FlowStr (*ass_header)(void *ctx);
    /// Adds the packet's events, possibly none. Fail only when decoding cannot go on; Flow then turns the track off.
    int32_t (*decode)(void *ctx, const FlowPacket *packet, const FlowSubtitleEventSink *events, FlowError *error);
    /// Drops pending state (seek); keeps resources.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowSubtitleDecoder;

/// SubtitleDecoderFactory.
typedef struct FlowSubtitleDecoderFactory {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*, with a reason for FLOW_SUPPORT_NONE.
    int32_t (*support)(void *ctx, const FlowSubtitleFormat *format, FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowSubtitleFormat *format, FlowSubtitleDecoder *decoder, FlowError *error);
    void (*destroy)(void *ctx);
} FlowSubtitleDecoderFactory;

// MARK: Module

/// Identifies a component.
typedef struct FlowComponentInfo {
    uint32_t size;
    /// Stable id, e.g. `com.example.av1.decoder`.
    FlowStr id;
    /// Media sources: the lowercased URL schemes they open, e.g. `smb`.
    const FlowStr *schemes;
    uint32_t scheme_count;
} FlowComponentInfo;

/// ComponentRegistry, from Flow. Main thread, from `activate` until `deactivate`; afterwards FLOW_ERROR_REVOKED. Flow
/// copies `info` and the factory, and calls the factory's `destroy` when it no longer uses it, on any thread, after
/// every other call returned and every object it made was destroyed. On an error the module keeps the factory.
typedef struct FlowComponentRegistry {
    uint32_t size;
    void *ctx;
    int32_t (*register_media_source)(void *ctx, const FlowComponentInfo *info, const FlowMediaSourceFactory *factory,
                                     FlowError *error);
    int32_t (*register_demuxer)(void *ctx, const FlowComponentInfo *info, const FlowDemuxerFactory *factory,
                                FlowError *error);
    int32_t (*register_video_decoder)(void *ctx, const FlowComponentInfo *info, const FlowVideoDecoderFactory *factory,
                                      FlowError *error);
    int32_t (*register_audio_decoder)(void *ctx, const FlowComponentInfo *info, const FlowAudioDecoderFactory *factory,
                                      FlowError *error);
    int32_t (*register_subtitle_decoder)(void *ctx, const FlowComponentInfo *info,
                                         const FlowSubtitleDecoderFactory *factory, FlowError *error);
} FlowComponentRegistry;

/// FlowModule, filled by the entry point.
typedef struct FlowModule {
    uint32_t size;
    void *ctx;
    /// FLOW_CAP_* the module uses; valid while the module is loaded.
    const FlowStr *uses;
    uint32_t use_count;
    /// Main thread: registers everything through `registry`. Called again after `deactivate` when re-enabled.
    int32_t (*activate)(void *ctx, const FlowComponentRegistry *registry, FlowError *error);
    /// Main thread: releases module-level state; Flow revokes the registrations. NULL if there is none.
    void (*deactivate)(void *ctx);
    /// Once the module is retired (uninstalled or upgraded) while Flow runs, never at quit: after `deactivate` if it was
    /// active, and after every factory it registered, object those made, and FlowRef from `ref_make` was destroyed; on
    /// any thread. The module stays loaded but is not activated again in this process. CF objects it gave Flow, such as
    /// pixel buffers from its pool, may outlive this call, so their release must not depend on what it frees. NULL if
    /// there is nothing to free.
    void (*destroy)(void *ctx);
} FlowModule;

/// The entry point of ABI major 0: a module defines it with this signature and default visibility.
typedef int32_t (*FlowModuleEntry)(const FlowHost *host, FlowModule *module, FlowError *error);

// Swift modules define the entry with @_cdecl; a declaration seen by Swift would clash with it.
#ifndef __swift__
/// Main thread, once per process: fills `module`. Returns FLOW_ERROR_INCOMPATIBLE if `host` lacks a capability the
/// module needs.
__attribute__((visibility("default"))) int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error);
#endif

#ifdef __cplusplus
}
#endif

#endif
