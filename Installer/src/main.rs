//! C4NDI-Installer.exe — cài C4 NDI Screen lên iPhone bằng Apple ID miễn phí.
//! Đăng nhập Apple ID (có 2FA) → đăng ký App ID cho app + extension + App Group → ký → cài qua USB.
//! Dựa trên thư viện isideload (MIT) — https://github.com/nab138/isideload

use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection, UsbmuxdDevice};
use isideload::{
    anisette::remote_v3::RemoteV3AnisetteProvider,
    auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::{certificates::DevelopmentCertificate, developer_session::DeveloperSession},
    sideload::{SideloaderBuilder, TeamSelection, builder::MaxCertsBehavior},
    util::{callbacks::ExtensionsBehaviorCallbackBox, keyring_storage::KeyringStorage},
};
use rootcause::Report;

/// IPA được nhúng sẵn lúc build (rỗng nếu không nhúng)
static EMBEDDED_IPA: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/embedded.ipa"));

const APP_NAME: &str = "C4 NDI Screen";
const KEYRING_SERVICE: &str = "C4NDI-Installer";
const KEYRING_USER: &str = "apple-account";

#[tokio::main]
async fn main() {
    let code = match run().await {
        Ok(()) => 0,
        Err(msg) => {
            println!();
            println!("  ✗ LỖI: {msg}");
            1
        }
    };
    println!();
    pause("Bấm Enter để đóng cửa sổ...");
    std::process::exit(code);
}

async fn run() -> Result<(), String> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let _ = isideload::init();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::INFO)
        .without_time()
        .with_target(false)
        .finish();
    let _ = tracing::subscriber::set_global_default(subscriber);

    if std::env::args().any(|a| a == "--quen") {
        forget_credentials();
        println!("  ✓ Đã xoá Apple ID đã lưu.");
    }

    println!("==================================================");
    println!("   {APP_NAME} — Cài app lên iPhone (v{})", env!("CARGO_PKG_VERSION"));
    println!("==================================================");

    // 1. File IPA
    step(1, "Chuẩn bị file app");
    let ipa = resolve_ipa()?;
    ok(&format!("{}", ipa.display()));

    // 2. iPhone
    step(2, "Kết nối iPhone");
    let device = wait_for_device().await?;
    ok(&format!("Đã thấy iPhone (UDID {})", device.udid));
    let provider = device.to_provider(
        UsbmuxdAddr::from_env_var().map_err(|e| format!("usbmuxd: {e:?}"))?,
        "c4ndi-installer",
    );

    // 3. Apple ID
    step(3, "Đăng nhập Apple ID");
    let (email, mut account) = login_loop().await?;
    ok(&format!("Đã đăng nhập {}", mask_email(&email)));

    let dev_session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| format!("Không tạo được phiên developer: {e}"))?;

    // 4. Ký + cài
    step(4, "Ký và cài app lên iPhone (1–3 phút)");
    let mut sideloader = SideloaderBuilder::<_, ExtensionsBehaviorCallbackBox>::new(dev_session, email.clone())
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Prompt(|certs: Vec<DevelopmentCertificate>| {
            std::future::ready(choose_certs_to_revoke(certs))
        }))
        .storage(Box::new(KeyringStorage::new(KEYRING_SERVICE.to_string())))
        .machine_name("C4NDI-Windows".to_string())
        .build();

    let progress = |p: f32| {
        let pct = (p * 100.0).round() as u32;
        print!("\r  … tiến độ ký: {pct:>3}%   ");
        let _ = io::stdout().flush();
        std::future::ready(())
    };

    sideloader
        .install_app(&provider, ipa, false, Some(progress), None)
        .await
        .map_err(|e| explain_install_error(&format!("{e}")))?;

    println!();
    ok(&format!("Đã cài xong {APP_NAME}!"));
    println!();
    println!("  Lần đầu trên iPhone:");
    println!("   • Cài đặt › Quyền riêng tư & Bảo mật › Chế độ nhà phát triển: BẬT (máy sẽ khởi động lại).");
    println!("   • Cài đặt › Cài đặt chung › Quản lý VPN & Thiết bị › chọn {} › Tin cậy.", mask_email(&email));
    println!();
    println!("  Apple ID miễn phí: app hết hạn sau 7 ngày → chỉ cần cắm iPhone và chạy lại file này.");
    Ok(())
}

// ------------------------------------------------------------------ IPA

fn resolve_ipa() -> Result<PathBuf, String> {
    // a) Kéo-thả file .ipa vào exe
    if let Some(arg) = std::env::args().nth(1) {
        let p = PathBuf::from(arg);
        if p.is_file() {
            return Ok(p);
        }
    }
    // b) IPA nhúng sẵn trong exe
    if !EMBEDDED_IPA.is_empty() {
        let p = std::env::temp_dir().join("C4NDIScreen-embedded.ipa");
        std::fs::write(&p, EMBEDDED_IPA).map_err(|e| format!("Không ghi được file tạm: {e}"))?;
        return Ok(p);
    }
    // c) File .ipa mới nhất cạnh exe
    let dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."));
    let newest = std::fs::read_dir(&dir)
        .map_err(|e| e.to_string())?
        .filter_map(Result::ok)
        .filter(|e| e.path().extension().is_some_and(|x| x.eq_ignore_ascii_case("ipa")))
        .max_by_key(|e| e.metadata().and_then(|m| m.modified()).ok());
    newest
        .map(|e| e.path())
        .ok_or_else(|| "Không tìm thấy file .ipa. Đặt C4NDIScreen.ipa cạnh file exe, hoặc kéo-thả file .ipa vào exe.".into())
}

