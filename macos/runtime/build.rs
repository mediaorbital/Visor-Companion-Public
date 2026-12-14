// macOS native build. The Windows build.rs (repository root) is left untouched.
//
// The USB channel and bridge are generated from the Windows sources by macos/tools/port_*.py:
// the DUML dispatcher, transfers and every operation handler are copied as written; only the
// Windows-only layer (SetupAPI, libusb-win32, temp files, host observation) is replaced by
// macos/native. The rest of engine/device is compiled unchanged.
//
// LIBUSB_DIR points at a libusb-1.0 install with include/libusb-1.0/libusb.h and
// lib/libusb-1.0.a (default: Homebrew on Apple Silicon). It is linked statically so the app
// needs nothing installed on the user's Mac.

use std::{env, path::PathBuf, process::Command};

fn main() {
    assert_eq!(env::var("CARGO_CFG_TARGET_OS").as_deref(), Ok("macos"), "this crate builds the macOS app only");
    let repo = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap()).join("../..").canonicalize().unwrap();
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let generated = out.join("generated");
    std::fs::create_dir_all(&generated).unwrap();
    for tool in ["port_channel.py", "port_bridge.py"] {
        let status = Command::new("python3").arg("-I").arg(repo.join("macos/tools").join(tool)).arg(&generated)
            .status().expect("python3 is required to generate the macOS USB sources");
        assert!(status.success(), "{tool} failed: the Windows sources changed in a way the macOS port must review");
    }

    let libusb = PathBuf::from(env::var("LIBUSB_DIR").unwrap_or_else(|_| "/opt/homebrew/opt/libusb".into()));
    let engine = repo.join("engine/device");
    let mut build = cc::Build::new();
    build.cpp(true).std("c++20")
        .include(repo.join("macos/native"))
        .include(repo.join("engine"))
        .include(repo.join("native"))
        .include(repo.join("vendor"))
        .include(libusb.join("include/libusb-1.0"))
        .flag("-Wno-missing-field-initializers")
        .file(generated.join("usb_bridge_macos.cpp"))
        .file(generated.join("macos_libusb_channel.cpp"))
        .file(repo.join("macos/native/device/macos_usb_registry.cpp"));
    // Platform-neutral despite the name of authorized_duml_windows.cpp.
    for file in ["authorized_duml_windows.cpp", "bulk_wire.cpp", "duml_codec.cpp", "duml_log_reassembler.cpp",
                 "dji_file_transfer_protocol.cpp", "stock_bootstrap.cpp"] {
        build.file(engine.join(file));
    }
    build.compile("visor_transport");

    // The macOS linker prefers a .dylib over a .a in the same folder, so only the archive is
    // offered to it: the app must not depend on a libusb installed on the user's Mac.
    let archive = out.join("libusb-static");
    std::fs::create_dir_all(&archive).unwrap();
    let _ = std::fs::remove_file(archive.join("libusb-1.0.a")); // Homebrew's copy is read-only
    std::fs::copy(libusb.join("lib/libusb-1.0.a"), archive.join("libusb-1.0.a"))
        .expect("LIBUSB_DIR/lib/libusb-1.0.a is required");
    println!("cargo:rustc-link-search=native={}", archive.display());
    println!("cargo:rustc-link-lib=static=usb-1.0");
    println!("cargo:rerun-if-env-changed=LIBUSB_DIR");
    for path in ["engine", "native", "vendor", "macos/native", "macos/tools", "src"] {
        println!("cargo:rerun-if-changed={}", repo.join(path).display());
    }
}
