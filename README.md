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

The normal build produces `zig-out/bin/snow-x11-actor`, the Xlib/SDL3 actor
used for window/input, selection and density qualification. The optional
`zig-out/bin/snow-x11-dpi-qt` exercises the actual Qt C++ platform API. Keep
this small independent oracle in C++ rather than substitute a mock toolkit.

Both executables are inputs to Snowman's isolated X11 qualification, not
product dependencies. Their synthetic clipboard strings and JSON receipts
are the existing Snowman fixture contract. The consumer supplies exact
paths to the selected prebuilt executables; nothing is fetched or installed
automatically during a Snowman build.

Source derived from MIT-licensed Snowman commit
`fbd5997818b963cc1e445132d6a9cfd4a7cbdc0e`; original attribution retained.


## IME

```sh
zig build -Doptimize=safe ime
```

The optional IME build produces `zig-out/bin/snowman-ime-provider` and
`zig-out/bin/snowman-ime-editor`. The provider uses the genuine system
libwayland client API and xkbcommon; the editor uses actual GTK4. Both are
independent applications receiving synthetic fixture inputs, not Snowman
product dependencies. The matching public protocol XML is copied verbatim
with its original license notices. Snowman retains the assertions and
private scenario launcher and supplies the two exact executable paths.

## Vulkan

```sh
zig build -Doptimize=safe vulkan
```

The optional Vulkan build produces `zig-out/bin/snowman-desktop-wsi` (a real
libwayland-client/Vulkan window-system integration application) and
`zig-out/bin/snow-wire-vulkan-image` (an independent Vulkan DMA-BUF producer).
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
