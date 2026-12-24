#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>

/// Generates an RSA-2048 X.509 self-signed client certificate + private key PEM pair
/// compatible with Sunshine / Moonlight mutual TLS 1.2.
int nd_win_generate_client_cert(const char *cert_path, const char *key_path) {
    EVP_PKEY *pkey = EVP_RSA_gen(2048);
    if (!pkey) return -1;

    X509 *x509 = X509_new();
    if (!x509) {
        EVP_PKEY_free(pkey);
        return -2;
    }

    X509_set_version(x509, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(x509), 1);
    X509_gmtime_adj(X509_get_notBefore(x509), -86400L);
    X509_gmtime_adj(X509_get_notAfter(x509), 60L * 60L * 24L * 365L * 20L);
    X509_set_pubkey(x509, pkey);

    X509_NAME *name = X509_NAME_new();
    if (!name) {
        X509_free(x509);
        EVP_PKEY_free(pkey);
        return -2;
    }
    X509_NAME_add_entry_by_txt(
        name, "CN", MBSTRING_ASC,
        (const unsigned char *)"NVIDIA GameStream Client", -1, -1, 0
    );
    X509_set_subject_name(x509, name);
    X509_set_issuer_name(x509, name);
    X509_NAME_free(name);

    if (X509_sign(x509, pkey, EVP_sha256()) == 0) {
        X509_free(x509);
        EVP_PKEY_free(pkey);
        return -3;
    }

    FILE *cert_fp = fopen(cert_path, "wb");
    if (!cert_fp) {
        X509_free(x509);
        EVP_PKEY_free(pkey);
        return -4;
    }
    int ok1 = PEM_write_X509(cert_fp, x509);
    fclose(cert_fp);

    FILE *key_fp = fopen(key_path, "wb");
    if (!key_fp) {
        X509_free(x509);
        EVP_PKEY_free(pkey);
        return -5;
    }
    int ok2 = PEM_write_PrivateKey(key_fp, pkey, NULL, NULL, 0, NULL, NULL);
    fclose(key_fp);

    X509_free(x509);
    EVP_PKEY_free(pkey);
    return (ok1 == 1 && ok2 == 1) ? 0 : -6;
}
