//! C4NDI-Installer.exe — cài C4 NDI Screen lên iPhone bằng Apple ID miễn phí, có giao diện.
//! Đăng nhập Apple ID (2FA) → đăng ký App ID cho app + extension + App Group → ký → cài qua USB.
//! Dựa trên thư viện isideload (MIT) — https://github.com/nab138/isideload
#![cfg_attr(windows, windows_subsystem = "windows")]

use std::collections::HashMap;
use std::io;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use eframe::egui::{self, Color32, RichText, Vec2};
use idevice::IdeviceService;
use idevice::services::lockdown::LockdownClient;
use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection, UsbmuxdDevice};
use isideload::{
    anisette::remote_v3::RemoteV3AnisetteProvider,
    auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::{certificates::DevelopmentCertificate, developer_session::DeveloperSession},
    sideload::{SideloaderBuilder, TeamSelection, builder::MaxCertsBehavior},
    util::{callbacks::ExtensionsBehaviorCallbackBox, keyring_storage::KeyringStorage},
};
use rootcause::Report;
use tokio::sync::oneshot;

/// IPA được nhúng sẵn lúc build (rỗng nếu không nhúng)
static EMBEDDED_IPA: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/embedded.ipa"));

const APP_NAME: &str = "C4 NDI Screen";
const KEYRING_SERVICE: &str = "C4NDI-Installer";
const KEYRING_USER: &str = "apple-account";

/// Máy chủ anisette công khai (giả lập dữ liệu thiết bị Apple để đăng nhập), thử theo thứ tự
const ANISETTE_SERVERS: [&str; 5] = [
    "https://ani.iloader.app",
    "https://ani.sidestore.io",
    "https://ani.sidestore.app",
    "https://ani.sidestore.zip",
    "https://ani.846969.xyz",
];

/// Tên chứng chỉ theo tên máy tính, để khi thu hồi biết chứng chỉ của máy nào
fn machine_name() -> String {
    let n = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "Windows".into());
    let n: String = n.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(30).collect();
    format!("C4NDI-{}", if n.is_empty() { "Windows".to_string() } else { n })
}

const ACCENT: Color32 = Color32::from_rgb(0xC8, 0x10, 0x2E);
const OK_GREEN: Color32 = Color32::from_rgb(0x2E, 0x8B, 0x57);
const WARN_BG: Color32 = Color32::from_rgb(0xFF, 0xF4, 0xE5);
const MUTED: Color32 = Color32::from_rgb(0x6B, 0x72, 0x80);

// =============================================================== Mô hình dùng chung

enum Prompt {
    TwoFactor {
        info: String,
        error: Option<String>,
        numbers: Vec<(u32, String)>,
        can_resend: bool,
        /// Apple chưa gửi mã: phải chọn cách nhận mã trước khi nhập
        choose_method: bool,
        code: String,
        tx: Option<oneshot::Sender<TwoFactorCallbackResponse>>,
    },
    Certs {
        certs: Vec<(String, String, String)>, // tên, máy, serial
        picked: Vec<bool>,
        tx: Option<oneshot::Sender<Option<Vec<String>>>>,
    },
}

#[derive(Clone, PartialEq)]
enum Job {
    Idle,
    Running,
    Done,
    Failed(String),
}

#[derive(Clone)]
struct Dev {
    raw: UsbmuxdDevice,
    name: String,
}

struct Model {
    driver_ok: Option<bool>,
    devices: Vec<Dev>,
    job: Job,
    stage: String,
    progress: f32,
    prompt: Option<Prompt>,
    log: Vec<String>,
    installing_itunes: bool,
}

type Shared = Arc<Mutex<Model>>;

fn update(m: &Shared, ctx: &egui::Context, f: impl FnOnce(&mut Model)) {
    if let Ok(mut g) = m.lock() {
        f(&mut g);
    }
    ctx.request_repaint();
}

