# ViaZen V2.0.2 Ultimate RC.16.1 candidate installer (Mihomo V1.1.0-RC4.2)

This directory provides the exact standalone pre-release script (`viazen.sh`, embedding
`ViaZen Universal Mihomo YAML V1.1.0-RC4.2`) for pre-release deployment and lossless
upgrade acceptance. Its SHA-256 is recorded in `SHA256SUMS`.
The stable ViaZen V2.0.1 release on `main` and `Latest` remains untouched.

## Corresponding source

The modified parts of Sub-Store 2.44.31 are provided under AGPL-3.0 and the modified parts of
Sub-Store Front-End 2.34.5 under GPL-3.0. The exact upstream corresponding source archives,
their license texts, and readable patches are in `sources/`. Upstream notices remain in each archive.

Apply the corresponding patch with `patch -p1` in the extracted project directory. The runtime
patch is implemented in `viazen.sh`. When offering a modified Sub-Store instance over a network,
provide its users with the corresponding source and patches.

The [REALITY data notice](REALITY-SNAPSHOT.md) records the domain data and its origin.
