#ifndef SUNSHINE_PAIRING_CRYPTO_H
#define SUNSHINE_PAIRING_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Extracts the DER signature bytes from an X.509 PEM certificate (used in Moonlight PIN pairing step 3).
/// Returns number of bytes written to `out_sig`, or negative error code.
int nd_x509_get_signature(const char *cert_pem, uint8_t *out_sig, size_t max_len);

/// Signs `data` using RSA-SHA256 with the PEM private key at `key_path` (used in Moonlight PIN pairing step 4).
/// Returns number of bytes written to `out_sig`, or negative error code.
int nd_rsa_sha256_sign_file(const char *key_path, const uint8_t *data, size_t data_len, uint8_t *out_sig, size_t max_len);

/// AES-128-ECB encrypt/decrypt without padding (data_len must be a multiple of 16).
/// `encrypt != 0` encrypts, `encrypt == 0` decrypts.
/// Returns number of output bytes, or negative error code.
int nd_aes128_ecb_crypt(const uint8_t *key16, const uint8_t *in_data, size_t in_len, uint8_t *out_data, int encrypt);

/// Extracts the Subject CN (or full subject line) from a PEM X.509 certificate.
/// Returns 0 on success, negative on failure.
int nd_x509_get_subject_cn(const char *cert_pem, char *out_buf, size_t out_buf_len);

#ifdef __cplusplus
}
#endif

#endif /* SUNSHINE_PAIRING_CRYPTO_H */
