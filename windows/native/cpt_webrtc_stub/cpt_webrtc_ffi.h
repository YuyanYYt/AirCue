#ifndef CPT_WEBRTC_FFI_H
#define CPT_WEBRTC_FFI_H

/*
 * AirCue Windows Phase 2 WebRTC C ABI specification (cptdive_webrtc.dll).
 * Mirrors the IWebRTCPeer contract in AirCue.Core/Abstractions/ and RFC-v2.
 *
 * Phase 1 ships DuplexOmniWSPeer + NullWebRTCPeer; this header is a stub ABI
 * contract only and is NOT compiled or linked during Phase 1.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CPT_WEBRTC_ABI_VERSION      1u
#define CPT_WEBRTC_MAX_URL_BYTES    4096u
#define CPT_WEBRTC_MAX_SDP_BYTES    65536u
#define CPT_WEBRTC_MAX_DATA_BYTES   65536u
#define CPT_WEBRTC_MAX_AUDIO_BYTES  (256u * 1024u)
#define CPT_WEBRTC_MAX_FRAME_BYTES  (16u * 1024u * 1024u)

#if defined(_WIN32)
#  define CPT_WEBRTC_CALL __cdecl
#  if defined(CPT_WEBRTC_STATIC)
#    define CPT_WEBRTC_API
#  elif defined(CPT_WEBRTC_EXPORTS)
#    define CPT_WEBRTC_API __declspec(dllexport)
#  else
#    define CPT_WEBRTC_API __declspec(dllimport)
#  endif
#else
#  define CPT_WEBRTC_CALL
#  define CPT_WEBRTC_API
#endif

typedef struct cpt_webrtc_peer cpt_webrtc_peer_t;

typedef enum cpt_webrtc_status {
    CPT_WEBRTC_OK                       = 0,
    CPT_WEBRTC_ERR_UNAVAILABLE          = 1,
    CPT_WEBRTC_ERR_INVALID_ARG          = 2,
    CPT_WEBRTC_ERR_INVALID_STATE        = 3,
    CPT_WEBRTC_ERR_URL_SECRET_REJECTED  = 4,
    CPT_WEBRTC_ERR_AUTH                 = 5,
    CPT_WEBRTC_ERR_NETWORK              = 6,
    CPT_WEBRTC_ERR_MEDIA                = 7,
    CPT_WEBRTC_ERR_BUFFER_TOO_SMALL     = 8,
    CPT_WEBRTC_ERR_INTERNAL             = 9
} cpt_webrtc_status_t;

typedef enum cpt_webrtc_connection_state {
    CPT_WEBRTC_STATE_IDLE          = 0,
    CPT_WEBRTC_STATE_CONNECTING    = 1,
    CPT_WEBRTC_STATE_CONNECTED     = 2,
    CPT_WEBRTC_STATE_RECONNECTING  = 3,
    CPT_WEBRTC_STATE_DISCONNECTED  = 4,
    CPT_WEBRTC_STATE_FAILED        = 5
} cpt_webrtc_connection_state_t;

typedef enum cpt_webrtc_pixel_format {
    CPT_WEBRTC_PIXEL_BGRA32 = 1,
    CPT_WEBRTC_PIXEL_NV12   = 2
} cpt_webrtc_pixel_format_t;

typedef struct cpt_webrtc_callbacks {
    /* Opaque caller context echoed verbatim on every callback. */
    void *user_data;

    /* Fired when peer connection lifecycle state changes. */
    void (CPT_WEBRTC_CALL *on_state_changed)(
        void *user_data,
        uint32_t state,
        const char *detail_utf8
    );

    /* Fired when a UTF-8 data channel payload (e.g., JSON event) arrives. */
    void (CPT_WEBRTC_CALL *on_data_message)(
        void *user_data,
        const uint8_t *bytes,
        size_t len
    );

    /* Fired when remote PCM16 audio is decoded (byte_len is always even). */
    void (CPT_WEBRTC_CALL *on_remote_audio_pcm16)(
        void *user_data,
        const uint8_t *pcm16_bytes,
        size_t byte_len,
        uint32_t sample_rate_hz,
        uint32_t channels
    );

    /* Fired when outbound screen video transmission flips active/inactive. */
    void (CPT_WEBRTC_CALL *on_video_transmission_changed)(
        void *user_data,
        bool active
    );

    /* Fired after a video frame with timestamp pts_ns has been submitted to the encoder. */
    void (CPT_WEBRTC_CALL *on_frame_submitted)(
        void *user_data,
        int64_t pts_ns
    );

    /* Fired on recoverable or fatal protocol/media errors (redacted UTF-8 message). */
    void (CPT_WEBRTC_CALL *on_error)(
        void *user_data,
        int32_t status_code,
        const char *message_utf8
    );
} cpt_webrtc_callbacks_t;

