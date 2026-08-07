//! CLI: `cargo run -p fluentspeech-pipeline -- <seconds> [model_path]`
//!
//! Records `seconds` from the default mic, transcribes via whisper, then prints
//! the text + filler count + vague-word suggestions. The P2c end-to-end smoke
//! hook — mirrors the Swift `recordAndAnalyze` debug flow.
//!
//! Default model: `~/Library/Application Support/FluentSpeech/models/ggml-small.bin`
//! (same `ggml-*.bin` the Swift app downloads).
//!
//! Example:
//!   cargo run -p fluentspeech-pipeline -- 10
//!   cargo run -p fluentspeech-pipeline -- 5 ~/models/ggml-base.bin

use std::env;
use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 || args.len() > 3 {
        eprintln!("usage: pipeline <seconds: f64> [model_path]");
        eprintln!(
            "  default model: ~/Library/Application Support/FluentSpeech/models/ggml-small.bin"
        );
        eprintln!("  e.g. pipeline 10   # capture 10s → transcribe → analyze");
        return ExitCode::from(2);
    }

    let seconds: f64 = match args[1].parse::<f64>() {
        Ok(v) if v.is_finite() && v > 0.0 => v,
        _ => {
            eprintln!("invalid seconds (must be a positive number): {}", args[1]);
            return ExitCode::from(2);
        }
    };

    let model_path = args.get(2).cloned().unwrap_or_else(|| {
        let home = env::var("HOME").unwrap_or_else(|_| "/tmp".into());
        format!("{home}/Library/Application Support/FluentSpeech/models/ggml-small.bin")
    });

    let mut pipeline = match fluentspeech_pipeline::Pipeline::new(&model_path) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("[pipeline] failed to load model {model_path}: {e:#}");
            return ExitCode::FAILURE;
        }
    };

    let result = match pipeline.record_and_analyze(seconds) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("[pipeline] record_and_analyze failed: {e:#}");
            return ExitCode::FAILURE;
        }
    };

    // Text + filler count + vague words (see format_analysis_summary for layout).
    print!(
        "{}",
        fluentspeech_pipeline::format_analysis_summary(&result)
    );
    ExitCode::SUCCESS
}
