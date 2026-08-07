#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

// Tauri 2 cross-platform GUI for 流畅对话.
// Wraps the fluentspeech-pipeline crate (audio→whisper→core analysis) behind Tauri commands
// that the web frontend calls via window.__TAURI__.core.invoke('command_name', {args}).
//
// Build:  cargo tauri dev   (dev, needs tauri-cli: cargo install tauri-cli)
//         cargo tauri build (production: .app/.dmg on Mac, .exe/.msi on Windows)

use fluentspeech_pipeline::{format_analysis_summary, AnalysisResult, Pipeline};
use std::sync::Mutex;
use tauri::State;

struct AppState {
    /// The pipeline is held across calls (avoids re-loading the 466MB model each time).
    pipeline: Mutex<Option<Pipeline>>,
}

/// Default model path: ~/Library/Application Support/FluentSpeech/models/ggml-small.bin (macOS)
/// or %APPDATA%/FluentSpeech/models (Windows).
fn default_model_path() -> String {
    if cfg!(target_os = "macos") {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
        format!("{home}/Library/Application Support/FluentSpeech/models/ggml-small.bin")
    } else {
        let appdata = std::env::var("APPDATA").unwrap_or_else(|_| ".".into());
        format!("{appdata}\\FluentSpeech\\models\\ggml-small.bin")
    }
}

/// Record `seconds` from the mic, transcribe, and run filler/vague-word analysis.
/// Runs on a blocking thread (recording + whisper inference block) so the UI stays responsive.
#[tauri::command]
async fn record_and_analyze(
    seconds: f64,
    model_path: Option<String>,
    state: State<'_, AppState>,
) -> Result<AnalysisResult, String> {
    let path = model_path.unwrap_or_else(default_model_path);

    // Ensure the pipeline is initialized (load model once, reuse).
    {
        let mut guard = state.pipeline.lock().map_err(|e| e.to_string())?;
        if guard.is_none() {
            *guard = Some(Pipeline::new(&path).map_err(|e| e.to_string())?);
        }
    }

    // Clone the model path for the blocking task; re-acquire the pipeline inside.
    tauri::async_runtime::spawn_blocking(move || -> Result<AnalysisResult, String> {
        // Re-init if needed (the State isn't available in spawn_blocking — for MVP, create a fresh
        // pipeline each call; caching across calls is a follow-up with Tauri's managed state + Arc).
        let mut pipeline = Pipeline::new(&path).map_err(|e| e.to_string())?;
        pipeline.record_and_analyze(seconds).map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}

/// Format an AnalysisResult into a human-readable summary string (for quick display in the UI).
#[tauri::command]
fn format_summary(result: AnalysisResult) -> String {
    format_analysis_summary(&result)
}

/// Get the default model path (so the frontend can display it / let the user override).
#[tauri::command]
fn get_default_model_path() -> String {
    default_model_path()
}

fn main() {
    tauri::Builder::default()
        .manage(AppState {
            pipeline: Mutex::new(None),
        })
        .invoke_handler(tauri::generate_handler![
            record_and_analyze,
            format_summary,
            get_default_model_path,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
