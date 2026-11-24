// What the two vendored files need from the rest of BoringSSL, on Apple's libraries.
#define __STDC_WANT_LIB_EXT1__ 1
#include <string.h>
#include <stdlib.h>
#include <CommonCrypto/CommonDigest.h>
#include <malloc/malloc.h>

#include <openssl/bytestring.h>
#include <openssl/mem.h>
#include <openssl/rand.h>
#include <openssl/sha2.h>

#include "boringssl/crypto/fipsmodule/bn/internal.h"
#include "boringssl/crypto/internal.h"

static_assert(sizeof(SHA512_CTX) >= sizeof(CC_SHA512_CTX));
static_assert(alignof(SHA512_CTX) >= alignof(CC_SHA512_CTX));
static CC_SHA512_CTX *cc(SHA512_CTX *c) { return reinterpret_cast<CC_SHA512_CTX *>(c); }

int SHA512_Init(SHA512_CTX *c) { return CC_SHA512_Init(cc(c)); }
int SHA512_Update(SHA512_CTX *c, const void *data, size_t len) {
  auto *p = static_cast<const uint8_t *>(data);
  while (len > 0) {
    CC_LONG n = len > UINT32_MAX ? UINT32_MAX : static_cast<CC_LONG>(len);
    CC_SHA512_Update(cc(c), p, n);
    p += n;
    len -= n;
  }
  return 1;
}
int SHA512_Final(uint8_t out[SHA512_DIGEST_LENGTH], SHA512_CTX *c) { return CC_SHA512_Final(out, cc(c)); }

int RAND_bytes(uint8_t *out, size_t len) { arc4random_buf(out, len); return 1; }

void OPENSSL_cleanse(void *p, size_t len) { if (p && len) memset_s(p, len, 0, len); }
void *OPENSSL_malloc(size_t size) { return calloc(1, size ? size : 1); }
void OPENSSL_free(void *p) {
  if (!p) return;
  OPENSSL_cleanse(p, malloc_size(p));
  free(p);
}
int CRYPTO_memcmp(const void *a, const void *b, size_t len) { return timingsafe_bcmp(a, b, len); }

int CBS_stow(const CBS *cbs, uint8_t **out, size_t *out_len) {
  OPENSSL_free(*out);
  *out = nullptr;
  *out_len = 0;
  if (cbs->len == 0) return 1;
  *out = static_cast<uint8_t *>(OPENSSL_malloc(cbs->len));
  if (!*out) return 0;
  memcpy(*out, cbs->data, cbs->len);
  *out_len = cbs->len;
  return 1;
}

// As in BoringSSL's crypto/fipsmodule/bn (generic.cc.inc, bn.cc.inc).
BN_ULONG bssl::bn_add_words(BN_ULONG *r, const BN_ULONG *a, const BN_ULONG *b, size_t n) {
  BN_ULONG carry = 0;
  for (size_t i = 0; i < n; i++) r[i] = CRYPTO_addc_w(a[i], b[i], carry, &carry);
  return carry;
}
void bssl::bn_select_words(BN_ULONG *r, BN_ULONG mask, const BN_ULONG *a, const BN_ULONG *b, size_t n) {
  for (size_t i = 0; i < n; i++) r[i] = constant_time_select_w(mask, a[i], b[i]);
}
