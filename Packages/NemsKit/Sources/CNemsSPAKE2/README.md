# CNemsSPAKE2

SPAKE2 for pairing with a typed code (`NemsPairing`), from Google's BoringSSL.

- Source: https://github.com/google/boringssl, tag `0.20261105.0`,
  commit `3dc4b63808921e914a3fb1fa61869abc3938781b`.
- `boringssl/` holds unmodified files of that commit, only those this needs. Don't edit
  them: `git hash-object` of each must match `git rev-parse <commit>:<path>` upstream.
- `wrapper.cc` is the C interface Swift sees. `support.cc` stands in for the rest of
  BoringSSL with Apple's libraries (SHA-512, random bytes, memory) and two small bignum
  helpers written as upstream's.
- Symbols are prefixed `NEMSBSSL`, so they can't collide with another BoringSSL in the app.
- BoringSSL says SPAKE2's construction is a draft standard. **Not independently reviewed
  here: have it reviewed before release**, with `NemsPairing`, which is ours.

To update: replace the files from a newer tag, change the tag and commit here and in
NOTICE.md, and run the tests (`SPAKE2Tests`, `CodePairingTests`).