// ------------------------------------------------------------------ Thiết bị

async fn wait_for_device() -> Result<UsbmuxdDevice, String> {
    let mut asked_itunes = false;
    let mut said_plug = false;
    loop {
        match UsbmuxdConnection::default().await {
            Err(_) => {
                if asked_itunes {
                    tokio::time::sleep(Duration::from_secs(3)).await;
                    continue;
                }
                asked_itunes = true;
                warn("Không kết nối được dịch vụ Apple Mobile Device (cần iTunes bản của Apple, KHÔNG phải bản Microsoft Store).");
                install_itunes();
            }
            Ok(mut conn) => {
                let devs = conn.get_devices().await.map_err(|e| format!("usbmuxd: {e:?}"))?;
                let mut usb: Vec<UsbmuxdDevice> = devs;
                match usb.len() {
                    0 => {
                        if !said_plug {
                            println!("  … Cắm iPhone bằng cáp, mở khoá màn hình, bấm \"Tin cậy\" nếu iPhone hỏi. Đang chờ...");
                            said_plug = true;
                        }
                        tokio::time::sleep(Duration::from_secs(2)).await;
                    }
                    1 => return Ok(usb.remove(0)),
                    n => {
                        println!("  Có {n} thiết bị đang cắm:");
                        for (i, d) in usb.iter().enumerate() {
                            println!("   {}) UDID {}", i + 1, d.udid);
                        }
                        let pick = ask("  Chọn số thứ tự: ").parse::<usize>().unwrap_or(1).clamp(1, n);
                        return Ok(usb.remove(pick - 1));
                    }
                }
            }
        }
    }
}

fn install_itunes() {
    #[cfg(windows)]
    {
        let ans = ask("  Tự cài iTunes bằng winget ngay bây giờ? (Y/n): ");
        if ans.is_empty() || ans.eq_ignore_ascii_case("y") {
            let status = std::process::Command::new("winget")
                .args(["install", "--id", "Apple.iTunes", "-e", "--accept-package-agreements", "--accept-source-agreements"])
                .status();
            if status.map(|s| s.success()).unwrap_or(false) {
                ok("Đã cài iTunes. Đang thử kết nối lại...");
                return;
            }
            warn("winget không chạy được. Mở trang tải iTunes...");
        }
        let _ = std::process::Command::new("cmd")
            .args(["/C", "start", "", "https://www.apple.com/itunes/download/win64"])
            .status();
        println!("  Cài iTunes xong, tool sẽ tự kết nối lại...");
    }
    #[cfg(not(windows))]
    println!("  (Linux/macOS: cần usbmuxd đang chạy)");
}

// ------------------------------------------------------------------ Apple ID

fn load_credentials() -> Option<(String, String)> {
    let entry = keyring::Entry::new(KEYRING_SERVICE, KEYRING_USER).ok()?;
    let s = entry.get_password().ok()?;
    let (e, p) = s.split_once('\n')?;
    Some((e.to_string(), p.to_string()))
}

fn save_credentials(email: &str, password: &str) {
    if let Ok(entry) = keyring::Entry::new(KEYRING_SERVICE, KEYRING_USER) {
        let _ = entry.set_password(&format!("{email}\n{password}"));
    }
}

fn forget_credentials() {
    if let Ok(entry) = keyring::Entry::new(KEYRING_SERVICE, KEYRING_USER) {
        let _ = entry.delete_credential();
    }
}

async fn login_loop() -> Result<(String, AppleAccount), String> {
    for attempt in 0..3 {
        let (email, password, from_store) = match load_credentials() {
            Some((e, p)) if attempt == 0 => {
                println!("  Dùng Apple ID đã lưu: {} (xoá bằng cách chạy exe với tham số --quen)", mask_email(&e));
                (e, p, true)
            }
            _ => {
                let e = ask("  Apple ID (email): ");
                let p = rpassword::prompt_password("  Mật khẩu (không hiện khi gõ): ").map_err(|e| e.to_string())?;
                (e, p, false)
            }
        };
        if email.is_empty() || password.is_empty() {
            warn("Chưa nhập Apple ID / mật khẩu.");
            continue;
        }

        let anisette = RemoteV3AnisetteProvider::default_provider()
            .map_err(|e| format!("Anisette: {e}"))?
            .set_serial_number("2".to_string());

        let result = AppleAccount::builder(&email)
            .anisette_provider(anisette)
            .login(&password, |p: TwoFactorCallbackParams| std::future::ready(two_factor(p)))
            .await;

        match result {
            Ok(acc) => {
                if !from_store {
                    let ans = ask("  Lưu Apple ID vào Windows Credential Manager để lần sau khỏi nhập? (Y/n): ");
                    if ans.is_empty() || ans.eq_ignore_ascii_case("y") {
                        save_credentials(&email, &password);
                    }
                }
                return Ok((email, acc));
            }
            Err(e) => {
                warn(&format!("Đăng nhập thất bại: {e}"));
                if from_store {
                    forget_credentials();
                }
            }
        }
    }
    Err("Đăng nhập Apple ID thất bại 3 lần.".into())
}

