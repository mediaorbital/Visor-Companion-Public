//! macOS entry point. The relay, website protocol, discovery, polling, session control,
//! cancellation and the window's status model are the shared modules in src/, compiled
//! unchanged; only src/main.rs and the Win32 window (src/ui.rs) are replaced, by this file and
//! the Swift window in macos/app.
//!
//! The Swift window calls these C functions. It mirrors src/ui.rs: one worker thread runs
//! relay::connect, events reach a bounded queue, and ui_state::Status turns them into the text
//! the window shows, so Mac and Windows show the same states and wording.
#![allow(dead_code)]

#[path = "../../src/cancellation.rs"] mod cancellation;
#[path = "../../src/connection_log.rs"] mod connection_log;
#[path = "../../src/discovery.rs"] mod discovery;
#[path = "../../src/events.rs"] mod events;
#[path = "../../src/http.rs"] mod http;
#[path = "../../src/json.rs"] mod json;
#[path = "../../src/polling.rs"] mod polling;
#[path = "../../src/relay.rs"] mod relay;
#[path = "../../src/session_control.rs"] mod session_control;
#[path = "../../src/ui_state.rs"] mod ui_state;

use events::Event;
use json::Json;
use std::{collections::VecDeque, sync::{Arc, Mutex}, thread, time::Instant};
use ui_state::Status;

pub const WEBSITE: &str = "https://visor.technology";

enum Update { Event(Event), Exited }
type Queue = Arc<Mutex<VecDeque<(u64, Update)>>>;
fn push(queue: &Queue, generation: u64, update: Update) {
    if let Ok(mut queue) = queue.lock() { if queue.len() >= 32 { queue.pop_front(); } queue.push_back((generation, update)); }
}

/// Public timeline for the exportable log: event kinds only, the pairing code is never
/// written and the goggles serial is masked.
fn describe(event: &Event) -> String {
    match event {
        Event::Pairing { remaining, .. } => format!("pairing code offered (hidden), expires in {remaining} s"),
        Event::DeviceStatus { sn, version, installed } => format!("device_status goggles {}, visor_installed={installed}, visor_version={version}", mask(sn)),
        other => format!("{other:?}"),
    }
}
fn mask(serial: &str) -> String {
    if serial.len() <= 5 { return "*".repeat(serial.len()) }
    format!("{}{}{}", &serial[..3], "*".repeat(serial.len() - 5), &serial[serial.len() - 2..])
}

struct App {
    status: Status, queue: Queue, log: Arc<Mutex<VecDeque<String>>>, worker: Option<thread::JoinHandle<()>>,
    stopping: bool, restart: bool, server: String,
}
static APP: Mutex<Option<App>> = Mutex::new(None);

impl App {
    fn start(&mut self) {
        if self.worker.is_some() { return }
        cancellation::reset(); self.stopping = false; self.restart = false;
        self.status.start();
        let (queue, log, generation, server) = (Arc::clone(&self.queue), Arc::clone(&self.log), self.status.generation, self.server.clone());
        self.worker = Some(thread::spawn(move || {
            let (sink_queue, sink_log) = (Arc::clone(&queue), Arc::clone(&log));
            events::enable();
            events::set_sink(Some(Arc::new(move |event: Event| {
                if let Ok(mut log) = sink_log.lock() { if log.len() >= 256 { log.pop_front(); } log.push_back(describe(&event)); }
                push(&sink_queue, generation, Update::Event(event));
            })));
            let result = relay::connect(&server);
            cancellation::request(); cancellation::shutdown_native();
            if let Err(error) = &result { eprintln!("{error}"); push(&queue, generation, Update::Event(Event::RuntimeUnavailable)); }
            events::set_sink(None); push(&queue, generation, Update::Exited);
        }));
    }
    fn stop(&mut self) { self.stopping = true; cancellation::request(); }
    fn update(&mut self) {
        self.status.tick(Instant::now());
        if let Ok(mut queue) = self.queue.lock() {
            while let Some((generation, update)) = queue.pop_front() {
                match update { Update::Event(event) => self.status.event(generation, event), Update::Exited => self.status.exited(generation) }
            }
        }
        if self.worker.as_ref().is_some_and(|worker| worker.is_finished()) {
            if let Some(worker) = self.worker.take() { let _ = worker.join(); }
        }
        if self.stopping && self.worker.is_none() && self.restart { self.start(); }
        self.status.tick(Instant::now());
        if self.stopping {
            self.status.title = "Disconnecting...".into();
            self.status.detail = "Finishing the current connection safely.".into();
            self.status.website_connected = false; self.status.code.clear(); self.status.paused = false;
        }
    }
    fn snapshot(&self) -> Json {
        let status = &self.status;
        let remaining = status.remaining(Instant::now());
        let expiry = if status.phase == "usb_problem" { "Checking again automatically.".into() }
            else if status.code.is_empty() { String::new() }
            else { format!("Pairing code · expires in {}:{:02}", remaining / 60, remaining % 60) };
        let (label, style) = status.indicator();
        let hide_code = status.driver_help || status.paused || status.pausing;
        let mut value = Json::obj();
        for (key, text) in [("title", status.title.as_str()), ("detail", status.detail.as_str()), ("code", status.code.as_str()),
                            ("expiry", expiry.as_str()), ("indicator", label), ("phase", status.phase.as_str())] {
            value.set(key, Json::Str(text.into()));
        }
        value.set("indicator_style", Json::Num(style as f64));
        for (key, flag) in [("show_code", !hide_code), ("show_reconnect", status.paused || status.pausing),
                            ("reconnect_enabled", status.paused && !self.stopping), ("driver_help", status.driver_help && !status.paused),
                            ("interruption_warning", status.needs_interruption_warning()), ("goggles_present", status.goggles_present),
                            ("website_connected", status.website_connected), ("paired", status.paired), ("installing", status.installing),
                            ("finished", self.stopping && self.worker.is_none() && !self.restart)] {
            value.set(key, Json::Bool(flag));
        }
        value
    }
}

