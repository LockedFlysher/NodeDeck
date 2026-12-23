#ifndef NODEDECK_MOBILE_FFI_H
#define NODEDECK_MOBILE_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Starts (or returns the already-running) embedded NodeDeck local HTTP/SSE engine.
 *
 * Idempotent: calling this function when the engine is already running returns
 * the existing bound 127.0.0.1 port and UI auth token without spawning another server.
 *
 * @param state_dir     UTF-8 path to writable app state directory (created if missing).
 * @param out_port      Output pointer receiving bound 127.0.0.1 TCP port.
 * @param out_token     Output buffer receiving NUL-terminated X-NodeDeck-UI-Token string.
 * @param out_token_cap Capacity of out_token buffer in bytes (recommended >= 128).
 * @return 0 on success, negative error code on failure:
 *         -1 = invalid null pointer or zero capacity
 *         -2 = invalid UTF-8 or empty state_dir
 *         -3 = Tokio runtime creation failed
 *         -4 = AppState initialization failed
 *         -5 = HTTP API server bind failed
 *         -7 = out_token buffer too small
 *         -99 = unexpected panic caught across FFI boundary
 */
int32_t nodedeck_mobile_engine_start(
    const char* state_dir,
    uint16_t* out_port,
    char* out_token,
    size_t out_token_cap
);

/**
 * Stops the embedded NodeDeck engine cleanly (idempotent; safe to call when not running).
 */
void nodedeck_mobile_engine_stop(void);

#ifdef __cplusplus
}
#endif

#endif /* NODEDECK_MOBILE_FFI_H */
