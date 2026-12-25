//! Embedded Mobile FFI bridge for NodeDeck v4.0 (iOS staticlib C ABI + Android cdylib JNI).
//!
//! Hosts the real `nodedeck-engine` loopback HTTP/SSE server directly inside the mobile
//! app process so Flutter iOS/iPadOS and Android builds run 100% standalone without any
//! external desktop sidecar or manual URL configuration.

use nodedeck_engine::app_state::AppState;
use std::ffi::{c_char, CStr};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

struct RunningMobileEngine {
    port: u16,
    token: String,
    state_dir: PathBuf,
    state: Arc<AppState>,
    runtime: tokio::runtime::Runtime,
}

static ENGINE_SLOT: OnceLock<Mutex<Option<RunningMobileEngine>>> = OnceLock::new();

fn engine_slot() -> &'static Mutex<Option<RunningMobileEngine>> {
    ENGINE_SLOT.get_or_init(|| Mutex::new(None))
}

fn start_engine_internal(state_dir: PathBuf) -> Result<(u16, String), (i32, String)> {
    if state_dir.as_os_str().is_empty() {
        return Err((-2, "state_dir must not be empty".to_string()));
    }

    let mut guard = engine_slot()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());

    // Idempotent: if already running, return the active loopback port & token.
    if let Some(ref running) = *guard {
        return Ok((running.port, running.token.clone()));
    }

    if let Err(e) = std::fs::create_dir_all(&state_dir) {
        return Err((-4, format!("Failed to create state_dir: {e}")));
    }

    // Ensure sandboxed writable directories for mobile local file browser and APK/IPA updates.
    let files_dir = state_dir.join("files");
    let updates_dir = state_dir.join("updates");
    let _ = std::fs::create_dir_all(&files_dir);
    let _ = std::fs::create_dir_all(&updates_dir);
    if std::env::var_os("NODEDECK_LOCAL_FILES_DIR").is_none() {
        std::env::set_var("NODEDECK_LOCAL_FILES_DIR", &files_dir);
    }
    if std::env::var_os("NODEDECK_UPDATE_DIR").is_none() {
        std::env::set_var("NODEDECK_UPDATE_DIR", &updates_dir);
    }
    if std::env::var_os("HOME").is_none() {
        std::env::set_var("HOME", &files_dir);
    }

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("nodedeck-mobile-engine")
        .enable_all()
        .build()
        .map_err(|e| (-3, format!("Failed to create Tokio runtime: {e}")))?;

    let state = AppState::new_with_state_dir(Some(state_dir.clone()))
        .map_err(|e| (-4, format!("Failed to initialize AppState: {e}")))?;

    let (port, token) = runtime
        .block_on(async {
            state.start_peer_file_server();
            nodedeck_engine::server::start_http_api_with_options(Arc::clone(&state), 0, None).await
        })
        .map_err(|e| (-5, format!("Failed to bind NodeDeck HTTP API server: {e}")))?;

    let _ = std::fs::write(state.state_dir.join("ui-port.txt"), port.to_string());

    nodedeck_engine::start_background_loops(&state, runtime.handle());

    *guard = Some(RunningMobileEngine {
        port,
        token: token.clone(),
        state_dir: state.state_dir.clone(),
        state,
        runtime,
    });

    Ok((port, token))
}

fn stop_engine_internal() {
    let taken = {
        let mut guard = engine_slot()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.take()
    };

    if let Some(running) = taken {
        running.state.shutdown_all();
        let _ = std::fs::remove_file(running.state_dir.join("ui-port.txt"));
        running.runtime.shutdown_timeout(Duration::from_millis(500));
    }
}

