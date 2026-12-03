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
    println!("cargo:rerun-if-changed=../../windows/assets/nodedeck.rc");
    println!("cargo:rerun-if-changed=../../windows/assets/nodedeck.ico");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    let mut build = cc::Build::new();
    build
        .file("src/win_crypto.c")
        .file(root.join("ios/NativeBridge/SunshinePairingCrypto.c"))
        .include(root.join("ios/NativeBridge"))
        .opt_level(2);

    if target_os == "windows" {
        build.include(&include_dir);
    }
    build.compile("nd_win_crypto");

    // Compile Windows PE resource (RT_GROUP_ICON + VERSIONINFO) so Explorer/Taskbar/Titlebar show NodeDeck icon
    if target_os == "windows" {
        let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());
        let assets_dir = root.join("windows").join("assets");
        let rc_file = assets_dir.join("nodedeck.rc");
        let res_obj = out_dir.join("nodedeck_res.o");
        let windres = std::env::var("WINDRES").unwrap_or_else(|_| "x86_64-w64-mingw32-windres".into());
        let status = std::process::Command::new(&windres)
            .arg("-I")
            .arg(&assets_dir)
            .arg("-i")
            .arg(&rc_file)
            .arg("-O")
            .arg("coff")
            .arg("-o")
            .arg(&res_obj)
            .status()
            .expect("Failed to invoke windres for nodedeck.rc");
        assert!(status.success(), "windres failed compiling nodedeck.rc");
        println!("cargo:rustc-link-arg={}", res_obj.display());

        println!("cargo:rustc-link-search=native={}", lib_dir.display());
        println!("cargo:rustc-link-lib=static=crypto");
        println!("cargo:rustc-link-lib=dylib=ws2_32");
        println!("cargo:rustc-link-lib=dylib=crypt32");
        println!("cargo:rustc-link-lib=dylib=bcrypt");
        println!("cargo:rustc-link-lib=dylib=user32");
        println!("cargo:rustc-link-lib=dylib=advapi32");
    } else {
        println!("cargo:rustc-link-lib=crypto");
    }
}
