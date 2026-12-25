// SPDX-License-Identifier: GPL-3.0-or-later
// Host fixtures only. Supply the system providers for Apple framework calls.
#define OPENSSL_SUPPRESS_DEPRECATED
#include <openssl/sha.h>
#include <zlib.h>
#include <fnmatch.h>
#ifndef FNM_CASEFOLD
#define FNM_CASEFOLD 16
#endif
#define COMPRESSION_ZLIB 1
static inline long compression_decode_buffer(unsigned char *out, long cap, const unsigned char *data,
                                             long count, void *scratch, int type) {
    z_stream s = {0};
    if (inflateInit2(&s, -MAX_WBITS) != Z_OK) return 0;
    s.next_in = (unsigned char *)data;
    s.avail_in = count;
    s.next_out = out;
    s.avail_out = cap;
    int result = inflate(&s, Z_FINISH);
    inflateEnd(&s);
    return result == Z_STREAM_END ? s.total_out : 0;
}
#include <openssl/evp.h>
static inline int store_open(const unsigned char *key, int k, const unsigned char *nonce, int n,
                             const unsigned char *tag, int t, const unsigned char *data, int size,
                             unsigned char *out) {
    const EVP_CIPHER *cipher = k == 16 ? EVP_aes_128_gcm() : k == 24 ? EVP_aes_192_gcm() :
                               k == 32 ? EVP_aes_256_gcm() : NULL;
    if (!cipher || t != 16 || n < 12 || size < 0) return 0;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return 0;
    int length = 0, last = 0;
    int ok = EVP_DecryptInit_ex(ctx, cipher, NULL, NULL, NULL) == 1 &&
             EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, n, NULL) == 1 &&
             EVP_DecryptInit_ex(ctx, NULL, NULL, key, nonce) == 1 &&
             EVP_DecryptUpdate(ctx, out, &length, data, size) == 1 && length == size &&
             EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, t, (void *)tag) == 1 &&
             EVP_DecryptFinal_ex(ctx, out + length, &last) == 1 && !last;
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}