/// Starts (or returns the already-running) embedded NodeDeck local HTTP/SSE engine.
///
/// # Safety
/// - `state_dir` must be a valid NUL-terminated UTF-8 C string.
/// - `out_port` must be a valid writable pointer to a `u16`.
/// - `out_token` must be a valid writable buffer of at least `out_token_cap` bytes.
#[no_mangle]
pub unsafe extern "C" fn nodedeck_mobile_engine_start(
    state_dir: *const c_char,
    out_port: *mut u16,
    out_token: *mut c_char,
    out_token_cap: usize,
) -> i32 {
    let result = std::panic::catch_unwind(|| {
        if state_dir.is_null() || out_port.is_null() || out_token.is_null() || out_token_cap == 0 {
            return -1;
        }

        let dir_str = match CStr::from_ptr(state_dir).to_str() {
            Ok(s) if !s.trim().is_empty() => s.trim(),
            _ => return -2,
        };

        let (port, token) = match start_engine_internal(PathBuf::from(dir_str)) {
            Ok(pair) => pair,
            Err((code, _msg)) => return code,
        };

        let token_bytes = token.as_bytes();
        if token_bytes.len() + 1 > out_token_cap {
            return -7;
        }

        *out_port = port;
        std::ptr::copy_nonoverlapping(
            token_bytes.as_ptr() as *const c_char,
            out_token,
            token_bytes.len(),
        );
        *out_token.add(token_bytes.len()) = 0;
        0
    });

    result.unwrap_or(-99)
}

/// Stops the embedded NodeDeck engine cleanly (idempotent).
#[no_mangle]
pub extern "C" fn nodedeck_mobile_engine_stop() {
    let _ = std::panic::catch_unwind(stop_engine_internal);
}

#[cfg(target_os = "android")]
mod android_jni {
    use super::*;
    use serde_json::json;
    use std::ffi::{c_void, CString};

    type JNIEnv = *const *const *const c_void;
    type JClass = *mut c_void;
    type JString = *mut c_void;

    // Verified against Android NDK 27 jni.h (struct JNINativeInterface):
    //   slot 167: jstring     (*NewStringUTF)(JNIEnv*, const char*);
    //   slot 169: const char* (*GetStringUTFChars)(JNIEnv*, jstring, jboolean*);
    //   slot 170: void        (*ReleaseStringUTFChars)(JNIEnv*, jstring, const char*);
    const SLOT_NEW_STRING_UTF: usize = 167;
    const SLOT_GET_STRING_UTF_CHARS: usize = 169;
    const SLOT_RELEASE_STRING_UTF_CHARS: usize = 170;

    type FnNewStringUtf = unsafe extern "C" fn(JNIEnv, *const c_char) -> JString;
    type FnGetStringUtfChars = unsafe extern "C" fn(JNIEnv, JString, *mut u8) -> *const c_char;
    type FnReleaseStringUtfChars = unsafe extern "C" fn(JNIEnv, JString, *const c_char);

    unsafe fn new_java_string(env: JNIEnv, text: &str) -> JString {
        if env.is_null() || (*env).is_null() {
            return std::ptr::null_mut();
        }
        let vtable = *env;
        let f: FnNewStringUtf = std::mem::transmute(*vtable.add(SLOT_NEW_STRING_UTF));
        let sanitized = text.replace('\0', "");
        let cstr = CString::new(sanitized).unwrap_or_else(|_| CString::new("{}").unwrap());
        f(env, cstr.as_ptr())
    }

    unsafe fn read_java_string(env: JNIEnv, jstr: JString) -> Option<String> {
        if env.is_null() || (*env).is_null() || jstr.is_null() {
            return None;
        }
        let vtable = *env;
        let get_fn: FnGetStringUtfChars =
            std::mem::transmute(*vtable.add(SLOT_GET_STRING_UTF_CHARS));
        let rel_fn: FnReleaseStringUtfChars =
            std::mem::transmute(*vtable.add(SLOT_RELEASE_STRING_UTF_CHARS));

        let chars = get_fn(env, jstr, std::ptr::null_mut());
        if chars.is_null() {
            return None;
        }
        let owned = CStr::from_ptr(chars).to_string_lossy().into_owned();
        rel_fn(env, jstr, chars);
        Some(owned)
    }

