#ifndef EASYTIER_BRIDGE_H
#define EASYTIER_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Starts or reloads the in-process EasyTier mesh instance using a TOML config string.
/// Returns 0 on success; on failure writes a heap-allocated error string into `*err_out` (free via `nd_et_free_string`).
int32_t nd_et_start(const char *toml_cfg, char **err_out);

/// Stops all running EasyTier instances.
int32_t nd_et_stop(void);

/// Collects live EasyTier running info (peers, routes, latencies) as JSON.
/// Caller must free the returned pointer via `nd_et_free_string`.
char *nd_et_collect_info_json(void);

/// Frees strings returned by `nd_et_start` or `nd_et_collect_info_json`.
void nd_et_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* EASYTIER_BRIDGE_H */
