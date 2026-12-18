use cstr::cstr;
use qmetaobject::log::{install_message_handler, QMessageLogContext, QtMsgType};
use qmetaobject::prelude::*;
use qmetaobject::QUrl;
use std::collections::hash_map::DefaultHasher;
use std::collections::{BTreeMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex, OnceLock};

/// Print Qt/QML warnings on stderr. Without this, QML component errors are
/// swallowed and a failed `Window` simply never appears.
extern "C" fn qt_message(kind: QtMsgType, _context: &QMessageLogContext, message: &QString) {
    let level = match kind {
        QtMsgType::QtDebugMsg => "debug",
        QtMsgType::QtInfoMsg => "info",
        QtMsgType::QtWarningMsg => "warning",
        QtMsgType::QtCriticalMsg => "critical",
        QtMsgType::QtFatalMsg => "fatal",
    };
    eprintln!("[qt {level}] {}", message.to_string());
}

const EXT: &[&str] = &["mp4", "mkv", "webm", "mov", "avi", "m4v", "ogv", "wmv", "flv", "ts"];

qrc!(register_resources, "qml" as "qml" { "Main.qml", "BarButton.qml" });

/// Accept a plain path or a percent-encoded `file://` URI.
fn to_path(input: &str) -> PathBuf {
    let Some(rest) = input.strip_prefix("file://") else { return input.into() };
    let b = rest.as_bytes();
    let (mut out, mut i) = (Vec::new(), 0);
    while i < b.len() {
        let hex = (b[i] == b'%')
            .then(|| b.get(i + 1..i + 3))
            .flatten()
            .and_then(|h| std::str::from_utf8(h).ok())
            .and_then(|h| u8::from_str_radix(h, 16).ok());
        out.push(hex.unwrap_or(b[i]));
        i += if hex.is_some() { 3 } else { 1 };
    }
    String::from_utf8_lossy(&out).into_owned().into()
}

const SUB_EXT: &[&str] = &["srt", "vtt", "ass", "ssa"];
// only the fields the stats overlay and subtitle list actually read
const STREAM_KEYS: &[&str] = &[
    "index", "codec_type", "codec_name", "profile", "width", "height", "avg_frame_rate",
    "sample_rate", "channels", "bit_rate", "tags", "disposition",
];
const FORMAT_KEYS: &[&str] = &["format_name", "format_long_name", "duration", "size", "bit_rate", "tags"];

/// Slim ffprobe JSON (format + streams) for the stats overlay / track lists.
fn probe_value(path: &Path) -> serde_json::Value {
    let empty = serde_json::json!({ "format": {}, "streams": [] });
    let Ok(out) = Command::new("ffprobe")
        .args(["-v", "error", "-show_format", "-show_streams", "-of", "json"])
        .arg(path)
        .output()
    else {
        return empty;
    };
    let Ok(mut v) = serde_json::from_slice::<serde_json::Value>(&out.stdout) else {
        return empty;
    };
    let slim = |obj: &mut serde_json::Map<String, serde_json::Value>, keys: &[&str]| {
        obj.retain(|k, _| keys.contains(&k.as_str()));
    };
    if let Some(f) = v.get_mut("format").and_then(|f| f.as_object_mut()) {
        slim(f, FORMAT_KEYS);
    }
    if let Some(streams) = v.get_mut("streams").and_then(|s| s.as_array_mut()) {
        for s in streams.iter_mut() {
            if let Some(o) = s.as_object_mut() {
                slim(o, STREAM_KEYS);
            }
        }
    }
    v
}

fn config_path() -> PathBuf {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))
        .unwrap_or_else(|| PathBuf::from(".config"));
    base.join("reel").join("config.json")
}

/// "HH:MM:SS,mmm" / "MM:SS.mmm" -> milliseconds.
fn parse_ts(s: &str) -> Option<i64> {
    let s = s.split_whitespace().next()?;
    let s = s.replace(',', ".");
    let mut parts = s.split(':');
    let a: f64 = parts.next()?.parse().ok()?;
    let (h, m, sec) = match (parts.next(), parts.next()) {
        (Some(m), Some(sec)) => (a, m.parse::<f64>().ok()?, sec.parse::<f64>().ok()?),
        (Some(sec), None) => (0.0, a, sec.parse::<f64>().ok()?),
        _ => return None,
    };
    Some(((h * 3600.0 + m * 60.0 + sec) * 1000.0).round() as i64)
}

