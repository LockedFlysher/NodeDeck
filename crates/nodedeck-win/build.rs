use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let root = manifest_dir.parent().unwrap().parent().unwrap();
    let win_prefix = root.join(".build").join("win-deps").join("x86_64");
    let include_dir = win_prefix.join("include");
    let lib_dir = win_prefix.join("lib");

    println!("cargo:rerun-if-changed=src/win_crypto.c");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.c");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.h");

    cc::Build::new()
        .file("src/win_crypto.c")
        .file(root.join("ios/NativeBridge/SunshinePairingCrypto.c"))
        .include(root.join("ios/NativeBridge"))
        .include(&include_dir)
        .opt_level(2)
        .compile("nd_win_crypto");

    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=static=crypto");
    println!("cargo:rustc-link-lib=dylib=ws2_32");
    println!("cargo:rustc-link-lib=dylib=crypt32");
    println!("cargo:rustc-link-lib=dylib=bcrypt");
    println!("cargo:rustc-link-lib=dylib=user32");
    println!("cargo:rustc-link-lib=dylib=advapi32");
}
