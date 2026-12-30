# snowman-fixtures

Independent applications used to qualify Snowman's observable behavior. The
fixture side owns its toolkit and operating-system ABI; Snowman owns the
assertions, the isolated session and the process lifetime. This repository
does not start a compositor or install system packages.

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

```sh
zig build -Doptimize=safe vulkan
```

The optional Vulkan build produces `zig-out/bin/snowman-fixture-vulkan`.
Its explicit modes are `wsi red <render-node>` (a real libwayland-client/Vulkan
window-system integration application) and `image <render-node>` (an independent
Vulkan DMA-BUF producer). Each invocation remains a separate actual process.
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
