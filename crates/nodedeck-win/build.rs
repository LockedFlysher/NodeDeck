use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    bundle_modular_ui(&manifest_dir, &out_dir);

    let root = manifest_dir.parent().unwrap().parent().unwrap();
    let win_prefix = root.join(".build").join("win-deps").join("x86_64");
    let include_dir = win_prefix.join("include");
    let lib_dir = win_prefix.join("lib");

    println!("cargo:rerun-if-changed=src/win_crypto.c");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.c");
    println!("cargo:rerun-if-changed=../../ios/NativeBridge/SunshinePairingCrypto.h");
    println!("cargo:rerun-if-changed=../../windows/assets/nodedeck.rc");
    println!("cargo:rerun-if-changed=../../windows/assets/nodedeck.manifest");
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

/// Deterministic zero-Node compile-time UI bundler:
/// Assembles `src/ui/template.html` + sorted `src/ui/styles/*.css` + sorted `src/ui/js/*.js`
/// into `$OUT_DIR/bundled_index.html` with full incremental Cargo rebuild tracking.
fn bundle_modular_ui(manifest_dir: &std::path::Path, out_dir: &std::path::Path) {
    let ui_dir = manifest_dir.join("src").join("ui");
    let template_path = ui_dir.join("template.html");
    println!("cargo:rerun-if-changed={}", template_path.display());
    println!("cargo:rerun-if-changed={}", ui_dir.join("styles").display());
    println!("cargo:rerun-if-changed={}", ui_dir.join("js").display());

    let template = std::fs::read_to_string(&template_path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", template_path.display()));

    let read_sorted_dir = |sub: &str, ext: &str| -> String {
        let dir = ui_dir.join(sub);
        let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
            .unwrap_or_else(|e| panic!("failed to read dir {}: {e}", dir.display()))
            .filter_map(|e| e.ok().map(|x| x.path()))
            .filter(|p| p.extension().and_then(|s| s.to_str()) == Some(ext))
            .collect();
        files.sort();
        assert!(!files.is_empty(), "no .{ext} files found in {}", dir.display());
        let mut out = String::new();
        for f in files {
            println!("cargo:rerun-if-changed={}", f.display());
            let body = std::fs::read_to_string(&f)
                .unwrap_or_else(|e| panic!("failed to read {}: {e}", f.display()));
            out.push_str(&body);
        }
        out
    };

    let css = read_sorted_dir("styles", "css");
    let js = read_sorted_dir("js", "js");
    assert!(
        template.contains("/*__NODEDECK_CSS__*/\n"),
        "template.html missing /*__NODEDECK_CSS__*/ marker"
    );
    assert!(
        template.contains("/*__NODEDECK_JS__*/\n"),
        "template.html missing /*__NODEDECK_JS__*/ marker"
    );
    let bundled = template
        .replace("/*__NODEDECK_CSS__*/\n", &css)
        .replace("/*__NODEDECK_JS__*/\n", &js);
    std::fs::write(out_dir.join("bundled_index.html"), bundled)
        .expect("failed to write bundled_index.html");
}
