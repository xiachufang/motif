use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=go.mod");
    println!("cargo:rerun-if-changed=go.sum");
    println!("cargo:rerun-if-env-changed=GOTOOLCHAIN");

    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let mut go = Command::new("go");
    go.env("CGO_ENABLED", "1");
    if env::var("HOST").unwrap() != env::var("TARGET").unwrap() {
        let os = env::var("CARGO_CFG_TARGET_OS").unwrap();
        let os = if os == "macos" { "darwin" } else { &os };
        let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap();
        let arch = match arch.as_str() {
            "x86" => "386",
            "x86_64" => "amd64",
            "aarch64" => "arm64",
            arch => arch,
        };
        let compiler = cc::Build::new().cargo_metadata(false).get_compiler();
        // Keep target and SDK flags selected by cc for cross-compilation.
        let mut cc = compiler.path().as_os_str().to_owned();
        for arg in compiler.args() {
            cc.push(" ");
            cc.push(arg);
        }
        go.env("GOOS", os).env("GOARCH", arch).env("CC", cc);
        if env::var("TARGET").unwrap().starts_with("armv7") {
            go.env("GOARM", "7");
        }
    }

    let status = go
        .args(["build", "-mod=readonly", "-buildmode=c-archive", "-o"])
        .arg(out.join("libtailscale.a"))
        .arg("github.com/tailscale/libtailscale")
        .status()
        .expect("failed to start Go to build libtailscale");
    assert!(status.success(), "libtailscale build failed: {status}");

    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=tailscale");
    if env::var("CARGO_CFG_TARGET_VENDOR").unwrap() == "apple" {
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
        println!("cargo:rustc-link-lib=framework=Security");
    }
}