    #[no_mangle]
    pub unsafe extern "C" fn Java_com_nodedeck_nodedeck_1flutter_EmbeddedEngineBridge_nativeStartEngine(
        env: JNIEnv,
        _class: JClass,
        state_dir: JString,
    ) -> JString {
        let payload = std::panic::catch_unwind(|| {
            let Some(dir) = read_java_string(env, state_dir) else {
                return json!({
                    "ok": false,
                    "error": "stateDir argument was null or unreadable"
                })
                .to_string();
            };
            match start_engine_internal(PathBuf::from(dir.trim())) {
                Ok((port, token)) => json!({
                    "ok": true,
                    "port": port,
                    "token": token
                })
                .to_string(),
                Err((code, msg)) => json!({
                    "ok": false,
                    "code": code,
                    "error": msg
                })
                .to_string(),
            }
        })
        .unwrap_or_else(|_| {
            json!({
                "ok": false,
                "error": "Unexpected panic inside nativeStartEngine"
            })
            .to_string()
        });

        new_java_string(env, &payload)
    }

    #[no_mangle]
    pub unsafe extern "C" fn Java_com_nodedeck_nodedeck_1flutter_EmbeddedEngineBridge_nativeStopEngine(
        _env: JNIEnv,
        _class: JClass,
    ) {
        let _ = std::panic::catch_unwind(stop_engine_internal);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn embedded_mobile_engine_starts_serves_api_state_and_stops_cleanly() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "nodedeck-mobile-ffi-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp_dir);
        std::fs::create_dir_all(&tmp_dir).unwrap();

        let c_dir = CString::new(tmp_dir.to_string_lossy().as_bytes()).unwrap();
        let mut port: u16 = 0;
        let mut token_buf = [0 as c_char; 256];

        let rc1 = unsafe {
            nodedeck_mobile_engine_start(
                c_dir.as_ptr(),
                &mut port,
                token_buf.as_mut_ptr(),
                token_buf.len(),
            )
        };
        assert_eq!(rc1, 0, "first start must succeed");
        assert!(port > 0, "bound port must be non-zero");
        let token1 = unsafe { CStr::from_ptr(token_buf.as_ptr()) }
            .to_str()
            .unwrap()
            .to_string();
        assert!(
            token1.len() >= 32,
            "UI auth token should be a secure hex string, got: {token1}"
        );

        // Idempotent second call returns identical port & token.
        let mut port2: u16 = 0;
        let mut token_buf2 = [0 as c_char; 256];
        let rc2 = unsafe {
            nodedeck_mobile_engine_start(
                c_dir.as_ptr(),
                &mut port2,
                token_buf2.as_mut_ptr(),
                token_buf2.len(),
            )
        };
        assert_eq!(rc2, 0, "idempotent second start must succeed");
        let token2 = unsafe { CStr::from_ptr(token_buf2.as_ptr()) }
            .to_str()
            .unwrap()
            .to_string();
        assert_eq!(port2, port);
        assert_eq!(token2, token1);

        // Real HTTP GET /api/state with X-NodeDeck-UI-Token must return 200 OK JSON.
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let body: serde_json::Value = rt.block_on(async {
            let client = reqwest::Client::builder()
                .timeout(Duration::from_secs(5))
                .build()
                .unwrap();
            let resp = client
                .get(format!("http://127.0.0.1:{port}/api/state"))
                .header("X-NodeDeck-UI-Token", &token1)
                .send()
                .await
                .expect("HTTP GET /api/state failed");
            assert_eq!(resp.status(), reqwest::StatusCode::OK);
            resp.json::<serde_json::Value>()
                .await
                .expect("response must be valid JSON")
        });
        assert!(
            body.get("settings").is_some(),
            "state payload must contain settings: {body}"
        );
        assert!(
            body.get("hosts").is_some(),
            "state payload must contain hosts: {body}"
        );

        // Stop cleanly (and verify second stop is idempotent).
        nodedeck_mobile_engine_stop();
        nodedeck_mobile_engine_stop();

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }
}