/// Ghi log của isideload vào khung "Chi tiết" và làm dòng trạng thái
struct LogWriter(Shared);
impl io::Write for LogWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let s = String::from_utf8_lossy(buf);
        if let Ok(mut g) = self.0.lock() {
            for line in s.lines().map(str::trim).filter(|l| !l.is_empty()) {
                g.log.push(line.to_string());
                if g.job == Job::Running {
                    g.stage = line.trim_start_matches("INFO").trim().chars().take(90).collect();
                }
            }
            let n = g.log.len();
            if n > 500 {
                g.log.drain(0..n - 500);
            }
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

// =============================================================== Lưu Apple ID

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
fn mask_email(e: &str) -> String {
    match e.split_once('@') {
        Some((u, d)) if u.chars().count() > 2 => format!("{}***@{}", u.chars().take(2).collect::<String>(), d),
        _ => e.to_string(),
    }
}

// =============================================================== Theo dõi thiết bị

async fn device_name(d: &UsbmuxdDevice) -> Option<String> {
    let addr = UsbmuxdAddr::from_env_var().ok()?;
    let p = d.to_provider(addr, "c4ndi-installer");
    let fut = async {
        let mut l = LockdownClient::connect(&p).await.ok()?;
        l.get_value(Some("DeviceName"), None).await.ok()?.as_string().map(|s| s.to_string())
    };
    tokio::time::timeout(Duration::from_secs(3), fut).await.ok().flatten()
}

async fn device_watcher(m: Shared, ctx: egui::Context) {
    let mut names: HashMap<String, String> = HashMap::new();
    loop {
        match UsbmuxdConnection::default().await {
            Err(_) => update(&m, &ctx, |g| {
                g.driver_ok = Some(false);
                g.devices.clear();
            }),
            Ok(mut conn) => {
                let list = conn.get_devices().await.unwrap_or_default();
                let mut devs = Vec::new();
                for d in list.into_iter().filter(|d| matches!(d.connection_type, Connection::Usb)) {
                    if !names.contains_key(&d.udid) {
                        if let Some(n) = device_name(&d).await {
                            names.insert(d.udid.clone(), n);
                        }
                    }
                    let name = names.get(&d.udid).cloned().unwrap_or_else(|| "iPhone/iPad".to_string());
                    devs.push(Dev { raw: d, name });
                }
                update(&m, &ctx, |g| {
                    g.driver_ok = Some(true);
                    g.installing_itunes = false;
                    g.devices = devs;
                });
            }
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

// =============================================================== Cài đặt

fn ask_2fa(m: &Shared, ctx: &egui::Context, p: TwoFactorCallbackParams) -> oneshot::Receiver<TwoFactorCallbackResponse> {
    let (tx, rx) = oneshot::channel();
    let info = if p.unknown {
        "Chọn cách nhận mã xác thực 2 bước của Apple:".to_string()
    } else if p.sms {
        let to = p
            .numbers
            .iter()
            .find(|n| Some(n.id) == p.selected_number_id)
            .map(|n| n.number_with_dial_code.clone())
            .unwrap_or_else(|| "số điện thoại".into());
        format!("Apple đã gửi mã 6 số qua SMS tới {to}.")
    } else {
        "Apple đã gửi mã 6 số tới iPhone/iPad/Mac đăng nhập cùng Apple ID.\nBấm \"Cho phép\" trên thiết bị đó để xem mã.".to_string()
    };
    let numbers = p
        .numbers
        .iter()
        .filter(|n| p.unknown || Some(n.id) != p.selected_number_id)
        .map(|n| (n.id, n.number_with_dial_code.clone()))
        .collect();
    update(m, ctx, |g| {
        g.prompt = Some(Prompt::TwoFactor {
            info,
            error: p.last_error.clone(),
            numbers,
            can_resend: !p.unknown,
            choose_method: p.unknown,
            code: String::new(),
            tx: Some(tx),
        })
    });
    rx
}

fn ask_certs(m: &Shared, ctx: &egui::Context, certs: Vec<DevelopmentCertificate>) -> oneshot::Receiver<Option<Vec<String>>> {
    let (tx, rx) = oneshot::channel();
    let list: Vec<(String, String, String)> = certs
        .iter()
        .map(|c| {
            (
                c.name.clone().unwrap_or_else(|| "<không tên>".into()),
                c.machine_name.clone().unwrap_or_else(|| "?".into()),
                c.serial_number.clone().unwrap_or_default(),
            )
        })
        .collect();
    let mut picked = vec![false; list.len()];
    if let Some(first) = picked.first_mut() {
        *first = true;
    }
    update(m, ctx, |g| g.prompt = Some(Prompt::Certs { certs: list, picked, tx: Some(tx) }));
    rx
}

/// Bỏ các dòng vị trí mã nguồn (…\\.rs:123) và ký tự khung của báo lỗi rootcause
fn clean_report(e: &str) -> String {
    let lines: Vec<String> = e
        .lines()
        .map(|l| l.trim().trim_start_matches(|c: char| "●•├└╰│─ ".contains(c)).trim().to_string())
        .filter(|l| !l.is_empty())
        .filter(|l| !(l.contains(".rs:") || l.contains(".cargo") || l.contains("registry")))
        .collect();
    let mut out: Vec<String> = vec![];
    for l in lines {
        if !out.contains(&l) {
            out.push(l);
        }
    }
    out.join("\n")
}

fn explain_error(e: &str) -> String {
    let cleaned = clean_report(e);
    let e = cleaned.as_str();
    let lower = e.to_lowercase();
    let hint = if lower.contains("anisette") {
        "Không kết nối được máy chủ xác thực. Kiểm tra Internet; tắt VPN, proxy hoặc phần mềm chặn quảng cáo/tường lửa đang chặn tool, rồi bấm Thử lại."
    } else if lower.contains("developer mode") || lower.contains("devmode") {
        "Bật Chế độ nhà phát triển trên iPhone (Cài đặt › Quyền riêng tư & Bảo mật) rồi thử lại."
    } else if lower.contains("maximum") && lower.contains("app") {
        "Apple ID miễn phí chỉ cho 3 app tự cài cùng lúc: gỡ bớt app tự cài khác trên iPhone."
    } else if lower.contains("app id") || lower.contains("identifier") {
        "Apple ID miễn phí giới hạn 10 App ID mỗi 7 ngày. Đợi vài ngày hoặc dùng Apple ID khác."
    } else if lower.contains("pair") || lower.contains("trust") {
        "Mở khoá iPhone và bấm \"Tin cậy máy tính này\", rồi thử lại."
    } else if lower.contains("2fa") || lower.contains("code") || lower.contains("method") {
        "Xác thực 2 bước chưa thành công. Bấm Thử lại, chọn cách nhận mã (thiết bị hoặc SMS) rồi nhập đúng mã 6 số mới nhất."
    } else if lower.contains("password") || lower.contains("credential") || lower.contains("401") || lower.contains("-20101") {
        "Kiểm tra lại email và mật khẩu Apple ID."
    } else {
        ""
    };
    if hint.is_empty() { e.to_string() } else { format!("{hint}\n\nChi tiết: {e}") }
}

#[allow(clippy::too_many_arguments)]
async fn install_job(
    m: Shared,
    ctx: egui::Context,
    email: String,
    password: String,
    remember: bool,
    from_saved: bool,
    dev: UsbmuxdDevice,
    ipa: PathBuf,
) {
    update(&m, &ctx, |g| {
        g.job = Job::Running;
        g.stage = "Đang đăng nhập Apple ID…".into();
        g.progress = 0.0;
    });

    let result: Result<(), String> = async {
        // Thử lần lượt các máy chủ anisette (máy chủ đầu lỗi thì chuyển máy chủ dự phòng)
        let mut account: Option<AppleAccount> = None;
        let mut last_err = String::new();
        for (i, url) in ANISETTE_SERVERS.iter().enumerate() {
            update(&m, &ctx, |g| {
                g.stage = if i == 0 {
                    "Đang đăng nhập Apple ID…".into()
                } else {
                    format!("Đang đăng nhập Apple ID… (máy chủ dự phòng {i})")
                }
            });
            let anisette = RemoteV3AnisetteProvider::default_provider()
                .map_err(|e| format!("Không khởi tạo được anisette: {e}"))?
                .set_url(url)
                .set_serial_number("2".to_string());
            let (m2, c2) = (m.clone(), ctx.clone());
            let res = AppleAccount::builder(&email)
                .anisette_provider(anisette)
                .login(&password, move |p: TwoFactorCallbackParams| {
                    let rx = ask_2fa(&m2, &c2, p);
                    async move { Ok::<_, Report>(rx.await.unwrap_or(TwoFactorCallbackResponse::Abort)) }
                })
                .await;
            match res {
                Ok(a) => {
                    account = Some(a);
                    break;
                }
                Err(e) => {
                    let msg = format!("{e}");
                    if msg.to_lowercase().contains("anisette") {
                        tracing::warn!("Máy chủ {url} lỗi, thử máy chủ khác");
                        last_err = msg;
                        continue;
                    }
                    if from_saved {
                        forget_credentials();
                    }
                    return Err(format!("Đăng nhập Apple ID thất bại: {msg}"));
                }
            }
        }
        let mut account = account.ok_or_else(|| {
            format!("Không kết nối được máy chủ xác thực (anisette) nào: {last_err}")
        })?;

        if remember && !from_saved {
            save_credentials(&email, &password);
        }

        update(&m, &ctx, |g| g.stage = "Đang chuẩn bị chứng chỉ ký…".into());
        let dev_session = DeveloperSession::from_account(&mut account)
            .await
            .map_err(|e| format!("Không tạo được phiên developer: {e}"))?;

        let (m3, c3) = (m.clone(), ctx.clone());
        let mut sideloader = SideloaderBuilder::<_, ExtensionsBehaviorCallbackBox>::new(dev_session, email.clone())
            .team_selection(TeamSelection::First)
            .max_certs_behavior(MaxCertsBehavior::Prompt(move |certs: Vec<DevelopmentCertificate>| {
                let rx = ask_certs(&m3, &c3, certs);
                async move { Ok::<_, Report>(rx.await.unwrap_or(None)) }
            }))
            .storage(Box::new(KeyringStorage::new(KEYRING_SERVICE.to_string())))
            .machine_name(machine_name())
            .build();

        let (m4, c4) = (m.clone(), ctx.clone());
        let progress = move |p: f32| {
            update(&m4, &c4, |g| g.progress = p.clamp(0.0, 1.0));
            std::future::ready(())
        };

        let addr = UsbmuxdAddr::from_env_var().map_err(|e| format!("usbmuxd: {e:?}"))?;
        let provider = dev.to_provider(addr, "c4ndi-installer");
        update(&m, &ctx, |g| g.stage = "Đang ký và cài app lên iPhone…".into());
        sideloader
            .install_app(&provider, ipa, false, Some(progress), None)
            .await
            .map_err(|e| format!("{e}"))?;
        Ok(())
    }
    .await;

    update(&m, &ctx, |g| {
        g.prompt = None;
        g.job = match result {
            Ok(()) => Job::Done,
            Err(e) => Job::Failed(explain_error(&e)),
        };
    });
}

// =============================================================== Giao diện

struct App {
    m: Shared,
    rt: tokio::runtime::Runtime,
    email: String,
    password: String,
    remember: bool,
    saved: Option<(String, String)>,
    use_saved: bool,
    selected: usize,
    custom_ipa: Option<PathBuf>,
    show_log: bool,
    ctx: egui::Context,
    logo: Option<egui::TextureHandle>,
}

impl App {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        setup_fonts(&cc.egui_ctx);
        cc.egui_ctx.set_theme(egui::Theme::Light);
        cc.egui_ctx.all_styles_mut(|style| {
            style.spacing.item_spacing = Vec2::new(8.0, 8.0);
            style.spacing.button_padding = Vec2::new(12.0, 6.0);
            style.visuals.selection.bg_fill = ACCENT;
            style.visuals.extreme_bg_color = Color32::from_rgb(0xE6, 0xE8, 0xEB);
        });

        let m: Shared = Arc::new(Mutex::new(Model {
            driver_ok: None,
            devices: vec![],
            job: Job::Idle,
            stage: String::new(),
            progress: 0.0,
            prompt: None,
            log: vec![],
            installing_itunes: false,
        }));

        let lw = m.clone();
        let subscriber = tracing_subscriber::fmt()
            .with_max_level(tracing::Level::INFO)
            .without_time()
            .with_target(false)
            .with_ansi(false)
            .with_writer(move || LogWriter(lw.clone()))
            .finish();
        let _ = tracing::subscriber::set_global_default(subscriber);

        let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("tokio");
        let demo = std::env::var("C4_DEMO").unwrap_or_default();
        if demo.is_empty() {
            rt.spawn(device_watcher(m.clone(), cc.egui_ctx.clone()));
        } else {
            demo_state(&m, &demo);
        }

        let saved = if demo.is_empty() { load_credentials() } else { None };
        let custom_ipa = std::env::args().nth(1).map(PathBuf::from).filter(|p| p.is_file());
        let (email, password) = if demo.is_empty() { (String::new(), String::new()) } else { ("nhanvien.c4@icloud.com".to_string(), "demo-password".to_string()) };
        Self {
            m,
            rt,
            email,
            password,
            remember: true,
            use_saved: saved.is_some(),
            saved,
            selected: 0,
            custom_ipa,
            show_log: false,
            ctx: cc.egui_ctx.clone(),
            logo: eframe::icon_data::from_png_bytes(include_bytes!("../assets/icon-256.png")).ok().map(|ic| {
                let img = egui::ColorImage::from_rgba_unmultiplied([ic.width as usize, ic.height as usize], &ic.rgba);
                cc.egui_ctx.load_texture("logo", img, egui::TextureOptions::LINEAR)
            }),
        }
    }

    fn ipa_path(&self) -> Result<PathBuf, String> {
        if let Some(p) = &self.custom_ipa {
            return Ok(p.clone());
        }
        if EMBEDDED_IPA.is_empty() {
            return Err("Bản tool này không có sẵn app. Hãy chọn file .ipa.".into());
        }
        let p = std::env::temp_dir().join("C4NDIScreen-embedded.ipa");
        std::fs::write(&p, EMBEDDED_IPA).map_err(|e| format!("Không ghi được file tạm: {e}"))?;
        Ok(p)
    }

    fn start_install(&mut self, dev: UsbmuxdDevice) {
        let (email, password, from_saved) = match (&self.saved, self.use_saved) {
            (Some((e, p)), true) => (e.clone(), p.clone(), true),
            _ => (self.email.trim().to_string(), self.password.clone(), false),
        };
        let ipa = match self.ipa_path() {
            Ok(p) => p,
            Err(e) => {
                if let Ok(mut g) = self.m.lock() {
                    g.job = Job::Failed(e);
                }
                return;
            }
        };
        self.rt.spawn(install_job(self.m.clone(), self.ctx.clone(), email, password, self.remember, from_saved, dev, ipa));
    }
}

fn setup_fonts(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let default_prop = fonts.families.get(&egui::FontFamily::Proportional).cloned().unwrap_or_default();
    // (tên, đường dẫn, là chữ đậm?) — font đầu tiên tìm thấy cho mỗi loại sẽ được dùng
    let candidates = [
        ("ui", r"C:\Windows\Fonts\segoeui.ttf", false),
        ("ui-bold", r"C:\Windows\Fonts\segoeuib.ttf", true),
        ("ui-sym", r"C:\Windows\Fonts\seguisym.ttf", false),
        // Linux (chỉ để xem thử giao diện khi phát triển)
        ("ui", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", false),
        ("ui-bold", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", true),
    ];
    let mut regular: Vec<String> = vec![];
    let mut bold: Vec<String> = vec![];
    for (name, path, is_bold) in candidates {
        if fonts.font_data.contains_key(name) {
            continue;
        }
        if let Ok(bytes) = std::fs::read(path) {
            fonts.font_data.insert(name.to_string(), Arc::new(egui::FontData::from_owned(bytes)));
            if is_bold { bold.push(name.to_string()) } else { regular.push(name.to_string()) }
        }
    }
    let mut prop = regular.clone();
    prop.extend(default_prop.iter().cloned());
    fonts.families.insert(egui::FontFamily::Proportional, prop.clone());
    let mut b = bold;
    b.extend(prop);
    fonts.families.insert(egui::FontFamily::Name("bold".into()), b);
    ctx.set_fonts(fonts);
}


/// Trạng thái giả để chụp màn hình giao diện khi phát triển (biến môi trường C4_DEMO)
fn demo_state(m: &Shared, demo: &str) {
    let mut g = m.lock().unwrap();
    g.driver_ok = Some(demo != "nodriver" && demo != "checking");
    if demo == "checking" { g.driver_ok = None; }
    if !matches!(demo, "nodriver" | "checking" | "nodevice") {
        g.devices = vec![Dev {
            raw: UsbmuxdDevice { connection_type: Connection::Usb, udid: "00008110-001A2B3C4D5E6F70".into(), device_id: 1 },
            name: "iPhone của Thiệp".into(),
        }];
    }
    match demo {
        "running" => { g.job = Job::Running; g.stage = "Đang ký và cài app lên iPhone…".into(); g.progress = 0.62; }
        "done" => g.job = Job::Done,
        "failed" => g.job = Job::Failed(explain_error("Developer mode is not enabled on this device")),
        "2fa" => { g.job = Job::Running; g.stage = "Đang đăng nhập Apple ID…".into();
            g.prompt = Some(Prompt::TwoFactor { info: "Apple đã gửi mã 6 số tới iPhone/iPad/Mac đăng nhập cùng Apple ID.\nBấm \"Cho phép\" trên thiết bị đó để xem mã.".into(),
                error: None, numbers: vec![(1, "+84 •••• ••• 113".into())], can_resend: true, choose_method: false, code: String::new(), tx: None }); }
        "2fa-choose" => { g.job = Job::Running; g.stage = "Đang đăng nhập Apple ID…".into();
            g.prompt = Some(Prompt::TwoFactor { info: "Chọn cách nhận mã xác thực 2 bước của Apple:".into(),
                error: None, numbers: vec![(1, "+84 •••• ••• 113".into())], can_resend: false, choose_method: true, code: String::new(), tx: None }); }
        "certs" => { g.job = Job::Running;
            g.prompt = Some(Prompt::Certs { certs: vec![("Apple Development: thiephd113".into(), "Sideloadly".into(), "1".into()), ("Apple Development: thiephd113".into(), "C4NDI-Windows".into(), "2".into())], picked: vec![true, false], tx: None }); }
        _ => {}
    }
}

// --------------------------------------------------------------- Vẽ giao diện

fn bold(t: impl Into<String>, size: f32) -> RichText {
    RichText::new(t).size(size).family(egui::FontFamily::Name("bold".into()))
}

fn primary_button(ui: &mut egui::Ui, text: &str, enabled: bool) -> bool {
    let btn = egui::Button::new(bold(text, 16.0).color(Color32::WHITE))
        .fill(if enabled { ACCENT } else { Color32::from_gray(190) })
        .corner_radius(8.0)
        .min_size(Vec2::new(ui.available_width(), 44.0));
    ui.add_enabled(enabled, btn).clicked()
}

fn card(ui: &mut egui::Ui, add: impl FnOnce(&mut egui::Ui)) {
    egui::Frame::new()
        .fill(Color32::WHITE)
        .stroke(egui::Stroke::new(1.0, Color32::from_gray(220)))
        .corner_radius(10.0)
        .inner_margin(egui::Margin::same(16))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add(ui)
        });
}

fn field<'a>(text: &'a mut String, hint: &str, password: bool) -> egui::TextEdit<'a> {
    egui::TextEdit::singleline(text)
        .password(password)
        .hint_text(hint)
        .font(egui::FontId::proportional(15.0))
        .margin(egui::Margin::symmetric(10, 8))
        .background_color(Color32::from_rgb(0xF1, 0xF2, 0xF4))
        .desired_width(f32::INFINITY)
}

fn note(ui: &mut egui::Ui, text: &str) {
    egui::Frame::new()
        .fill(WARN_BG)
        .corner_radius(6.0)
        .inner_margin(egui::Margin::same(10))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.label(RichText::new(text).size(13.0));
        });
}