fn strip_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let (mut tag, mut brace) = (false, false);
    for c in s.chars() {
        match c {
            '<' => tag = true,
            '>' => tag = false,
            '{' => brace = true,
            '}' => brace = false,
            _ if !tag && !brace => out.push(c),
            _ => {}
        }
    }
    out.trim().to_string()
}

fn to_url(path: &Path) -> String {
    let mut url = String::from("file://");
    for &c in path.to_string_lossy().as_bytes() {
        if c.is_ascii_alphanumeric() || b"-_.~/".contains(&c) {
            url.push(c as char);
        } else {
            url.push_str(&format!("%{c:02X}"));
        }
    }
    url
}

// ---- hover-preview thumbnails -------------------------------------------
// Generated ahead of time, so hovering is only a lookup. When a video opens,
// workers extract up to MAX_PREVIEWS keyframe stills spread over its whole
// length, coarse-to-fine: every region has a nearby frame within moments and
// the gaps fill in afterwards. Resting the pointer additionally extracts the
// exact frame for that second.
const MAX_PREVIEWS: i64 = 600;
const KEPT_CACHES: usize = 20;

#[derive(Default)]
struct PreviewState {
    generation: u64, // bumped per video; stale results are dropped
    video: PathBuf,
    dir: PathBuf,
    done: BTreeMap<i64, String>, // timestamp ms -> file:// URL
    queue: VecDeque<i64>,        // background keyframe stills
    exact: Option<i64>,          // hovered second, served first
}

fn previews() -> &'static (Mutex<PreviewState>, Condvar) {
    static S: OnceLock<Arc<(Mutex<PreviewState>, Condvar)>> = OnceLock::new();
    S.get_or_init(|| {
        let shared = Arc::new((Mutex::new(PreviewState::default()), Condvar::new()));
        let cores = std::thread::available_parallelism().map_or(2, |n| n.get());
        for id in 0..(cores / 2).clamp(2, 4) {
            let shared = shared.clone();
            std::thread::spawn(move || preview_worker(id, &shared));
        }
        shared
    })
}

fn preview_worker(id: usize, shared: &(Mutex<PreviewState>, Condvar)) {
    let (lock, wake) = shared;
    loop {
        let (generation, video, out, ms, exact) = {
            let mut st = lock.lock().unwrap();
            while st.exact.is_none() && st.queue.is_empty() {
                st = wake.wait(st).unwrap();
            }
            let (ms, exact) = match st.exact.take() {
                Some(ms) => (ms, true),
                None => (st.queue.pop_front().unwrap(), false),
            };
            let kind = if exact { 'x' } else { 'k' };
            (st.generation, st.video.clone(), st.dir.join(format!("{kind}{ms}.jpg")), ms, exact)
        };
        // Keyframe-only extraction yields nothing past the last keyframe;
        // fall back to a full decode for those few.
        if out.exists()
            || extract_frame(&video, &out, ms, exact, id)
            || (!exact && extract_frame(&video, &out, ms, true, id))
        {
            let mut st = lock.lock().unwrap();
            if st.generation == generation {
                st.done.insert(ms, to_url(&out));
            }
        }
    }
}

fn extract_frame(video: &Path, out: &Path, ms: i64, exact: bool, id: usize) -> bool {
    let part = out.with_extension(format!("part{id}"));
    let secs = format!("{}.{:03}", ms / 1000, ms % 1000);
    // Background work runs niced so it never competes with playback.
    let mut cmd = Command::new(if exact { "ffmpeg" } else { "nice" });
    if !exact {
        cmd.args(["-n", "10", "ffmpeg"]);
    }
    cmd.args(["-nostdin", "-y", "-v", "error", "-threads", if exact { "0" } else { "1" }]);
    if !exact {
        // decode only the keyframe at or before the target
        cmd.args(["-skip_frame", "nokey", "-noaccurate_seek"]);
    }
    let ok = cmd
        .args(["-ss", &secs, "-i"])
        .arg(video)
        .args(["-map", "0:V:0", "-frames:v", "1", "-vf", "scale='min(320,iw)':-2", "-q:v", "4", "-strict", "-2", "-f", "image2"])
        .arg(&part)
        .status()
        .is_ok_and(|s| s.success())
        && std::fs::metadata(&part).is_ok_and(|m| m.len() > 0);
    if ok && std::fs::rename(&part, out).is_ok() { return true; }
    let _ = std::fs::remove_file(&part);
    false
}

