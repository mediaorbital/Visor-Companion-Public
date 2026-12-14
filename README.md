# Visor Companion

Desktop application connecting compatible goggles to [Visor](https://visor.technology),
for **Windows** and **macOS**. On both systems the interface, network relay and USB
transport run in one process. The relay, website protocol and device code are shared
source, compiled unchanged for each system.

## Downloads

Download from [GitHub Releases](https://github.com/xNuclearSquirrel/Visor-Companion-Public/releases):

| System | Release tag | Files |
|---|---|---|
| Windows x64 | `windows-v<version>` | `visor-companion.exe`, `SHA256SUMS.txt` |
| macOS 12+ (Apple silicon) | `mac-v<version>` | `Visor-Companion-macOS.dmg`, `SHA256SUMS.txt` |

Transfers use bounded memory and temporary storage. Downloaded device packages are not
executed on the computer. Diagnostic logs are bounded and omit credentials and command
payloads.

## Windows

Portable Windows application. It does not extract or launch an embedded runtime
executable and does not deploy a USB DLL. Windows system libraries and a compatible
installed USB driver are still required.

### Build and test

Requirements: Windows x64, pinned Visual Studio 2022 C++ tools and Windows SDK,
and Rust 1.92.0 MSVC x64 installed through rustup. Python 3 is
needed for the dependency integrity check and optional loopback tests.

```powershell
python tools/verify_dependencies.py
./build.ps1 -Tests
./test-native.ps1
./build.ps1
```

Output: `target/release/visor-companion.exe`. Build scripts use the static C/C++
runtime. Dependencies are locked in `Cargo.lock`; USB source is pinned and
vendored with its original notices. Builds are unsigned unless signed separately.

## macOS

Native Mac application in [`macos/`](macos/README.md). It compiles `src/` and `engine/`
unchanged and replaces only the window (AppKit) and the Windows-only USB layer
(IORegistry and libusb-1.0 instead of SetupAPI and libusb-win32). The Mac USB sources are
generated at build time from the Windows ones, so both systems run the same device code.
It includes a setup guide for first connections and shows when macOS has detected the
goggles.

### Build and test

Requirements: a Mac with Apple silicon, Xcode command line tools, rustup (the same pinned
Rust 1.92.0) and Python 3. libusb 1.0.30 is built from its release source, checked against a
pinned SHA-256.

```sh
macos/build.sh --tests   # shared Rust tests and native tests on macOS, then the app
macos/package.sh         # Visor-Companion-macOS.dmg and SHA256SUMS.txt
```

Output: `macos/build/Visor Companion.app` and `macos/build/release/`. Builds are ad-hoc
signed, not notarized. The build fails if build-machine paths or names remain in the app.
See [`macos/README.md`](macos/README.md) for what is shared and what is Mac-only.

## Licensing

Project source is provided under [GPL-3.0](LICENSE). Third-party source retains
its own licences: see `vendor/libusb-win32` and `vendor/nlohmann`. The macOS app
links [libusb-1.0](https://libusb.info) (LGPL-2.1), built from its release source by
`macos/tools/build-libusb.sh`. Rust dependency licences are specified by their
respective packages. Branding and service access are separate from the source-code licence.

## Reproducible releases

See [the build instructions](docs/reproducible-builds.md) for compiler pins and
checksum verification, and [the validation record](docs/reproducibility-validation.md)
for the independently verified release hash of the Windows build.
