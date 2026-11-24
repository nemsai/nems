# Third-party notices

## herdr

Nems' agent detection (`Packages/NemsKit/Sources/NemsAgents`) bundles the agent detection
manifests from herdr and ports its rule engine, agent list and process identification to Swift.

- Project: https://github.com/herdrdev/herdr
- Imported from commit `ee5bfb5041bb3e4a49d591c72308aae3c81ecdde` (2026-10-29)
- License: Apache License 2.0, included as
  `Packages/NemsKit/Sources/NemsAgents/Resources/HERDR-LICENSE.txt`

The manifests are converted from TOML to JSON by `Packages/NemsKit/Scripts/import-herdr-manifests.py`
without changing their rules. Run it again to pick up newer manifests.

## BoringSSL

Pairing with a typed code (`Packages/NemsKit/Sources/CNemsSPAKE2`) includes BoringSSL's
SPAKE2 and Curve25519 code, unmodified, which includes code from fiat-crypto.

- Project: https://github.com/google/boringssl
- Tag `0.20261105.0`, commit `3dc4b63808921e914a3fb1fa61869abc3938781b`
- Licenses: included as `Packages/NemsKit/Sources/NemsPairing/Resources/BORINGSSL-LICENSE.txt`
  and `FIAT-LICENSE.txt` next to it, and shipped inside both apps