/// Indices 0..n ordered so that any prefix is spread evenly over the range.
fn coarse_to_fine(n: i64) -> Vec<i64> {
    let mut seen = vec![false; n as usize];
    let mut order = Vec::with_capacity(n as usize);
    let mut stride = (n as u64).next_power_of_two() as i64;
    while stride > 0 {
        for i in (0..n).step_by(stride as usize) {
            if !std::mem::replace(&mut seen[i as usize], true) {
                order.push(i);
            }
        }
        stride /= 2;
    }
    order
}

fn cache_root() -> PathBuf {
    std::env::var_os("XDG_CACHE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".cache")))
        .unwrap_or_else(std::env::temp_dir)
        .join("reel")
        .join("previews")
}

/// Keep only the most recently created per-video caches.
fn prune_cache(root: &Path, keep: &Path) {
    let Ok(rd) = std::fs::read_dir(root) else { return };
    let mut dirs: Vec<_> = rd
        .flatten()
        .filter(|e| e.path() != keep)
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
        .collect();
    dirs.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, path) in dirs.into_iter().skip(KEPT_CACHES - 1) {
        let _ = std::fs::remove_dir_all(path);
    }
}

fn start_previews(video: PathBuf, duration_ms: i64) {
    let (lock, wake) = previews();
    let mut st = lock.lock().unwrap();
    st.generation += 1;
    st.done.clear();
    st.queue.clear();
    st.exact = None;
    let Ok(meta) = std::fs::metadata(&video) else { return };
    if duration_ms <= 0 { return; }
    let mtime = meta.modified().ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_secs());
    let mut h = DefaultHasher::new();
    (video.to_string_lossy().as_ref(), meta.len(), mtime).hash(&mut h);
    let root = cache_root();
    let dir = root.join(format!("{:x}", h.finish()));
    if std::fs::create_dir_all(&dir).is_err() { return; }
    prune_cache(&root, &dir);

    let step = (duration_ms / MAX_PREVIEWS).max(1000);
    let count = (duration_ms / step).max(1);
    st.queue = coarse_to_fine(count)
        .into_iter()
        .map(|i| (i * step + step / 2).min(duration_ms - 1))
        .collect();
    st.video = video;
    st.dir = dir;
    wake.notify_all();
}

fn nearest_preview(ms: i64) -> String {
    let st = previews().0.lock().unwrap();
    let before = st.done.range(..=ms).next_back();
    let after = st.done.range(ms..).next();
    [before, after]
        .into_iter()
        .flatten()
        .min_by_key(|(t, _)| (*t - ms).abs())
        .map_or_else(String::new, |(_, url)| url.clone())
}

fn focus_preview(ms: i64) {
    let (lock, wake) = previews();
    let mut st = lock.lock().unwrap();
    let second = ms.div_euclid(1000) * 1000;
    if st.video.as_os_str().is_empty() { return; }
    st.exact = Some(second);
    wake.notify_one();
}

// ---- frame generation (lsfg-vk Vulkan layer) ----------------------------
// The layer hooks processes that render through Vulkan and are launched
// with LSFGVK_ENV=1 + LSFGVK_DLL_PATH. Reel therefore runs its Qt Quick
// scene graph on the Vulkan RHI when FG is enabled; toggling at runtime
// re-execs the process with the layer env set/unset (position preserved
// via REEL_RESUME_* env vars).
fn fg_layer_dir() -> Option<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    for var in ["VK_IMPLICIT_LAYER_PATH", "VK_LAYER_PATH"] {
        if let Some(v) = std::env::var_os(var) {
            dirs.extend(std::env::split_paths(&v));
        }
    }
    if let Some(x) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(x).join("vulkan/implicit_layer.d"));
    } else if let Some(h) = std::env::var_os("HOME") {
        dirs.push(PathBuf::from(h).join(".local/share/vulkan/implicit_layer.d"));
    }
    dirs.push("/usr/local/share/vulkan/implicit_layer.d".into());
    dirs.push("/usr/share/vulkan/implicit_layer.d".into());
    dirs.push("/etc/vulkan/implicit_layer.d".into());
    dirs.into_iter().find(|d| {
        std::fs::read_dir(d).is_ok_and(|rd| rd.flatten().any(|e| {
            e.file_name().to_string_lossy().to_lowercase().contains("lsfg")
        }))
    })
}

