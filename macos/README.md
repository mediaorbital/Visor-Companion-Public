# Visor Companion for macOS

The Mac app runs the same companion code as the Windows app. Everything that talks to the
website or the goggles is the shared source in this repository, compiled unchanged. Only the
parts that cannot work on a Mac are replaced: the window and the low-level USB access.

Requirements: a Mac with Apple silicon and macOS 12 or later.

## What is shared and what is Mac-only

| Part | Windows | Mac |
|---|---|---|
| Relay, website protocol, polling, reconnect, pause, cancellation, discovery (`src/`) | compiled as is | **the same files, compiled as is** |
| Window status model: every title and message the window shows (`src/ui_state.rs`) | compiled as is | **the same file, compiled as is** |
| DUML codec, file transfer, stock bootstrap, bulk wire (`engine/device/`) | compiled as is | **the same files, compiled as is** |
| USB channel and operation handlers (`engine/device/windows_libusb_channel.cpp`, `native/usb_bridge.cpp`) | compiled as is | **generated from the Windows files at build time**; only the Windows-only layer is swapped (below) |
| Window | `src/ui.rs` (Win32) | `macos/app/` (AppKit) |
| Entry point | `src/main.rs` | `macos/runtime/lib.rs` |

The window shows what `src/ui_state.rs` reports, so the Mac shows the same states and wording
as Windows. On both systems the app is one process: there is no helper executable and no
embedded runtime.

### Generated USB sources

`macos/tools/port_channel.py` and `macos/tools/port_bridge.py` run during the build. They copy
the Windows USB channel and operation handlers as written: the DUML dispatcher, transfers, and
every `bind`, `bulk.*`, `stock.*` and `duml.send` handler. Then they replace only these parts:

- **USB enumeration:** SetupAPI becomes an IORegistry scan (`macos/native/device/macos_usb_registry.cpp`). Like SetupAPI, it only reads and never opens a device.
- **USB library:** libusb-win32 becomes libusb-1.0. The shims in `macos/native/device/macos_libusb_head.inc` let the copied code run as written.
- **MD5:** BCrypt becomes CommonCrypto.
- **Temporary files:** Windows temp files become `mkstemp` in the user's temp folder.
- **Host observation:** `host.observe` reports the same minimal profile as Windows: supported protocols, whether a debugger is attached to the companion itself, the OS and the CPU architecture. No process list, driver survey, hardware model or other system data is collected.

The generators refuse to build if Windows API calls are left in the copied code. They also
refuse if the Windows sources change in a way the Mac layer has not been reviewed for. To see
exactly what is compiled, run a build and read
`macos/runtime/target/release/build/visor-companion-macos-*/out/generated/`.

## Build

```sh
brew install libusb    # or point LIBUSB_DIR at a libusb-1.0 prefix with lib/libusb-1.0.a
macos/build.sh --tests # shared Rust tests and native C++ tests on macOS, then the app
```

Output: `macos/build/Visor Companion.app`, ad-hoc signed. The build:

- refuses to continue if `macos/runtime/Cargo.toml` and the root `Cargo.toml` differ in version;
- uses the dependency versions pinned in `macos/runtime/Cargo.lock`, which match the Windows ones;
- removes build-machine paths from the binary and fails if any remain;
- links libusb statically, so nothing needs to be installed on the user's Mac.

## Privacy

- **Logging:** the app writes nothing to disk unless you choose **Export log**. The exported
  log has no pairing codes, tokens or file contents, and goggles serials are masked.
- **Network:** the app connects only to `https://visor.technology`.
- **Local port:** it listens on `127.0.0.1:17843` for Detect & Connect, like Windows.
