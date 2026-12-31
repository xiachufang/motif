//! Copy the frontend build product into `static/` so `rust-embed` can
//! include it in the motifd binary.

use std::path::Path;

fn main() {
    build_desktop();
    println!("cargo:rerun-if-changed=../../apps/flutter/build/web");
    println!("cargo:rerun-if-changed=../../apps/flutter/web");
    println!("cargo:rerun-if-changed=../../apps/flutter/lib");

    let crate_root = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let static_dir = Path::new(&crate_root).join("static");
    let _ = std::fs::create_dir_all(&static_dir);

    if static_dir.is_dir() {
        for ent in std::fs::read_dir(&static_dir)
            .into_iter()
            .flatten()
            .flatten()
        {
            let _ = if ent.path().is_dir() {
                std::fs::remove_dir_all(ent.path())
            } else {
                std::fs::remove_file(ent.path())
            };
        }
    }

    let flutter_dir = Path::new(&crate_root)
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("apps")
        .join("flutter");
    let dist = flutter_dir.join("build").join("web");

    if dist.is_dir() {
        copy_tree(&dist, &static_dir);
    } else {
        let placeholder = b"<!doctype html><meta charset=utf-8><title>motif</title>\
            <h1>motif</h1><p>frontend not built. \
            Run <code>flutter build web --wasm</code> from <code>apps/flutter</code>, \
            then rebuild <code>motifd</code>.</p>";
        std::fs::write(static_dir.join("index.html"), placeholder).unwrap();
    }
}

fn copy_tree(src: &Path, dst: &Path) {
    if let Ok(entries) = std::fs::read_dir(src) {
        for ent in entries.flatten() {
            let path = ent.path();
            let name = ent.file_name();
            let n = name.to_string_lossy();
            if n == "node_modules" || n == ".git" || n.starts_with('.') {
                continue;
            }
            let target = dst.join(name);
            if path.is_dir() {
                std::fs::create_dir_all(&target).ok();
                copy_tree(&path, &target);
            } else if path.is_file() {
                std::fs::copy(&path, &target).ok();
            }
        }
    }
}

// Keep the Apple adapter out of non-macOS and headless builds.
fn build_desktop() {
    if std::env::var_os("CARGO_FEATURE_SCREEN_CAPTURE").is_none()
        || std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos")
    {
        return;
    }
    use std::process::Command;
    println!("cargo:rerun-if-changed=src/desktop.m");
    println!("cargo:rerun-if-changed=src/virtual_display.h");
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    let arch = match std::env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        _ => panic!("unsupported Mac architecture"),
    };
    assert!(Command::new("xcrun")
        .args([
            "--sdk",
            "macosx",
            "clang",
            "-arch",
            arch,
            "-fobjc-arc",
            "-fblocks",
            "-O2",
            "-c",
            "src/desktop.m",
            "-o"
        ])
        .arg(out.join("desktop.o"))
        .status()
        .unwrap()
        .success());
    println!("cargo:rerun-if-changed=src/desktop_vision.h");
    println!("cargo:rerun-if-changed=src/desktop/tailvision/src");
    println!("cargo:rerun-if-changed=src/desktop/tailvision/include");
    let mut objects = vec![out.join("desktop.o")];
    for unit in [
        "session", "content", "hardware", "budget", "actuator", "feedback",
    ] {
        let object = out.join(format!("tailvision_{unit}.o"));
        assert!(Command::new("xcrun")
            .args([
                "--sdk",
                "macosx",
                "clang",
                "-arch",
                arch,
                "-O2",
                "-std=c11",
                "-ffp-contract=off",
                "-c"
            ])
            .arg(format!("src/desktop/tailvision/src/{unit}.c"))
            .arg("-o")
            .arg(&object)
            .status()
            .unwrap()
            .success());
        objects.push(object);
    }
    assert!(Command::new("ar")
        .arg("rcs")
        .arg(out.join("libmotifdesktop.a"))
        .args(objects)
        .status()
        .unwrap()
        .success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=motifdesktop");
    for f in [
        "AppKit",
        "Foundation",
        "CoreMedia",
        "CoreVideo",
        "VideoToolbox",
        "CoreGraphics",
        "ApplicationServices",
    ] {
        println!("cargo:rustc-link-lib=framework={f}");
    }
    println!("cargo:rustc-link-arg=-Wl,-weak_framework,ScreenCaptureKit");
}