fn prepend_path(key: &str, val: &Path) -> (std::ffi::OsString, std::ffi::OsString) {
    let mut paths = vec![val.to_path_buf()];
    if let Some(old) = std::env::var_os(key) {
        paths.extend(std::env::split_paths(&old));
    }
    (key.into(), std::env::join_paths(paths).unwrap_or_else(|_| val.as_os_str().to_owned()))
}

/// Env vars that make the layer hook this process. The layer manifest dir
/// (and its sibling lib/ dir) are prepended so the loader finds the layer
/// wherever it was installed (~/.local, /usr/local, ...).
fn fg_env_list(dll: &Path) -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
    let mut out: Vec<(std::ffi::OsString, std::ffi::OsString)> = vec![
        ("LSFGVK_ENV".into(), "1".into()),
        ("LSFGVK_DLL_PATH".into(), dll.as_os_str().to_owned()),
        ("LSFGVK_MULTIPLIER".into(), "2".into()),
        ("QSG_RHI_BACKEND".into(), "vulkan".into()),
    ];
    if let Some(dir) = fg_layer_dir() {
        out.push(prepend_path("VK_IMPLICIT_LAYER_PATH", &dir));
        if let Some(prefix) = dir.ancestors().nth(3) {
            out.push(prepend_path("LD_LIBRARY_PATH", &prefix.join("lib")));
        }
    }
    out
}

/// DLL path if FG was left enabled and is properly configured.
fn fg_should_enable() -> Option<PathBuf> {
    let text = std::fs::read_to_string(config_path()).ok()?;
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    if v["fgEnabled"] != true { return None; }
    let dll = to_path(v["fgDllPath"].as_str()?);
    (dll.exists() && fg_layer_dir().is_some()).then_some(dll)
}

/// At startup with FG enabled: re-exec once so LD_LIBRARY_PATH & friends
/// are present from process start (glibc caches them; set_var mid-process
/// would not affect the loader's dlopen of the layer). The marker env
/// prevents a relaunch loop; if exec fails we fall back to in-process env.
fn fg_relaunch_at_startup() {
    if std::env::var_os("REEL_FG_APPLIED").is_some() { return; }
    let Some(dll) = fg_should_enable() else { return };
    let envs = fg_env_list(&dll);
    if let Ok(exe) = std::env::current_exe() {
        let mut cmd = Command::new(exe);
        cmd.args(std::env::args_os().skip(1));
        for (k, v) in &envs { cmd.env(k, v); }
        cmd.env("REEL_FG_APPLIED", "1");
        cmd.env_remove("DISABLE_LSFGVK");
        use std::os::unix::process::CommandExt;
        let _err = cmd.exec();
    }
    std::env::remove_var("DISABLE_LSFGVK");
    for (k, v) in envs { std::env::set_var(k, v); }
}