fn with_app<T>(action: impl FnOnce(&mut App) -> T) -> Option<T> { APP.lock().ok()?.as_mut().map(action) }

fn write(text: &str, output: *mut u8, capacity: usize) -> isize {
    if output.is_null() || capacity < text.len() { return -(text.len() as isize) - 1 }
    unsafe { std::ptr::copy_nonoverlapping(text.as_ptr(), output, text.len()); }
    text.len() as isize
}

/// Starts the relay for `server` (UTF-8, not terminated). The relay itself accepts only HTTPS
/// or numeric loopback HTTP (development). Returns 0, or -1 if already started or invalid.
#[no_mangle]
pub extern "C" fn visor_mac_start(server: *const u8, length: usize) -> i32 {
    if server.is_null() || length > 256 { return -1 }
    let Ok(server) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(server, length) }) else { return -1 };
    let Ok(mut app) = APP.lock() else { return -1 };
    if app.is_some() { return -1 }
    let mut value = App { status: Status::default(), queue: Arc::new(Mutex::new(VecDeque::new())), log: Arc::new(Mutex::new(VecDeque::new())),
        worker: None, stopping: false, restart: false, server: server.into() };
    value.start(); *app = Some(value); 0
}

/// Disconnects safely; the snapshot reports `finished` once the worker has stopped.
#[no_mangle]
pub extern "C" fn visor_mac_stop() { with_app(|app| { app.restart = false; app.stop(); }); }

/// After a pause (unpaired for 10 minutes), starts a new connection, like Reconnect on Windows.
#[no_mangle]
pub extern "C" fn visor_mac_reconnect() {
    with_app(|app| if app.status.paused && !app.stopping { app.restart = true; app.stop(); app.update(); });
}

/// Applies queued events and writes the window state as JSON. Returns the length written, or
/// -(needed + 1) when `capacity` is too small.
#[no_mangle]
pub extern "C" fn visor_mac_snapshot(output: *mut u8, capacity: usize) -> isize {
    let text = with_app(|app| { app.update(); app.snapshot().to_string() }).unwrap_or_else(|| "{}".into());
    write(&text, output, capacity)
}

/// Takes the event timeline accumulated since the last call, one line per event.
#[no_mangle]
pub extern "C" fn visor_mac_take_log(output: *mut u8, capacity: usize) -> isize {
    let text = with_app(|app| {
        let Ok(mut log) = app.log.lock() else { return String::new() };
        let mut text = String::new();
        while let Some(line) = log.front() { if text.len() + line.len() + 1 > capacity.min(64 * 1024) { break } text += line; text.push('\n'); log.pop_front(); }
        text
    }).unwrap_or_default();
    write(&text, output, capacity)
}

/// Read-only local check for the exported log: "usb.presence" or "usb.diagnostics".
/// Waits for any USB operation in progress; call it off the main thread.
#[no_mangle]
pub extern "C" fn visor_mac_local(operation: i32, output: *mut u8, capacity: usize) -> isize {
    let op = match operation { 0 => "usb.presence", 1 => "usb.diagnostics", _ => return -1 };
    let text = match relay::local(op) {
        Ok(value) => {
            let serial = value.str_at("serial");
            let text = value.to_string();
            if serial.is_empty() { text } else { text.replace(&serial, &mask(&serial)) }
        }
        Err(error) => format!("error: {error}"),
    };
    write(&text, output, capacity)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test] fn serial_is_masked() { assert_eq!(mask("ABCDEFGH12"), "ABC*****12"); assert_eq!(mask("ABC"), "***"); }
    #[test] fn pairing_code_is_never_logged() {
        let line = describe(&Event::Pairing { code: "ABCDE-FGHJK".into(), remaining: 120 });
        assert!(!line.contains("ABCDE")); assert!(line.contains("hidden"));
    }
}
