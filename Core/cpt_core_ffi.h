#ifndef CPT_CORE_FFI_H
#define CPT_CORE_FFI_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CPT_MAX_JSON_BYTES 65536u
#define CPT_PLATFORM_MACOS 1u
#define CPT_PLATFORM_WINDOWS 2u

#if defined(_WIN32)
#  define CPT_CALL __cdecl
/* Non-Windows `clang -D_WIN32` syntax checks require `-DCPT_CORE_STATIC`. */
#  if defined(CPT_CORE_STATIC)
#    define CPT_CORE_API
#  elif defined(CPT_CORE_EXPORTS)
#    define CPT_CORE_API __declspec(dllexport)
#  else
#    define CPT_CORE_API __declspec(dllimport)
#  endif
#else
#  define CPT_CALL
#  define CPT_CORE_API
#endif

/*
 * Pure C ABI contract for cptdive_core.
 *
 * Ownership & NULL contract:
 * - `bytes` must point to `len` readable bytes for the duration of the call.
 * - If `bytes == NULL`, `len == 0`, `len > CPT_MAX_JSON_BYTES`, or an internal
 *   panic / interior NUL occurs, the function returns NULL.
 * - Callers MUST treat a NULL return value from any validation, review, or DSL
 *   parsing function as HardBlock (fail closed).
 * - Every non-NULL returned string belongs to Rust and MUST be freed exactly
 *   once via `cpt_free(value)`. NEVER pass it to CRT `free()`,
 *   `Marshal.FreeHGlobal`, or `Marshal.FreeCoTaskMem`.
 * - `cpt_free(NULL)` is a safe no-op.
 *
 * Platform ID contract:
 * - Only `CPT_PLATFORM_MACOS` (1) and `CPT_PLATFORM_WINDOWS` (2) are valid.
 * - Unknown `platform_id` values NEVER fall back to macOS or Windows:
 *   - `cpt_validate_platform` / `cpt_parse_dsl_platform` return:
 *     {"error":"不支持或无效的平台标识。","invalid":true,"reason_code":"invalid_platform"}
 *   - `cpt_review_platform` returns:
 *     {"decision":"block","reason":"不支持或无效的平台标识，已停止。","risk":"high","hard_block":true,"reason_code":"invalid_platform"}
 *
 * Review JSON shapes:
 * - `cpt_review` (legacy macOS default) emits exact 3-key JSON:
 *   {"decision","reason","risk"}
 * - `cpt_review_platform` emits exact 5-key JSON:
 *   {"decision","reason","risk","hard_block","reason_code"}
 *   with invariant `hard_block == (decision == "block")`.
 *
 * CRITICAL SECURITY CONTRACT:
 * - `cpt_parse_dsl` and `cpt_parse_dsl_platform` DO NOT execute safety review
 *   (including `review_windows`). Callers are contractually forbidden from
 *   executing any parsed `Action` without first passing it through
 *   `cpt_review_platform` (or `cpt_review` for legacy macOS callers).
 */

CPT_CORE_API char *CPT_CALL cpt_validate(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_review(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_parse_dsl(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_validate_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API char *CPT_CALL cpt_review_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API char *CPT_CALL cpt_parse_dsl_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API void CPT_CALL cpt_free(char *value);
CPT_CORE_API double CPT_CALL cpt_map(uint16_t unit, double origin, double span);
/* Returns 1.0 on NULL, len == 0, len > 16 * 1024 * 1024, or internal panic. */
CPT_CORE_API double CPT_CALL cpt_delta(const uint8_t *before, const uint8_t *after, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* CPT_CORE_FFI_H */
