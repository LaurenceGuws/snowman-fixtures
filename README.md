# snowman-fixtures

Independent applications used to qualify Snowman's observable behavior. The
fixture side owns its toolkit and operating-system ABI; Snowman owns the
assertions, the isolated session and the process lifetime. This repository
does not start a compositor or install system packages.

## Offline checks

`zig build test` runs the offline tests without a display or system toolkit.
The suite covers Wayland desktop input parsing and performance workload
limits plus Vulkan image retirement using a simulated queue, without GPU
headers or a device. `test:wayland` selects just the Wayland tests.

`zig build check` also compiles the X11 and native Wayland actors without
staging or launching them, checks formatting and runs `zig-audit check`.
Run it from a Git checkout with SDL3, X11, Xi, Xrandr, Xfixes and Xcursor
development files. Optional toolkit, GPU and locker builds remain explicit.
Neither command qualifies live compositor behavior.

## X11

```sh
zig build -Doptimize=fast
# Optional genuine Qt/XCB reference; needs Qt6Gui and xcb development files.
zig build qt
```

The normal build produces `zig-out/bin/snowman-fixture-x11`, the Xlib/SDL3 actor
used for window/input, selection and density qualification. The optional
`zig-out/bin/snowman-fixture-qt` exercises the actual Qt C++ platform API. Keep
this small independent oracle in C++ rather than substitute a mock toolkit.

Both executables are inputs to Snowman's isolated X11 qualification, not
product dependencies. Their synthetic clipboard strings and JSON receipts
are the existing Snowman fixture contract. The consumer supplies exact
paths to the selected prebuilt executables; nothing is fetched or installed
automatically during a Snowman build.

Source derived from MIT-licensed Snowman commit
`fbd5997818b963cc1e445132d6a9cfd4a7cbdc0e`; original attribution retained.


## GTK and IME

```sh
zig build -Doptimize=safe gtk   # GTK actor only
zig build -Doptimize=safe ime   # shared GTK actor and IME provider
```

The `gtk` build produces `zig-out/bin/snowman-fixture-gtk`. Its explicit
modes are `ime <json-document>`, `cairo <control-fd>`,
`gl <control-fd>`, `vulkan <control-fd>` and `lock-trial <control-fd>`.
Each process owns one actual GTK4 application. The `ime` build also produces
`zig-out/bin/snowman-ime-provider`, using the genuine system libwayland
client API and xkbcommon. The matching public protocol XML retains its
original license notices. Both actors receive synthetic inputs, not
Snowman product state. The viewer's synthetic lock-trial v1 record is
only fixed pixel extents and eight stage codes, not authentication.
Snowman retains the assertions and private scenario launcher and supplies
exact executable paths. The GTK producer/viewer derives from MIT-licensed
Snowman revision `383c2114f302b4dd0cc0e2187a8147efb20529bd`.

## Vulkan

This optional target requires `wayland-scanner` on `PATH` and the Wayland
client and Vulkan development headers and libraries. The protocol XML is
[checked in](src/vulkan/protocols).

```sh
zig build -Doptimize=safe vulkan
```

The optional Vulkan build produces `zig-out/bin/snowman-fixture-vulkan`.
Its explicit modes are `wsi red <render-node>` (a real libwayland-client/Vulkan
window-system integration application), `image <render-node>` (a completed
Vulkan DMA-BUF) and `image-pending <render-node>` (a queued Vulkan write).
For a pending write, the caller passes an unsignaled Linux sync file on
descriptor 3. Vulkan consumes it as the input to the transfer. The returned
sync file is the independent completion of that write. The caller releases
the input before sending G; the producer confirms completion with D.
A local fence covers the submission even before the producer can export
its sync file. On a failed handoff the producer closes the peer channel
before waiting, so a caller awaiting metadata can release the gate. If the
two-second fence wait fails, the actor exits without explicitly destroying
objects that may still be in use. Each invocation remains a separate process.
The compositor's scenario assertions remain in Snowman. The private image
IPC records are reproduced at both endpoint boundaries, with identical fixed
record sizes and the original synthetic pixel palette; Snowman checks actual
independent produced images and descriptors. The original licensed protocol
XML is copied unchanged. No product includes or dependencies are used.

