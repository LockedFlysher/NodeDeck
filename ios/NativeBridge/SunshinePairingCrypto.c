#include "SunshinePairingCrypto.h"

#include <stdio.h>
#include <string.h>

#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>

int nd_x509_get_signature(const char *cert_pem, uint8_t *out_sig, size_t max_len) {
    if (!cert_pem || !out_sig) return -1;
    BIO *bio = BIO_new_mem_buf(cert_pem, -1);
    if (!bio) return -2;

    X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
    BIO_free(bio);
    if (!cert) return -3;

    const ASN1_BIT_STRING *sig = NULL;
    const X509_ALGOR *alg = NULL;
    X509_get0_signature(&sig, &alg, cert);
    int len = sig ? ASN1_STRING_length(sig) : -1;
    const unsigned char *sig_data = sig ? ASN1_STRING_get0_data(sig) : NULL;
    if (!sig_data || len <= 0 || (size_t)len > max_len) {
        X509_free(cert);
        return -4;
    }

    memcpy(out_sig, sig_data, (size_t)len);
    X509_free(cert);
    return len;
}

int nd_rsa_sha256_sign_file(const char *key_path, const uint8_t *data, size_t data_len, uint8_t *out_sig, size_t max_len) {
    if (!key_path || !data || !out_sig) return -1;
    FILE *fp = fopen(key_path, "rb");
    if (!fp) return -2;

    EVP_PKEY *pkey = PEM_read_PrivateKey(fp, NULL, NULL, NULL);
    fclose(fp);
    if (!pkey) return -3;

    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    if (!ctx) {
        EVP_PKEY_free(pkey);
        return -4;
    }

    size_t sig_len = max_len;
    int ok = EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, pkey) == 1 &&
             EVP_DigestSignUpdate(ctx, data, data_len) == 1 &&
             EVP_DigestSignFinal(ctx, out_sig, &sig_len) == 1;

    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(pkey);
    return ok ? (int)sig_len : -5;
}

int nd_aes128_ecb_crypt(const uint8_t *key16, const uint8_t *in_data, size_t in_len, uint8_t *out_data, int encrypt) {
    if (!key16 || !in_data || !out_data || in_len == 0 || (in_len % 16) != 0) return -1;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return -2;

    int out_len1 = 0;
    int out_len2 = 0;
    int ok = EVP_CipherInit_ex(ctx, EVP_aes_128_ecb(), NULL, key16, NULL, encrypt ? 1 : 0) == 1 &&
             EVP_CIPHER_CTX_set_padding(ctx, 0) == 1 &&
             EVP_CipherUpdate(ctx, out_data, &out_len1, in_data, (int)in_len) == 1 &&
             EVP_CipherFinal_ex(ctx, out_data + out_len1, &out_len2) == 1;

    EVP_CIPHER_CTX_free(ctx);
    return ok ? (out_len1 + out_len2) : -3;
}

int nd_x509_get_subject_cn(const char *cert_pem, char *out_buf, size_t out_buf_len) {
    if (!cert_pem || !out_buf || out_buf_len == 0) return -1;
    out_buf[0] = '\0';
    BIO *bio = BIO_new_mem_buf(cert_pem, -1);
    if (!bio) return -2;

    X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
    BIO_free(bio);
    if (!cert) return -3;

    const X509_NAME *subj = X509_get_subject_name(cert);
    int idx = subj ? X509_NAME_get_index_by_NID(subj, NID_commonName, -1) : -1;
    int rc = -4;
    if (idx >= 0) {
        const X509_NAME_ENTRY *entry = X509_NAME_get_entry(subj, idx);
        const ASN1_STRING *data = entry ? X509_NAME_ENTRY_get_data(entry) : NULL;
        const unsigned char *bytes = data ? ASN1_STRING_get0_data(data) : NULL;
        int len = data ? ASN1_STRING_length(data) : -1;
        if (bytes && len >= 0) {
            size_t copy_len = (size_t)len;
            if (copy_len >= out_buf_len) copy_len = out_buf_len - 1;
            memcpy(out_buf, bytes, copy_len);
            out_buf[copy_len] = '\0';
            rc = 0;
        }
    }
    X509_free(cert);
    return rc;
}
