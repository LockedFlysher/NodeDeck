use std::path::PathBuf;

fn main() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target_os != "windows" {
        return;
    }

    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let root = manifest_dir.parent().unwrap().parent().unwrap();
    let assets_dir = root.join("windows").join("assets");
    let rc_file = assets_dir.join("nodedeck_mesh_daemon.rc");

    println!("cargo:rerun-if-changed={}", rc_file.display());
    println!("cargo:rerun-if-changed={}", assets_dir.join("nodedeck.manifest").display());
    println!("cargo:rerun-if-changed={}", assets_dir.join("nodedeck.ico").display());

    let res_obj = out_dir.join("nodedeck_mesh_daemon_res.o");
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
        .expect("Failed to invoke windres for nodedeck_mesh_daemon.rc");
    assert!(status.success(), "windres failed compiling nodedeck_mesh_daemon.rc");
    println!("cargo:rustc-link-arg-bin=nodedeck-mesh-daemon={}", res_obj.display());
}
