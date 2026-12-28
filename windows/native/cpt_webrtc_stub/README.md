# `cpt_webrtc_stub` — Phase 2 Native WebRTC C ABI Specification

This directory defines the frozen Phase 2 C ABI header ([`cpt_webrtc_ffi.h`](./cpt_webrtc_ffi.h)) for `cptdive_webrtc.dll`, matching the `IWebRTCPeer` abstraction in `AirCue.Core/Abstractions/`.

> **Directory note:** RFC-v2 §1 referred to `windows/native/cptdive_webrtc/` for the Phase 2 crate; this scaffold reserves `windows/native/cpt_webrtc_stub/` for the ABI-only header and documentation. No native library is built or linked here during Phase 1.

## Phase 1 vs Phase 2

- **Phase 1 (current):** `AirCue.Core` runs realtime sessions over `DuplexOmniWSPeer` (WebSocket + WASAPI PCM16) and registers `NullWebRTCPeer` (`IsAvailable == false`) for `IWebRTCPeer`.
- **Phase 2 (planned):** Implement a thin native library (`cptdive_webrtc.dll`) linking LiveKit's prebuilt Windows `libwebrtc`, performing D3D11 BGRA → NV12 conversion and MediaFoundation H.264 encoding (with OpenH264 software fallback), exposing the exact symbols declared in `cpt_webrtc_ffi.h`.

## Security & ABI Rules

1. **DLL loading:** `NativeDllGuard` must call `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32 | LOAD_LIBRARY_SEARCH_APPLICATION_DIR)`, load `cptdive_webrtc.dll` by absolute path, and verify its Authenticode signature or pinned SHA-256 hash before invoking any export.
2. **Endpoint URL hygiene:** Call `cpt_webrtc_validate_endpoint_url` before opening any SDP exchange. Percent-decoded query parameters containing credential names (`api_key`, `apikey`, `token`, `access_token`, `secret`, `authorization`, `key`) must be rejected.
3. **Bearer token handling:** Pass `auth_token` only via memory in `cpt_webrtc_config_t`; never include tokens in URLs, SDP bodies, callbacks, or logs.
4. **Memory ownership:** Strings returned by `cptdive_webrtc.dll` must be freed exactly once with `cpt_webrtc_free`. Caller-owned buffers passed into `push_*`, `send_data`, or `connect` are borrowed only for the duration of the call unless copied internally.
5. **PCM16 alignment:** `cpt_webrtc_push_audio_pcm16` rejects odd `byte_len` values (`CPT_WEBRTC_ERR_INVALID_ARG`).
6. **Panic / exception boundary:** Implementations must catch all internal exceptions/panics before crossing `extern "C"` and return a `cpt_webrtc_status_t` error code.
7. **Frame submission fence:** `on_frame_submitted` mirrors macOS `ScreenVideoCapturer` `FrameSubmissionFence` semantics using monotonic `pts_ns` timestamps so the caller can correlate rendered actions against encoded video frames.

## Current Status

Header specification only — **not compiled or linked** in Phase 1. Validate header syntax with a C compiler on Windows when implementing Phase 2 `cptdive_webrtc.dll`.