#[derive(PartialEq, Clone, Copy)]
enum StepState {
    Todo,
    Active,
    Done,
    Error,
}

fn steps_row(ui: &mut egui::Ui, states: [StepState; 4]) {
    let labels = ["Driver", "iPhone", "Apple ID", "Cài đặt"];
    ui.horizontal(|ui| {
        for (i, (l, st)) in labels.iter().zip(states).enumerate() {
            let (bg, fg, mark) = match st {
                StepState::Done => (OK_GREEN, Color32::WHITE, "✓".to_string()),
                StepState::Active => (ACCENT, Color32::WHITE, format!("{}", i + 1)),
                StepState::Error => (Color32::from_rgb(0xB0, 0x30, 0x30), Color32::WHITE, "!".to_string()),
                StepState::Todo => (Color32::from_gray(215), Color32::from_gray(90), format!("{}", i + 1)),
            };
            egui::Frame::new().fill(bg).corner_radius(12.0).inner_margin(egui::Margin::symmetric(10, 4)).show(ui, |ui| {
                ui.label(RichText::new(format!("{mark}  {l}")).color(fg).size(13.0));
            });
            if i < 3 {
                ui.label(RichText::new("—").color(Color32::from_gray(180)));
            }
        }
    });
}

impl eframe::App for App {
    fn ui(&mut self, root: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = &root.ctx().clone();
        // Kéo-thả file .ipa vào cửa sổ
        let dropped: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().map(|f| f.path().to_path_buf()).filter(|p| !p.as_os_str().is_empty()).collect());
        for p in dropped {
            if p.extension().is_some_and(|e| e.eq_ignore_ascii_case("ipa")) {
                self.custom_ipa = Some(p);
            }
        }

