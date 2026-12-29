fn main() {
    println!("cargo:rerun-if-changed=app.rc");
    println!("cargo:rerun-if-changed=Chernushka.ico");
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("app-res.o");
    let cmd = if cfg!(windows) {
        "windres"
    } else {
        "x86_64-w64-mingw32-windres"
    };
    assert!(std::process::Command::new(cmd)
        .args(["app.rc", "-O", "coff", "-o"])
        .arg(&out)
        .status()
        .unwrap()
        .success());
    println!("cargo:rustc-link-arg={}", out.display());
}
