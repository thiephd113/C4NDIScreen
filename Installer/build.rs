// 1) Nhúng file IPA vào exe nếu có biến môi trường C4_EMBED_IPA (dùng trong GitHub Actions).
// 2) Gắn icon + thông tin file cho exe khi build cho Windows.
use std::{env, fs, path::PathBuf};

fn main() {
    let out = PathBuf::from(env::var("OUT_DIR").unwrap()).join("embedded.ipa");
    println!("cargo:rerun-if-env-changed=C4_EMBED_IPA");
    println!("cargo:rerun-if-changed=assets/app.ico");
    match env::var("C4_EMBED_IPA") {
        Ok(p) if !p.is_empty() => {
            println!("cargo:rerun-if-changed={p}");
            fs::copy(&p, &out).expect("Không copy được IPA để nhúng");
        }
        _ => {
            fs::write(&out, []).unwrap();
        }
    }

    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("assets/app.ico")
            .set("ProductName", "C4 NDI Screen Installer")
            .set("FileDescription", "C4 NDI Screen - Cài đặt lên iPhone")
            .set("CompanyName", "C4 Studio")
            .set("LegalCopyright", "C4 Studio");
        res.compile().expect("Không gắn được icon cho exe");
    }
}
