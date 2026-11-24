// SPAKE2 for pairing with a typed code. Everything else of BoringSSL stays private.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
#define NEMS_SPAKE2_MESSAGE_SIZE 32
#define NEMS_SPAKE2_KEY_SIZE 64
typedef struct nems_spake2 nems_spake2;
nems_spake2 *_Nullable nems_spake2_new(int is_initiator, const uint8_t *_Nonnull my_name, size_t my_name_len,
                                     const uint8_t *_Nonnull their_name, size_t their_name_len);
int nems_spake2_message(nems_spake2 *_Nonnull ctx, const uint8_t *_Nonnull password, size_t password_len,
                        uint8_t *_Nonnull out_32);
int nems_spake2_key(nems_spake2 *_Nonnull ctx, const uint8_t *_Nonnull message, size_t message_len,
                    uint8_t *_Nonnull out_64);
void nems_spake2_free(nems_spake2 *_Nullable ctx);
#ifdef __cplusplus
}
#endif