        let m = self.m.clone();
        let mut g = m.lock().unwrap();

        // Trạng thái các bước
        let driver = g.driver_ok;
        let has_dev = !g.devices.is_empty();
        let st = |i: usize| -> StepState {
            match (&g.job, i) {
                (Job::Done, _) => StepState::Done,
                (Job::Failed(_), 3) => StepState::Error,
                (Job::Running, 0 | 1) => StepState::Done,
                (Job::Running, 2) => if g.progress > 0.0 { StepState::Done } else { StepState::Active },
                (Job::Running, 3) => if g.progress > 0.0 { StepState::Active } else { StepState::Todo },
                (_, 0) => match driver { Some(true) => StepState::Done, Some(false) => StepState::Error, None => StepState::Active },
                (_, 1) => if driver != Some(true) { StepState::Todo } else if has_dev { StepState::Done } else { StepState::Active },
                (_, 2) => if has_dev { StepState::Active } else { StepState::Todo },
                _ => StepState::Todo,
            }
        };
        let states = [st(0), st(1), st(2), st(3)];

        egui::Panel::top("header")
            .frame(egui::Frame::new().fill(Color32::from_rgb(0x1F, 0x23, 0x29)).inner_margin(egui::Margin::symmetric(20, 16)))
            .show(root, |ui| {
                ui.horizontal(|ui| {
                    if let Some(tex) = &self.logo {
                        ui.add(egui::Image::new((tex.id(), Vec2::splat(64.0))));
                        ui.add_space(6.0);
                    }
                    ui.vertical(|ui| {
                        ui.label(RichText::new("C4 STUDIO").color(Color32::from_gray(170)).size(12.0));
                        ui.label(bold(APP_NAME, 24.0).color(Color32::WHITE));
                        ui.label(RichText::new("Cài app phát màn hình NDI / RTMP lên iPhone, iPad").color(Color32::from_gray(200)).size(14.0));
                    });
                });
            });