fn two_factor(params: TwoFactorCallbackParams) -> Result<TwoFactorCallbackResponse, Report> {
    if let Some(err) = &params.last_error {
        warn(err);
    }
    if params.sms && !params.unknown {
        let to = params
            .numbers
            .iter()
            .find(|n| Some(n.id) == params.selected_number_id)
            .map(|n| n.number_with_dial_code.clone())
            .unwrap_or_else(|| "số điện thoại".into());
        println!("  Mã xác thực 2 bước đã gửi qua SMS tới {to}.");
    } else if !params.unknown {
        println!("  Mã xác thực 2 bước đã gửi tới iPhone/Mac của bạn (bấm Cho phép để xem mã).");
    }
    let others: Vec<_> = params
        .numbers
        .iter()
        .filter(|n| Some(n.id) != params.selected_number_id)
        .collect();
    if !others.is_empty() {
        println!("  Gõ p<ID> để nhận mã qua SMS số khác:");
        for n in &others {
            println!("    p{}: {}", n.id, n.number_with_dial_code);
        }
    }
    println!("  Gõ d = gửi mã tới thiết bị, r = gửi lại mã.");
    let code = ask("  Nhập mã 6 số: ");
    let c = code.trim();
    if let Some(id) = c.strip_prefix('p').and_then(|s| s.parse::<u32>().ok()) {
        return Ok(TwoFactorCallbackResponse::SendSms(id));
    }
    Ok(match c {
        "d" => TwoFactorCallbackResponse::SendToDevices,
        "r" if !params.unknown => TwoFactorCallbackResponse::ResendCode,
        "" => TwoFactorCallbackResponse::Abort,
        _ => TwoFactorCallbackResponse::SubmitCode(c.to_string()),
    })
}

fn choose_certs_to_revoke(certs: Vec<DevelopmentCertificate>) -> Result<Option<Vec<String>>, Report> {
    println!();
    warn("Apple ID miễn phí chỉ được 2 chứng chỉ ký. Cần thu hồi 1 cái để tạo chứng chỉ mới.");
    println!("  (App khác đã ký bằng chứng chỉ bị thu hồi — ví dụ cài qua Sideloadly/AltStore — sẽ ngừng mở được.)");
    for (i, c) in certs.iter().enumerate() {
        println!(
            "   {}) {} — máy: {}",
            i + 1,
            c.name.as_deref().unwrap_or("<không tên>"),
            c.machine_name.as_deref().unwrap_or("?")
        );
    }
    let input = ask("  Nhập số cần thu hồi (vd: 1 hoặc 1,2; Enter để huỷ): ");
    let picks: Vec<String> = input
        .split(',')
        .filter_map(|s| s.trim().parse::<usize>().ok())
        .filter(|&n| n >= 1 && n <= certs.len())
        .map(|n| certs[n - 1].serial_number.clone().unwrap_or_default())
        .collect();
    Ok(if picks.is_empty() { None } else { Some(picks) })
}

fn explain_install_error(e: &str) -> String {
    let lower = e.to_lowercase();
    let hint = if lower.contains("developer mode") || lower.contains("devmode") {
        "\n  → Bật Chế độ nhà phát triển trên iPhone rồi chạy lại."
    } else if lower.contains("maximum") && lower.contains("app") {
        "\n  → Apple ID miễn phí chỉ cho 3 app sideload cùng lúc: gỡ bớt app sideload khác trên iPhone."
    } else if lower.contains("app id") || lower.contains("identifier") {
        "\n  → Apple ID miễn phí giới hạn 10 App ID mỗi 7 ngày. Đợi vài ngày hoặc dùng Apple ID khác."
    } else if lower.contains("pair") || lower.contains("trust") {
        "\n  → Mở khoá iPhone và bấm \"Tin cậy máy tính này\", rồi chạy lại."
    } else {
        ""
    };
    format!("Cài app thất bại:\n{e}{hint}")
}

// ------------------------------------------------------------------ Tiện ích console

fn step(n: u32, t: &str) {
    println!();
    println!("[{n}] {t}");
}
fn ok(t: &str) {
    println!("  ✓ {t}");
}
fn warn(t: &str) {
    println!("  ! {t}");
}
fn ask(prompt: &str) -> String {
    print!("{prompt}");
    let _ = io::stdout().flush();
    let mut s = String::new();
    let _ = io::stdin().read_line(&mut s);
    s.trim().to_string()
}
fn pause(prompt: &str) {
    let _ = ask(prompt);
}
fn mask_email(e: &str) -> String {
    match e.split_once('@') {
        Some((u, d)) if u.len() > 2 => format!("{}***@{}", &u[..2], d),
        _ => e.to_string(),
    }
}
