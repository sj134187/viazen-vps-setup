# ViaZen V2.0.2 Ultimate RC.1 candidate installer

This directory provides the exact standalone RC.1 script for installation-entry and deployment testing.
The SHA-256 appears in `SHA256SUMS`. The stable ViaZen release is published separately.

## Corresponding source

The modified parts of Sub-Store 2.44.31 are provided under AGPL-3.0 and the modified parts of
Sub-Store Front-End 2.34.5 under GPL-3.0. The exact upstream corresponding source archives, their
license texts, and the readable patches are in `sources/`. Upstream notices remain in each archive.

Apply the corresponding patch with `patch -p1` in the extracted project directory. For the
backend, run `pnpm install --frozen-lockfile` and `pnpm run bundle:esbuild` inside `backend`,
using the pnpm version in the upstream project. For the frontend, use the pinned project's
`package.json` and upstream build instructions. The runtime patch is implemented in `viazen.sh`.
When offering a modified Sub-Store instance over a network, provide its users with the
corresponding source and patches.

The [REALITY data notice](REALITY-SNAPSHOT.md) records the domain data and its origin.