        egui::Panel::bottom("footer").show(root, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.toggle_value(&mut self.show_log, "Chi tiết kỹ thuật");
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(RichText::new(format!("v{}", env!("CARGO_PKG_VERSION"))).color(MUTED).size(12.0));
                });
            });
            if self.show_log {
                egui::ScrollArea::vertical().max_height(140.0).stick_to_bottom(true).show(ui, |ui| {
                    for l in &g.log {
                        ui.label(RichText::new(l).monospace().size(11.0));
                    }
                });
            }
            ui.add_space(4.0);
        });

        let mut start: Option<UsbmuxdDevice> = None;
        let mut reset_job = false;

        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(Color32::from_rgb(0xF4, 0xF5, 0xF7)).inner_margin(egui::Margin::same(20)))
            .show(root, |ui| {
                steps_row(ui, states);
                ui.add_space(10.0);

                match g.job.clone() {
                    Job::Done => card(ui, |ui| {
                        ui.label(bold("✓  Đã cài xong!", 22.0).color(OK_GREEN));
                        ui.add_space(6.0);
                        ui.label(RichText::new("Lần đầu cài, làm thêm 2 bước trên iPhone:").size(15.0));
                        ui.label("1.  Cài đặt › Quyền riêng tư & Bảo mật › Chế độ nhà phát triển → Bật → Khởi động lại → Bật.");
                        ui.label("2.  Cài đặt › Cài đặt chung › Quản lý VPN & Thiết bị → chọn Apple ID → Tin cậy.");
                        ui.add_space(6.0);
                        note(ui, "App dùng được 7 ngày. Hết hạn thì cắm iPhone, mở lại tool này và bấm Cài đặt (không mất cài đặt trong app).");
                        ui.add_space(10.0);
                        ui.horizontal(|ui| {
                            if ui.button("Cài cho máy khác").clicked() {
                                reset_job = true;
                            }
                            if ui.button("Đóng").clicked() {
                                ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                            }
                        });
                    }),
                    Job::Running => card(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.spinner();
                            ui.label(bold("Đang cài đặt…", 18.0));
                        });
                        ui.add_space(6.0);
                        ui.label(RichText::new(&g.stage).color(MUTED));
                        ui.add_space(6.0);
                        let bar = if g.progress > 0.0 {
                            egui::ProgressBar::new(g.progress)
                                .text(RichText::new(format!("{:.0}%", g.progress * 100.0)).color(Color32::WHITE).strong())
                        } else {
                            egui::ProgressBar::new(0.0).animate(true)
                        };
                        ui.add(bar.desired_width(ui.available_width()).desired_height(20.0).fill(ACCENT));
                        ui.add_space(8.0);
                        note(ui, "Giữ nguyên cáp và mở khoá iPhone cho tới khi xong (khoảng 1–3 phút).");
                    }),
                    Job::Failed(msg) => card(ui, |ui| {
                        ui.label(bold("Chưa cài được", 20.0).color(Color32::from_rgb(0xB0, 0x30, 0x30)));
                        ui.add_space(4.0);
                        egui::ScrollArea::vertical().max_height(180.0).show(ui, |ui| {
                            ui.label(msg);
                        });
                        ui.add_space(10.0);
                        if primary_button(ui, "Thử lại", true) {
                            reset_job = true;
                        }
                    }),
                    Job::Idle => self.idle_view(ui, &mut g, &mut start),
                }
            });

        // Hộp thoại 2FA / thu hồi chứng chỉ
        if let Some(prompt) = g.prompt.as_mut() {
            let mut close = false;
            egui::Modal::new(egui::Id::unique("prompt")).show(ctx, |ui| {
                ui.set_width(380.0);
                match prompt {
                    Prompt::TwoFactor { info, error, numbers, can_resend, choose_method, code, tx } => {
                        ui.label(bold("Xác thực 2 bước", 18.0));
                        ui.label(info.as_str());
                        if let Some(e) = error {
                            ui.label(RichText::new(clean_report(e)).color(ACCENT));
                        }
                        let mut answer: Option<TwoFactorCallbackResponse> = None;
                        if *choose_method {
                            // Apple chưa gửi mã: cho chọn kênh nhận
                            if primary_button(ui, "Gửi mã tới iPhone / iPad / Mac", true) {
                                answer = Some(TwoFactorCallbackResponse::SendToDevices);
                            }
                            for (id, num) in numbers.iter() {
                                let btn = egui::Button::new(RichText::new(format!("Gửi SMS tới {num}")).size(15.0))
                                    .min_size(Vec2::new(ui.available_width(), 38.0))
                                    .corner_radius(8.0);
                                if ui.add(btn).clicked() {
                                    answer = Some(TwoFactorCallbackResponse::SendSms(*id));
                                }
                            }
                            if ui.button("Huỷ").clicked() {
                                answer = Some(TwoFactorCallbackResponse::Abort);
                            }
                        } else {
                            let resp = ui.add(
                                egui::TextEdit::singleline(code)
                                    .hint_text("Mã 6 số")
                                    .font(egui::FontId::proportional(24.0))
                                    .margin(egui::Margin::symmetric(10, 8))
                                    .background_color(Color32::from_rgb(0xF1, 0xF2, 0xF4))
                                    .desired_width(f32::INFINITY),
                            );
                            resp.request_focus();
                            let digits: String = code.chars().filter(|c| c.is_ascii_digit()).take(6).collect();
                            let ready = digits.len() == 6;
                            let enter = resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                            if primary_button(ui, "Xác nhận", ready) || (enter && ready) {
                                answer = Some(TwoFactorCallbackResponse::SubmitCode(digits.clone()));
                            }
                            ui.horizontal_wrapped(|ui| {
                                if *can_resend && ui.button("Gửi lại mã").clicked() {
                                    answer = Some(TwoFactorCallbackResponse::ResendCode);
                                }
                                if ui.button("Gửi tới thiết bị").clicked() {
                                    answer = Some(TwoFactorCallbackResponse::SendToDevices);
                                }
                                for (id, num) in numbers.iter() {
                                    if ui.button(format!("SMS {num}")).clicked() {
                                        answer = Some(TwoFactorCallbackResponse::SendSms(*id));
                                    }
                                }
                                if ui.button("Huỷ").clicked() {
                                    answer = Some(TwoFactorCallbackResponse::Abort);
                                }
                            });
                        }
                        if let Some(a) = answer {
                            if let Some(t) = tx.take() {
                                let _ = t.send(a);
                            }
                            close = true;
                        }
                    }
                    Prompt::Certs { certs, picked, tx } => {
                        ui.label(bold("Cần thu hồi chứng chỉ cũ", 18.0));
                        ui.label("Apple ID miễn phí chỉ có tối đa 2 chứng chỉ ký. Chọn chứng chỉ cũ để thu hồi:");
                        for (i, (name, machine, _)) in certs.iter().enumerate() {
                            ui.checkbox(&mut picked[i], format!("{name} — máy: {machine}"));
                        }
                        note(ui, "App khác đã ký bằng chứng chỉ bị thu hồi (Sideloadly, AltStore…) sẽ ngừng mở được.");
                        let any = picked.iter().any(|b| *b);
                        let mut answer: Option<Option<Vec<String>>> = None;
                        if primary_button(ui, "Thu hồi và tiếp tục", any) {
                            answer = Some(Some(
                                certs.iter().zip(picked.iter()).filter(|(_, p)| **p).map(|(c, _)| c.2.clone()).collect(),
                            ));
                        }
                        if ui.button("Huỷ cài đặt").clicked() {
                            answer = Some(None);
                        }
                        if let Some(a) = answer {
                            if let Some(t) = tx.take() {
                                let _ = t.send(a);
                            }
                            close = true;
                        }
                    }
                }
            });
            if close {
                g.prompt = None;
            }
        }

        if reset_job {
            g.job = Job::Idle;
            g.progress = 0.0;
            self.saved = load_credentials();
            self.use_saved = self.saved.is_some();
        }
        drop(g);
        if let Some(dev) = start {
            self.start_install(dev);
        }
    }
}

