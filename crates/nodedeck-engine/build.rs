use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let root = manifest_dir.parent().unwrap().parent().unwrap();
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    println!("cargo:rerun-if-changed=src/win_crypto.c");
    println!("cargo:rerun-if-changed=src/macos_runloop.m");
    println!("cargo:rerun-if-changed=src/macos_mic.m");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.c");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.h");
    println!("cargo:rerun-if-changed=../../Sources/CNodeDeckDisplay/NodeDeckDisplay.m");
    println!("cargo:rerun-if-changed=../../Sources/CNodeDeckDisplay/include/NodeDeckDisplay.h");

    // 1. Compile OpenSSL-backed Sunshine pairing + client cert generator C helper
    let mut crypto_build = cc::Build::new();
    crypto_build
        .file("src/win_crypto.c")
        .file(root.join("ios/NativeBridge/SunshinePairingCrypto.c"))
        .include(root.join("ios/NativeBridge"))
        .opt_level(2);

    if target_os == "windows" {
        let win_prefix = root.join(".build").join("win-deps").join("x86_64");
        let include_dir = win_prefix.join("include");
        let lib_dir = win_prefix.join("lib");
        crypto_build.include(&include_dir);
        crypto_build.compile("nd_engine_crypto");

        println!("cargo:rustc-link-search=native={}", lib_dir.display());
        println!("cargo:rustc-link-lib=static=crypto");
        println!("cargo:rustc-link-lib=dylib=ws2_32");
        println!("cargo:rustc-link-lib=dylib=crypt32");
        println!("cargo:rustc-link-lib=dylib=bcrypt");
        println!("cargo:rustc-link-lib=dylib=user32");
        println!("cargo:rustc-link-lib=dylib=advapi32");
    } else if target_os == "macos" {
        let openssl_prefix = detect_macos_openssl_prefix();
        if let Some(ref prefix) = openssl_prefix {
            crypto_build.include(prefix.join("include"));
        }
        crypto_build.compile("nd_engine_crypto");

        if let Some(ref prefix) = openssl_prefix {
            let lib_dir = prefix.join("lib");
            println!("cargo:rustc-link-search=native={}", lib_dir.display());
            if lib_dir.join("libcrypto.a").is_file() {
                println!("cargo:rustc-link-lib=static=crypto");
            } else {
                println!("cargo:rustc-link-lib=crypto");
            }
        } else {
            println!("cargo:rustc-link-lib=crypto");
        }

        // 2. Compile native macOS Display Privacy / CGVirtualDisplay / AppKit runloop / AudioToolbox Mic ObjC helpers
        let mut mac_build = cc::Build::new();
        mac_build
            .file(root.join("Sources/CNodeDeckDisplay/NodeDeckDisplay.m"))
            .file("src/macos_runloop.m")
            .file("src/macos_mic.m")
            .include(root.join("Sources/CNodeDeckDisplay/include"))
            .flag("-fobjc-arc")
            .opt_level(2);
        mac_build.compile("nd_macos_display");

        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
        println!("cargo:rustc-link-lib=framework=AudioToolbox");
        println!("cargo:rustc-link-lib=framework=AVFoundation");
        println!("cargo:rustc-link-lib=framework=Carbon");
        println!("cargo:rustc-link-lib=framework=CoreAudio");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        println!("cargo:rustc-link-lib=framework=Foundation");
        println!("cargo:rustc-link-lib=framework=IOKit");
    } else if target_os == "ios" {
        let openssl_prefix = detect_ios_openssl_prefix(root);
        if let Some(ref prefix) = openssl_prefix {
            crypto_build.include(prefix.join("include"));
        }
        crypto_build.compile("nd_engine_crypto");

        if let Some(ref prefix) = openssl_prefix {
            let lib_dir = prefix.join("lib");
            println!("cargo:rustc-link-search=native={}", lib_dir.display());
            if lib_dir.join("libcrypto.a").is_file() {
                println!("cargo:rustc-link-lib=static=crypto");
            } else {
                println!("cargo:rustc-link-lib=crypto");
            }
        } else {
            println!("cargo:rustc-link-lib=crypto");
        }
    } else if target_os == "android" {
        let openssl_prefix = detect_android_openssl_prefix(root);
        if let Some(ref prefix) = openssl_prefix {
            crypto_build.include(prefix.join("include"));
        }
        crypto_build.compile("nd_engine_crypto");

        if let Some(ref prefix) = openssl_prefix {
            let lib_dir = prefix.join("lib");
            println!("cargo:rustc-link-search=native={}", lib_dir.display());
            if lib_dir.join("libcrypto.a").is_file() {
                println!("cargo:rustc-link-lib=static=crypto");
            } else {
                println!("cargo:rustc-link-lib=crypto");
            }
        } else {
            println!("cargo:rustc-link-lib=crypto");
        }
    } else {
        crypto_build.compile("nd_engine_crypto");
        println!("cargo:rustc-link-lib=crypto");
    }
}

fn detect_ios_openssl_prefix(root: &std::path::Path) -> Option<PathBuf> {
    if let Ok(env_dir) = std::env::var("OPENSSL_DIR") {
        let p = PathBuf::from(env_dir.trim());
        if p.join("include").is_dir() {
            return Some(p);
        }
    }
    let bundled = root.join(".build").join("ios-deps").join("arm64");
    if bundled.join("include").is_dir() {
        return Some(bundled);
    }
    None
}

fn detect_android_openssl_prefix(root: &std::path::Path) -> Option<PathBuf> {
    if let Ok(env_dir) = std::env::var("OPENSSL_DIR") {
        let p = PathBuf::from(env_dir.trim());
        if p.join("include").is_dir() {
            return Some(p);
        }
    }
    let bundled = root.join(".build").join("android-deps").join("arm64-v8a");
    if bundled.join("include").is_dir() {
        return Some(bundled);
    }
    None
}

fn detect_macos_openssl_prefix() -> Option<PathBuf> {
    if let Ok(env_dir) = std::env::var("OPENSSL_DIR") {
        let p = PathBuf::from(env_dir.trim());
        if p.join("include").is_dir() {
            return Some(p);
        }
    }
    for cand in [
        "/opt/homebrew/opt/openssl@3",
        "/usr/local/opt/openssl@3",
        "/opt/homebrew/opt/openssl",
        "/usr/local/opt/openssl",
    ] {
        let p = PathBuf::from(cand);
        if p.join("include").is_dir() {
            return Some(p);
        }
    }
    None
}
