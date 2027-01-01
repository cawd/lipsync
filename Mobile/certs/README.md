# OTA certificates

`scripts/ota keygen` writes the public certificates `release.crt` and `lab.crt` here. Commit them. Private keys never belong in this repository. Without a certificate, that channel's builds have updates turned off. See `docs/ota.md`.