#[derive(QObject, Default)]
#[allow(non_snake_case)] // method names are the QML-facing API
struct Library {
    base: qt_base_class!(trait QObject),
    /// JSON `{list, index}`: the opened video plus its folder neighbours.
    open: qt_method!(fn open(&self, input: QString) -> QString {
        let file = std::path::absolute(to_path(&input.to_string())).unwrap_or_default();
        let mut list: Vec<PathBuf> = file
            .parent()
            .and_then(|d| std::fs::read_dir(d).ok())
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|x| x.to_str())
                .is_some_and(|x| EXT.contains(&x.to_lowercase().as_str())))
            .collect();
        if !list.contains(&file) {
            list.push(file.clone());
        }
        list.sort_by_key(|p| p.to_string_lossy().to_lowercase());
        let index = list.iter().position(|p| *p == file).unwrap_or(0);
        let urls: Vec<String> = list.iter().map(|p| to_url(p)).collect();
        serde_json::json!({ "list": urls, "index": index }).to_string().into()
    }),
    /// Slim ffprobe JSON for one file.
    probe: qt_method!(fn probe(&self, input: QString) -> QString {
        probe_value(&to_path(&input.to_string())).to_string().into()
    }),
    /// JSON `{sidecars:[...]}`: subtitle files next to the video. (Embedded
    /// tracks are read from the probe result on the QML side.)
    subs: qt_method!(fn subs(&self, input: QString) -> QString {
        let file = to_path(&input.to_string());
        let stem = file.file_stem().and_then(|s| s.to_str()).unwrap_or("").to_string();
        let mut sidecars = Vec::new();
        if let Some(dir) = file.parent() {
            if let Ok(rd) = std::fs::read_dir(dir) {
                for e in rd.flatten() {
                    let p = e.path();
                    let Some(ext) = p.extension().and_then(|x| x.to_str()) else { continue };
                    if !SUB_EXT.contains(&ext.to_lowercase().as_str()) { continue; }
                    let Some(base) = p.file_stem().and_then(|s| s.to_str()) else { continue };
                    let lang = if base == stem {
                        String::new()
                    } else if let Some(rest) = base.strip_prefix(&format!("{stem}.")) {
                        rest.to_string()
                    } else {
                        continue;
                    };
                    sidecars.push(serde_json::json!({
                        "path": to_url(&p),
                        "name": p.file_name().and_then(|n| n.to_str()).unwrap_or(""),
                        "lang": lang,
                    }));
                }
            }
        }
        sidecars.sort_by_key(|s| s["name"].as_str().unwrap_or("").to_lowercase());
        serde_json::json!({ "sidecars": sidecars }).to_string().into()
    }),
    /// Convert a subtitle source (embedded `stream` of `video`, or external
    /// file `sub` when non-empty) to a temp .srt; returns its file:// URL.
    extract: qt_method!(fn extract(&self, video: QString, stream: i32, sub: QString) -> QString {
        let video = to_path(&video.to_string());
        let sub = to_path(&sub.to_string());
        let src = if sub.as_os_str().is_empty() { &video } else { &sub };
        if sub.as_os_str().is_empty() && stream < 0 { return "".into(); }
        let mtime = std::fs::metadata(src).and_then(|m| m.modified())
            .ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs()).unwrap_or(0);
        let mut h = DefaultHasher::new();
        (video.to_string_lossy().as_ref(), stream, sub.to_string_lossy().as_ref(), mtime).hash(&mut h);
        let out = std::env::temp_dir().join(format!("reel-sub-{:x}.srt", h.finish()));
        if std::fs::metadata(&out).is_ok_and(|m| m.len() > 0) {
            return to_url(&out).into();
        }
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-v", "error", "-i"]).arg(src);
        if sub.as_os_str().is_empty() {
            cmd.args(["-map", &format!("0:{stream}")]);
        }
        cmd.args(["-c:s", "srt"]).arg(&out);
        match cmd.status() {
            Ok(st) if st.success() && std::fs::metadata(&out).is_ok_and(|m| m.len() > 0) => to_url(&out).into(),
            _ => "".into(),
        }
    }),
    /// Parse an .srt file into a JSON array of `{start, end, text}` (ms).
    loadCues: qt_method!(fn loadCues(&self, input: QString) -> QString {
        let Ok(text) = std::fs::read_to_string(to_path(&input.to_string())) else {
            return "[]".into();
        };
        let mut cues = Vec::new();
        let mut cur: Option<(i64, i64, Vec<String>)> = None;
        let mut flush = |cur: &mut Option<(i64, i64, Vec<String>)>| {
            if let Some((start, end, lines)) = cur.take() {
                let text = strip_tags(&lines.join("\n"));
                if !text.is_empty() {
                    cues.push(serde_json::json!({ "start": start, "end": end, "text": text }));
                }
            }
        };
        for line in text.lines() {
            if let Some((a, b)) = line.split_once("-->") {
                flush(&mut cur);
                if let (Some(s), Some(e)) = (parse_ts(a.trim()), parse_ts(b.trim())) {
                    cur = Some((s, e, Vec::new()));
                }
            } else if line.trim().is_empty() {
                flush(&mut cur);
            } else if let Some((_, _, lines)) = cur.as_mut() {
                lines.push(line.to_string());
            }
        }
        flush(&mut cur);
        serde_json::Value::Array(cues).to_string().into()
    }),
    /// Begin generating hover previews for a video (cancels the previous one).
    startPreviews: qt_method!(fn startPreviews(&self, video: QString, duration_ms: i32) {
        start_previews(to_path(&video.to_string()), duration_ms as i64);
    }),
    /// file:// URL of the generated frame closest to `ms`, or "". Never blocks.
    preview: qt_method!(fn preview(&self, ms: i32) -> QString {
        nearest_preview(ms as i64).into()
    }),
    /// Extract the exact frame at `ms` ahead of the background queue.
    focusPreview: qt_method!(fn focusPreview(&self, ms: i32) {
        focus_preview(ms as i64);
    }),
    exists: qt_method!(fn exists(&self, input: QString) -> bool {
        to_path(&input.to_string()).exists()
    }),
    /// Whether the lsfg-vk implicit layer manifest is installed.
    fgLayerPresent: qt_method!(fn fgLayerPresent(&self) -> bool {
        fg_layer_dir().is_some()
    }),
    /// Re-exec this process with FG on/off (layer env changes need a fresh
    /// Vulkan instance). Resume position/state travel via env vars.
    /// Returns only if exec fails.
    relaunchFg: qt_method!(fn relaunchFg(&self, dll: QString, enabled: bool, file: QString, resumeMs: i32, playing: bool) -> bool {
        let Ok(exe) = std::env::current_exe() else { return false };
        let mut cmd = Command::new(exe);
        let f = file.to_string();
        if !f.is_empty() { cmd.arg(f); }
        cmd.env("REEL_RESUME_MS", resumeMs.to_string());
        cmd.env("REEL_RESUME_PLAYING", if playing { "1" } else { "0" });
        if enabled {
            for (k, v) in fg_env_list(&to_path(&dll.to_string())) { cmd.env(k, v); }
            cmd.env_remove("DISABLE_LSFGVK");
        } else {
            cmd.env_remove("LSFGVK_ENV");
            cmd.env_remove("LSFGVK_DLL_PATH");
            cmd.env_remove("LSFGVK_MULTIPLIER");
            cmd.env_remove("QSG_RHI_BACKEND");
            cmd.env("DISABLE_LSFGVK", "1");
        }
        use std::os::unix::process::CommandExt;
        let _err = cmd.exec(); // only returns on failure
        false
    }),
    /// Persisted user settings JSON ({} when none yet).
    config: qt_method!(fn config(&self) -> QString {
        std::fs::read_to_string(config_path()).unwrap_or_else(|_| "{}".into()).into()
    }),
    saveConfig: qt_method!(fn saveConfig(&self, json: QString) {
        let path = config_path();
        if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
        let _ = std::fs::write(path, json.to_string());
    }),
}