typedef struct cpt_webrtc_config {
    /* Must equal CPT_WEBRTC_ABI_VERSION. */
    uint32_t abi_version;

    /* HTTPS SDP exchange endpoint (must pass cpt_webrtc_validate_endpoint_url). */
    const char *sdp_endpoint_url_utf8;
    size_t sdp_endpoint_url_len;

    /* Optional bearer token kept in memory only; pass NULL/0 for loopback local endpoints. */
    const char *auth_token_utf8;
    size_t auth_token_len;

    /* Optional target video parameters (e.g., fps=6, max_long_edge=1280). */
    uint32_t target_fps;
    uint32_t max_long_edge_px;

    /* Preferred audio format for outbound/inbound PCM16 (e.g., 16000 or 24000 Hz, 1 ch). */
    uint32_t audio_sample_rate_hz;
    uint32_t audio_channels;
} cpt_webrtc_config_t;

/* Returns CPT_WEBRTC_ABI_VERSION. */
CPT_WEBRTC_API uint32_t CPT_WEBRTC_CALL cpt_webrtc_abi_version(void);

/* Returns true if native WebRTC runtime and codecs are available on this host. */
CPT_WEBRTC_API bool CPT_WEBRTC_CALL cpt_webrtc_is_available(void);

/*
 * Validates an endpoint URL before SDP exchange.
 * Rejects non-HTTPS non-loopback URLs and URL-decoded query parameters carrying secrets
 * (api_key, apikey, token, access_token, secret, authorization, key).
 * Returns CPT_WEBRTC_OK when allowed, or CPT_WEBRTC_ERR_URL_SECRET_REJECTED / INVALID_ARG.
 */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_validate_endpoint_url(
    const char *url_utf8,
    size_t url_len
);

/*
 * Allocates a peer instance without connecting.
 * On success, *out_peer is non-NULL and must be released once via cpt_webrtc_peer_destroy.
 * Callbacks struct is copied; user_data must remain valid until destroy returns.
 */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_peer_create(
    const cpt_webrtc_config_t *config,
    const cpt_webrtc_callbacks_t *callbacks,
    cpt_webrtc_peer_t **out_peer
);

/* Initiates SDP offer/answer negotiation and media setup asynchronously. */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_peer_connect(cpt_webrtc_peer_t *peer);

/* Gracefully stops tracks and closes the peer connection. */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_peer_disconnect(cpt_webrtc_peer_t *peer);

/*
 * Destroys the peer instance and joins internal worker threads before returning.
 * Safe to pass NULL.
 */
CPT_WEBRTC_API void CPT_WEBRTC_CALL cpt_webrtc_peer_destroy(cpt_webrtc_peer_t *peer);

/* Pauses or resumes outbound video frame encoding without tearing down audio/data. */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_set_video_paused(
    cpt_webrtc_peer_t *peer,
    bool paused
);

/*
 * Pushes a single BGRA32 or NV12 video frame (copied or handed off synchronously).
 * Monotonic pts_ns feeds the FrameSubmissionFence callback.
 */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_push_video_frame(
    cpt_webrtc_peer_t *peer,
    uint32_t pixel_format,
    const uint8_t *bytes,
    size_t byte_len,
    uint32_t width,
    uint32_t height,
    uint32_t stride_bytes,
    int64_t pts_ns
);

/*
 * Pushes outbound little-endian PCM16 audio samples.
 * byte_len MUST be even, > 0, and <= CPT_WEBRTC_MAX_AUDIO_BYTES.
 */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_push_audio_pcm16(
    cpt_webrtc_peer_t *peer,
    const uint8_t *pcm16_bytes,
    size_t byte_len,
    uint32_t sample_rate_hz,
    uint32_t channels
);

/* Sends a UTF-8 message (e.g., JSON command/event) over the realtime data channel. */
CPT_WEBRTC_API int32_t CPT_WEBRTC_CALL cpt_webrtc_send_data(
    cpt_webrtc_peer_t *peer,
    const uint8_t *bytes,
    size_t len
);

/*
 * Returns a redacted heap-allocated UTF-8 diagnostic for the peer's last error, or NULL.
 * Caller owns the returned string and must free it exactly once with cpt_webrtc_free.
 */
CPT_WEBRTC_API char *CPT_WEBRTC_CALL cpt_webrtc_last_error(const cpt_webrtc_peer_t *peer);

/* Frees a string returned by this library exactly once. Safe to pass NULL. */
CPT_WEBRTC_API void CPT_WEBRTC_CALL cpt_webrtc_free(char *value);

#ifdef __cplusplus
}
#endif

#endif /* CPT_WEBRTC_FFI_H */
