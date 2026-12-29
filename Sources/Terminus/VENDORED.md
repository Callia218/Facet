# Vendored Terminus

- Upstream: <https://github.com/Revealer-team/Terminus>
- Commit: `ab98ffe002422df52f26d3480f6e839ac982f51f` (main, 2026-12-28)
- License: GNU GPL v3 (see `LICENSE.txt`)

The upstream kernel engine is vendored unchanged:

- `sources/kaslr` — freed-stack KASLR disclosure and exact-kernelcache layout parser
- `sources/krw` — ANE/socket carrier, MTE-tagged pointer handling, dynamic target selection
- `third_party/libgrabkernel2`, `third_party/partial`
- `resources/*.hwx` — all sealed carrier models named by `target.m`

Previous Facet-local modifications (`target_profile.*`, lara bridge/vendor files,
the old XPF dynamic-profile handoff, and per-device profile rows) were removed.
Kernel addresses, KASLR, carrier selection, MTE pointer handling and pointer
lifetime rules now come exclusively from upstream Terminus.

## Additive RemoteCall integration

`Sources/RemoteCall/demo_target.{h,m}` and
`Sources/RemoteCall/remotecall/{layout.h,duo_milestone.*,duo_worker_io.*}` are
copied from upstream `demo/app/`. The only local change is an additive
operation-callback API in `duo_milestone.h/.m`
(`krw_duo_perform_operation` and `RCDuoRemote*` helpers) so Facet can run
SpringBoard actions inside the same verified socket-only Duo session without
altering the upstream carrier, KASLR or restore logic.

Facet's `FacetRemoteCallActions.m` resolves SpringBoard classes in its own
process before translating their shared-cache addresses. `FacetRCClass` now
loads `SpringBoard.framework` and `SpringBoardHome.framework` first (the
existing page-flip helper already did this), so actions such as
`homeScreenGrid` and `hideIconLabels` no longer fail with
`Duo RemoteCall overlay failed` when the frameworks were not yet loaded.

`sources/krw/krw_socket.m` / `krw_internal.h` also carry a local socket
carrier safety change: the fake receive queue is now armed only for the
duration of a public read/write operation and parked (original six queue
words restored, byte count zero) on every exit path. This keeps the socket in
a kernel-safe state between operations so a jetsam kill / socket close cannot
walk app-page pointers. `pageAlias` and `scratchAddress` are retained in the
carrier state for re-arming.

## lara-f2 signed-profile alias fallback

AppleDB has no kernelcache for some unpublished preinstalled builds (for
example `iPhone19,7 / 24A8428`). Facet adds a narrow fallback using
[lara-f2](https://github.com/Ping-2o/lara-f2)'s signed profile service:

- `Sources/App/TerminusController.swift` fetches the signed envelope for the
  running `hw.machine` / `kern.osversion`, verifies its canonical-JSON SHA-256
  and Ed25519 signature with the lara-f2 public key, and only accepts a
  `terminus_port` block bound to Terminus `ab98ffe`. When the signed profile's
  `kernel_uuid` is the empty wildcard used for unpublished alias builds, it
  looks up same-machine builds with the same `kernel_sha256` in the service
  index and verifies each candidate's own signed profile. The selected alias
  must have the same machine, kernel SHA-256 and Terminus layout, and a
  non-empty kernel UUID.
- `sources/krw/krw.{h,m}` adds `krw_set_lara_kernelcache_fallback`. Terminus
  still tries the exact-build download first. If that fails it downloads the
  alias build's kernelcache with the existing `libgrabkernel2` path, derives
  the layout from that kernelcache, and requires the result to match the
  signed profile's `terminus_port.kernel_layout` field by field. A small
  marker beside the cached file preserves the verified alias policy across
  later launches without another network request.
- `sources/kaslr/kaslr_slide.{h,c}` adds
  `kslide_set_alias_kernelcache_allowed` and
  `kslide_set_expected_kernelcache_sha256`. The former skips only the
  running-kernel UUID/version comparison for the signed wildcard alias; the
  latter requires the decompressed alias kernelcache to match the signed
  profile's `kernel_sha256`. The kernelcache must still parse, derive the
  layout, and win the normal KASLR return-address vote.
- `sources/krw/krw_internal.h`, `krw_ane_read.m` and `krw_bulk.m` use the fixed
  iOS 27 `HOST_VM_INFO64` runtime geometry (`0x1a0` bytes / `0x68` words)
  instead of the SDK macro. The kernel still receives `count = 0x68`; this
  only removes the build-time dependency on Xcode 27's larger SDK header, so
  the same source also builds on Xcode 26.x runners.
- The build workflow compiles the app as `arm64e` (matching `project.yml`)
  instead of the upstream `ARCHS=arm64` override. RemoteCall's
  `RCLocalPACIA` self-test rejects an arm64 slice because PACIA is a no-op
  there, which surfaces as `PACIA produced no signature in this process`.

This fallback never takes a kernel address directly from the profile and
never bypasses the exact-build path. The alias relationship itself is
`unverified on-device`, exactly as lara-f2's database states; a failed vote or
layout mismatch stops before kernel access.

For `iPhone19,7 / 24A8428`, the build workflow also downloads the public
24A437 kernelcache IM4P from Apple's IPSW with `scripts/fetch-alias-kernelcache.py`,
verifies its SHA-256 and places it in the app bundle as
`kernelcache.iPhone19,7-24A8428`. Terminus treats that bundled file as the
signed alias kernelcache: it still checks the decompressed SHA-256, derives the
layout, compares it with the signed `terminus_port` layout and runs the KASLR
vote. This avoids depending on the device being able to reach Apple's CDN.

Validation boundary:

- Upstream Terminus `main-latest` Demo reached `READY` and its socket-only
  RemoteCall was validated on the user's `iPhone19,7 / 24A446` in an earlier
  offline-kernelcache run.
- The public `iPhone19,7 / 24A437` kernelcache decompresses to SHA-256
  `a67e89ace6bd13ce0b5167dad3128e485323519db8402da8ad2be5757f3ea361`, matching
  lara-f2's signed `kernel_sha256` for both 24A437 and the 24A8428 alias. Its
  `com.apple.kernel` UUID is `99771081-F0A2-3AA5-A97F-3A3FCEE987C3` and its
  kernel version is the `xnu-13432.2.10~2` string reported by the 24A8428
  device. This validates the alias source, not the unpublished 24A8428 image
  itself; on-device 24A8428 compatibility is still unverified.
- Facet's new build has only been host-built in this environment; it has not
  been installed or run on a physical device.
