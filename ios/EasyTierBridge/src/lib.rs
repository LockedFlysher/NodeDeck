use std::{
    ffi::{c_char, c_int, CStr, CString},
    sync::Mutex,
};

use easytier::{
    common::config::{ConfigFileControl, TomlConfigLoader},
    instance_manager::NetworkInstanceManager,
};
use once_cell::sync::Lazy;
use tokio::runtime::Runtime;

struct EasyTierContext {
    runtime: Runtime,
    manager: Mutex<NetworkInstanceManager>,
}

static CTX: Lazy<EasyTierContext> = Lazy::new(|| {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .expect("Failed to create EasyTier Tokio runtime");
    EasyTierContext {
        runtime,
        manager: Mutex::new(NetworkInstanceManager::new()),
    }
});

fn write_error(err_out: *mut *mut c_char, msg: impl ToString) {
    if err_out.is_null() {
        return;
    }
    if let Ok(cstr) = CString::new(msg.to_string()) {
        unsafe {
            *err_out = cstr.into_raw();
        }
    }
}

/// Starts or reloads the in-process EasyTier mesh instance using the provided TOML config.
/// Returns 0 on success, negative on error (with optional error string in `err_out`).
#[no_mangle]
pub extern "C" fn nd_et_start(toml_cfg: *const c_char, err_out: *mut *mut c_char) -> c_int {
    if toml_cfg.is_null() {
        write_error(err_out, "TOML config is null");
        return -1;
    }
    let cfg_str = match unsafe { CStr::from_ptr(toml_cfg) }.to_str() {
        Ok(s) => s,
        Err(e) => {
            write_error(err_out, format!("Invalid UTF-8 TOML config: {e}"));
            return -2;
        }
    };
    let cfg = match TomlConfigLoader::new_from_str(cfg_str) {
        Ok(c) => c,
        Err(e) => {
            write_error(err_out, format!("TOML parse failed: {e}"));
            return -3;
        }
    };

    let manager = match CTX.manager.lock() {
        Ok(m) => m,
        Err(e) => {
            write_error(err_out, format!("Manager lock poisoned: {e}"));
            return -4;
        }
    };

    let _guard = CTX.runtime.enter();
    let existing = manager.list_network_instance_ids();
    if !existing.is_empty() {
        let _ = manager.delete_network_instance(existing);
    }

    match manager.run_network_instance(cfg, false, ConfigFileControl::STATIC_CONFIG) {
        Ok(_) => 0,
        Err(e) => {
            write_error(err_out, format!("EasyTier start failed: {e}"));
            -5
        }
    }
}

/// Stops all running EasyTier instances cleanly.
#[no_mangle]
pub extern "C" fn nd_et_stop() -> c_int {
    let manager = match CTX.manager.lock() {
        Ok(m) => m,
        Err(_) => return -1,
    };
    let _guard = CTX.runtime.enter();
    let existing = manager.list_network_instance_ids();
    if !existing.is_empty() {
        let _ = manager.delete_network_instance(existing);
    }
    0
}

/// Returns a newly allocated JSON string describing all running EasyTier instances,
/// their routes, peer connections, and latencies. Caller must free with `nd_et_free_string`.
#[no_mangle]
pub extern "C" fn nd_et_collect_info_json() -> *mut c_char {
    let manager = match CTX.manager.lock() {
        Ok(m) => m,
        Err(_) => return std::ptr::null_mut(),
    };
    let infos = match CTX.runtime.block_on(manager.collect_network_infos()) {
        Ok(map) => map,
        Err(_) => return std::ptr::null_mut(),
    };
    let json = match serde_json::to_string(&infos) {
        Ok(s) => s,
        Err(_) => "{}".to_string(),
    };
    match CString::new(json) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Frees a string allocated by `nd_et_start` (`err_out`) or `nd_et_collect_info_json`.
#[no_mangle]
pub extern "C" fn nd_et_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}
