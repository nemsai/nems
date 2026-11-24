#include <openssl/curve25519.h>
#include "include/CNemsSPAKE2.h"

static SPAKE2_CTX *inner(nems_spake2 *ctx) { return reinterpret_cast<SPAKE2_CTX *>(ctx); }

nems_spake2 *nems_spake2_new(int is_initiator, const uint8_t *mine, size_t mine_len, const uint8_t *theirs, size_t theirs_len) {
  return reinterpret_cast<nems_spake2 *>(SPAKE2_CTX_new(is_initiator ? spake2_role_alice : spake2_role_bob, mine, mine_len, theirs, theirs_len));
}
int nems_spake2_message(nems_spake2 *ctx, const uint8_t *password, size_t password_len, uint8_t *out) {
  size_t n = 0;
  return SPAKE2_generate_msg(inner(ctx), out, &n, NEMS_SPAKE2_MESSAGE_SIZE, password, password_len) == 1 && n == NEMS_SPAKE2_MESSAGE_SIZE;
}
int nems_spake2_key(nems_spake2 *ctx, const uint8_t *message, size_t message_len, uint8_t *out) {
  size_t n = 0;
  return SPAKE2_process_msg(inner(ctx), out, &n, NEMS_SPAKE2_KEY_SIZE, message, message_len) == 1 && n == NEMS_SPAKE2_KEY_SIZE;
}
void nems_spake2_free(nems_spake2 *ctx) { SPAKE2_CTX_free(inner(ctx)); }
