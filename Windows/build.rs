use std::path::{Path, PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=../Sources/Resonant/WebUIBundle/index.html");
    println!("cargo:rerun-if-changed=assets/indicator.html");
    println!("cargo:rerun-if-changed=assets/resonant.ico");
    println!("cargo:rerun-if-changed=assets/app.manifest");
    println!("cargo:rerun-if-env-changed=RESONANT_POSTHOG_API_KEY");
    println!("cargo:rerun-if-env-changed=RESONANT_POSTHOG_HOST");
    println!("cargo:rerun-if-env-changed=RESONANT_BUILD_NUMBER");

    // Embed Windows manifest + application icon when present on disk.
    let has_ico = Path::new("assets/resonant.ico").exists();
    let has_manifest = Path::new("assets/app.manifest").exists();
    if has_ico || has_manifest {
        let mut res = winresource::WindowsResource::new();
        res.set("ProductName", "Resonant");
        res.set("FileDescription", "Resonant");
        res.set("CompanyName", "Resonant");
        res.set("OriginalFilename", "resonant.exe");
        res.set("InternalName", "resonant");
        res.set("LegalCopyright", "Copyright © Resonant");
        if has_ico {
            res.set_icon("assets/resonant.ico");
        }
        if has_manifest {
            res.set_manifest_file("assets/app.manifest");
        }
        if let Err(err) = res.compile() {
            println!("cargo:warning=winresource compile skipped: {err}");
        }
    }

    // Ensure DirectML.dll from ort's cache is copied alongside target/debug & target/release executables.
    if let Some(dml_src) = find_directml_dll() {
        if let Some(target_dir) = cargo_target_profile_dir() {
            let _ = std::fs::create_dir_all(&target_dir);
            let dst = target_dir.join("DirectML.dll");
            let should_copy = match (std::fs::metadata(&dml_src), std::fs::metadata(&dst)) {
                (Ok(s), Ok(d)) => s.len() != d.len(),
                _ => true,
            };
            if should_copy {
                let _ = std::fs::copy(&dml_src, &dst);
            }
            let deps_dir = target_dir.join("deps");
            if deps_dir.exists() {
                let deps_dst = deps_dir.join("DirectML.dll");
                let _ = std::fs::copy(&dml_src, &deps_dst);
            }
        }
    }
}

fn find_directml_dll() -> Option<PathBuf> {
    let local = std::env::var_os("LOCALAPPDATA")?;
    let base = PathBuf::from(local).join("ort.pyke.io").join("dfbin").join("x86_64-pc-windows-msvc");
    let entries = std::fs::read_dir(base).ok()?;
    for entry in entries.flatten() {
        let candidate = entry.path().join("DirectML.dll");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

fn cargo_target_profile_dir() -> Option<PathBuf> {
    let out_dir = PathBuf::from(std::env::var_os("OUT_DIR")?);
    // OUT_DIR looks like target/<profile>/build/<pkg>-<hash>/out
    out_dir.ancestors().nth(3).map(Path::to_path_buf)
}
