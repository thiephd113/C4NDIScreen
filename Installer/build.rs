// Nhúng file IPA vào exe nếu có biến môi trường C4_EMBED_IPA (dùng trong GitHub Actions).
use std::{env, fs, path::PathBuf};

fn main() {
    let out = PathBuf::from(env::var("OUT_DIR").unwrap()).join("embedded.ipa");
    println!("cargo:rerun-if-env-changed=C4_EMBED_IPA");
    match env::var("C4_EMBED_IPA") {
        Ok(p) if !p.is_empty() => {
            println!("cargo:rerun-if-changed={p}");
            fs::copy(&p, &out).expect("Không copy được IPA để nhúng");
        }
        _ => {
            fs::write(&out, []).unwrap();
        }
    }
}