## Lock admission

```sh
zig build -Doptimize=safe -Dcpu=baseline lock
```

The optional `lock` build produces `zig-out/bin/snowman-locker-probe`, the
independent libwayland client used by Snowman's private lock-provider admission
and X11 isolation witnesses. The exact actor and licensed protocol XML are
copied from Snowman revision `0a574a9f43e470f4d9adcdebe628bfc61f852b9b`.
No authentication credentials, real PAM, live displays, or product-side policy
are involved. Snowman owns the assertions, isolated socket and process
lifetime, and supplies the absolute prebuilt executable path.

## Native Wayland

```sh
zig build -Doptimize=safe -Dtest-llvm=false wayland test:wayland
```

The optional `wayland` build produces `zig-out/bin/snowman-fixture-wayland`.
Use `desktop <actor> <hex-rgb> [role]` for the disposable synthetic desktop
protocol actor driven by Snowman's private integration runner. Its existing
stdin commands and event receipts are unchanged. A popup frame callback
does not release a buffer. If all three slots are held across a resize,
paint waits up to two seconds for a release, rechecking the acknowledged
configure after dispatch. A superseded or dismissed popup cannot paint;
a missing release ends the actor with `PopupBufferTimeout`.

Use `perf --mode static|small|full --seconds 3 --hz 60 --scale 120` for the
bounded rendering measurement workload, retaining its existing cursor and
arm options and `snowman-perf-canary/v1` JSON schema.

These modes connect only through the caller-supplied Wayland environment
and own separate process lifetimes. The desktop input witness is designed
for synthetic private fixture sessions with explicitly supplied protocol
capabilities. Never supply it a live desktop. The performance workload
receives only its ordinary pointer events; it does not open a keyboard,
capture screen pixels, inject input, or inspect other windows. Neither
mode contains product implementation, credentials or private host settings.

The native actors and synthetic XDG lifecycle request vocabulary derive
from MIT-licensed Snowman revision
`a9835cf8d073c50774237c045b4f686a9ad1323d`. The public
[zig-wayland-native](https://github.com/LaurenceGuws/zig-wayland-native)
dependency is pinned to the same MIT-licensed revision as Snowman.
Its official Wayland-protocols 1.49 files match Snowman's reviewed XMLs
byte for byte. The additional fixture XMLs retain their original license
notices.

### Synthetic locker witnesses

The real application source belongs to the standalone Wayspot `locker/`
package. To exercise the private, synthetic PAM policy with that exact
source, provide the clean Wayspot checkout with the immutable locker and shared view trees pinned in this build (currently
`1c1e208d7c7c996afff83276f250a18d5a1c5510` and
`2a3bd3993a42ef9b5949300c356763c339718260`, verified at owner commit
`a95ac87b485dd6d31b58b7ab27912b7c08e10521`):

```sh
zig build -Doptimize=safe -Dcpu=baseline \
  -Dlocker-source="$WAYSPOT" --cache-dir "$SCRATCH/fixture-cache" \
  --prefix "$SCRATCH/stage" lock-witnesses
```

The checkout and its exact clean locker and shared view subtrees are verified before the standalone package is
built. Unrelated Wayspot commits do not change that source identity. This target compiles only the locker package, not the Wayspot shell.
It creates the synthetic PAM module and service inside the private build
cache and stages the existing admission probe, lock preview, synthetic PAM
lock and synthetic PAM window artifacts. Their policy path is bound at
compile time. Keep the private cache alive for the lifetime of those
artifacts; it is not a host PAM policy. The real locker is never built or
installed by this fixture target, and is not a fixture dependency.

Before a synthetic scenario, query each of the three graphical artifacts
with `--fixture-kind` in an empty environment. They identify their
distinct compile-time fixture purpose before connecting or authenticating.
The real locker rejects that argument and has no fixture identity mode.