impl App {
    fn idle_view(&mut self, ui: &mut egui::Ui, g: &mut Model, start: &mut Option<UsbmuxdDevice>) {
        match g.driver_ok {
            None => card(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.label("Đang kiểm tra kết nối iPhone…");
                });
            }),
            Some(false) => card(ui, |ui| {
                ui.label(bold("Máy tính chưa có driver iPhone", 18.0));
                ui.label("Cần cài iTunes bản của Apple (không phải bản Microsoft Store) để máy tính nhận iPhone.");
                ui.add_space(6.0);
                if g.installing_itunes {
                    ui.horizontal(|ui| {
                        ui.spinner();
                        ui.label("Đang cài iTunes… có thể mất vài phút. Nếu Windows hỏi quyền, bấm Yes.");
                    });
                } else {
                    if primary_button(ui, "Cài iTunes tự động", true) {
                        g.installing_itunes = true;
                        let (m, ctx) = (self.m.clone(), self.ctx.clone());
                        std::thread::spawn(move || {
                            let ok = std::process::Command::new("winget")
                                .args(["install", "--id", "Apple.iTunes", "-e", "--silent",
                                       "--accept-package-agreements", "--accept-source-agreements"])
                                .status()
                                .map(|s| s.success())
                                .unwrap_or(false);
                            update(&m, &ctx, |g| {
                                g.installing_itunes = false;
                                if !ok {
                                    g.log.push("winget không cài được iTunes".into());
                                }
                            });
                        });
                    }
                    if ui.button("Mở trang tải iTunes").clicked() {
                        let _ = open_url("https://www.apple.com/itunes/download/win64");
                    }
                }
                ui.add_space(6.0);
                note(ui, "Cài xong mà vẫn báo thiếu driver thì khởi động lại máy tính rồi mở lại tool.");
            }),
            Some(true) if g.devices.is_empty() => card(ui, |ui| {
                ui.label(bold("Cắm iPhone vào máy tính", 18.0));
                ui.label("Dùng cáp, mở khoá iPhone. Nếu iPhone hỏi \"Tin cậy máy tính này?\" thì bấm Tin cậy và nhập mật mã.");
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.label(RichText::new("Đang chờ iPhone…").color(MUTED));
                });
            }),
            Some(true) => {
                if self.selected >= g.devices.len() {
                    self.selected = 0;
                }
                card(ui, |ui| {
                    ui.label(RichText::new("THIẾT BỊ").color(MUTED).size(12.0));
                    if g.devices.len() == 1 {
                        ui.label(bold(format!("●  {}", g.devices[0].name), 17.0));
                    } else {
                        egui::ComboBox::from_id_salt("dev")
                            .width(ui.available_width())
                            .selected_text(g.devices[self.selected].name.clone())
                            .show_ui(ui, |ui| {
                                for (i, d) in g.devices.iter().enumerate() {
                                    ui.selectable_value(&mut self.selected, i, format!("{}  ({}…)", d.name, &d.udid_short()));
                                }
                            });
                    }

                    ui.add_space(10.0);
                    ui.label(RichText::new("APPLE ID").color(MUTED).size(12.0));
                    let mut forget = false;
                    match (&self.saved, self.use_saved) {
                        (Some((e, _)), true) => {
                            ui.horizontal(|ui| {
                                ui.label(bold(mask_email(e), 16.0));
                                if ui.link("Dùng tài khoản khác").clicked() {
                                    self.use_saved = false;
                                }
                                if ui.link("Quên tài khoản").clicked() {
                                    forget = true;
                                }
                            });
                        }
                        _ => {
                            ui.add(field(&mut self.email, "Email Apple ID", false));
                            ui.add(field(&mut self.password, "Mật khẩu", true));
                            ui.checkbox(&mut self.remember, "Ghi nhớ trên máy này (bỏ chọn nếu là máy dùng chung)");
                        }
                    }
                    if forget {
                        forget_credentials();
                        self.saved = None;
                        self.use_saved = false;
                    }

                    ui.add_space(10.0);
                    ui.horizontal(|ui| {
                        let src = match &self.custom_ipa {
                            Some(p) => p.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default(),
                            None if !EMBEDDED_IPA.is_empty() => format!("{APP_NAME} (tích hợp sẵn)"),
                            None => "Chưa có — hãy chọn file .ipa".to_string(),
                        };
                        ui.label(RichText::new(format!("Bản cài: {src}")).color(MUTED).size(13.0));
                        if ui.small_button("Chọn file khác…").clicked() {
                            if let Some(p) = rfd::FileDialog::new().add_filter("iOS app", &["ipa"]).pick_file() {
                                self.custom_ipa = Some(p);
                            }
                        }
                        if self.custom_ipa.is_some() && !EMBEDDED_IPA.is_empty() && ui.small_button("Dùng bản tích hợp").clicked() {
                            self.custom_ipa = None;
                        }
                    });

                    ui.add_space(12.0);
                    let creds_ok = (self.use_saved && self.saved.is_some())
                        || (self.email.contains('@') && !self.password.is_empty());
                    let ipa_ok = self.custom_ipa.is_some() || !EMBEDDED_IPA.is_empty();
                    if primary_button(ui, "Cài đặt lên iPhone", creds_ok && ipa_ok) {
                        *start = Some(g.devices[self.selected].raw.clone());
                    }
                    ui.add_space(4.0);
                    ui.label(RichText::new("Mật khẩu chỉ gửi tới Apple. Mã xác thực 2 bước sẽ được hỏi ở bước sau.").color(MUTED).size(12.0));
                });
            }
        }
    }
}

trait UdidShort {
    fn udid_short(&self) -> String;
}
impl UdidShort for Dev {
    fn udid_short(&self) -> String {
        self.raw.udid.chars().rev().take(6).collect::<String>().chars().rev().collect()
    }
}

fn open_url(url: &str) -> io::Result<()> {
    #[cfg(windows)]
    {
        std::process::Command::new("cmd").args(["/C", "start", "", url]).spawn().map(|_| ())
    }
    #[cfg(not(windows))]
    {
        std::process::Command::new("xdg-open").arg(url).spawn().map(|_| ())
    }
}

fn main() -> eframe::Result<()> {
    if std::env::args().any(|a| a == "--quen") {
        forget_credentials();
    }
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
    let _ = isideload::init();

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("C4 NDI Screen – Cài đặt lên iPhone")
            .with_inner_size([560.0, 660.0])
            .with_min_inner_size([480.0, 560.0])
            .with_drag_and_drop(true)
            .with_icon(eframe::icon_data::from_png_bytes(include_bytes!("../assets/icon-256.png")).unwrap_or_default()),
        ..Default::default()
    };
    eframe::run_native("C4 NDI Screen Installer", options, Box::new(|cc| Ok(Box::new(App::new(cc)))))
}