fn main() {
    fg_relaunch_at_startup();
    // Sleex exports QT_STYLE_OVERRIDE=kvantum for QtWidgets. Qt Quick Controls
    // also consults it, then fails to find a QML style called "kvantum" and
    // refuses to instantiate RippleButton. Reel is Quick-only, so drop it
    // before QApplication is created.
    std::env::remove_var("QT_STYLE_OVERRIDE");
    std::env::set_var("QT_QUICK_CONTROLS_STYLE", "Basic");
    install_message_handler(Some(qt_message));
    register_resources();
    qml_register_type::<Library>(cstr!("Reel"), 1, 0, cstr!("Library"));

    let initial = std::env::args().nth(1).unwrap_or_default();
    let home = std::env::var("HOME").unwrap_or_default();
    let resume_ms = std::env::var("REEL_RESUME_MS").unwrap_or_default();
    let resume_playing = std::env::var("REEL_RESUME_PLAYING").unwrap_or_default();

    let mut engine = QmlEngine::new();
    engine.set_property("ReelInitial".into(), QString::from(initial).into());
    engine.set_property("ReelHome".into(), QString::from(home).into());
    engine.set_property("ReelResumeMs".into(), QString::from(resume_ms).into());
    engine.set_property("ReelResumePlaying".into(), QString::from(resume_playing).into());
    engine.load_url(QUrl::from(QString::from("qrc:/qml/Main.qml")));
    engine.exec();
}
