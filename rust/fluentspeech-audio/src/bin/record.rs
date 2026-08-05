//! Tiny CLI: `cargo run -p fluentspeech-audio -- <seconds> <out.wav>`
//!
//! Records `seconds` seconds from the default mic and writes a 16 kHz mono
//! 16-bit PCM WAV to `out.wav`. This is the P2a verification hook ("录 5s → 写 wav").
//!
//! Example: `cargo run -p fluentspeech-audio -- 5 out.wav`

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 3 {
        eprintln!("usage: record <seconds: f64> <out.wav>");
        eprintln!("  e.g. record 5 out.wav   # capture 5 s to out.wav");
        return ExitCode::from(2);
    }

    let seconds: f64 = match args[1].parse::<f64>() {
        Ok(v) if v.is_finite() && v > 0.0 => v,
        _ => {
            eprintln!("invalid seconds (must be a positive number): {}", args[1]);
            return ExitCode::from(2);
        }
    };
    let out = &args[2];

    if let Err(e) = fluentspeech_audio::capture_to_wav(seconds, out) {
        eprintln!("[record] failed: {e:#}");
        return ExitCode::FAILURE;
    }
    println!("[record] wrote {out}");
    ExitCode::SUCCESS
}
