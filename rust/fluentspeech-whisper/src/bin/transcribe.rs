//! CLI: `cargo run -p fluentspeech-whisper -- <wav> [model_path]`
//!
//! Reads a 16 kHz mono WAV → transcribes → prints text + RTF. Mirrors Swift WhisperSmokeTest.
//!
//! Example:
//!   cargo run -p fluentspeech-whisper -- /tmp/t.wav ~/Library/Application\ Support/FluentSpeech/models/ggml-small.bin

use std::env;

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: transcribe <wav> [model_path]");
        eprintln!(
            "  default model: ~/Library/Application Support/FluentSpeech/models/ggml-small.bin"
        );
        std::process::exit(2);
    }
    let wav_path = &args[1];
    let model_path = args.get(2).cloned().unwrap_or_else(|| {
        let home = env::var("HOME").unwrap_or_else(|_| "/tmp".into());
        format!("{home}/Library/Application Support/FluentSpeech/models/ggml-small.bin")
    });

    // Read WAV → 16k mono f32 samples.
    let reader = hound::WavReader::open(wav_path)?;
    let spec = reader.spec();
    eprintln!(
        "[whisper] {wav_path}: {}Hz {}ch {:?}",
        spec.sample_rate, spec.channels, spec.sample_format
    );
    let samples: Vec<f32> = reader
        .into_samples::<i16>()
        .filter_map(|s| s.ok())
        .map(|s| s as f32 / 32768.0)
        .collect();
    eprintln!(
        "[whisper] {} samples ({:.1}s)",
        samples.len(),
        samples.len() as f64 / 16000.0
    );

    if samples.is_empty() {
        anyhow::bail!("WAV has no samples");
    }

    // Load model + transcribe.
    let mut engine = fluentspeech_whisper::WhisperEngine::new(&model_path)?;
    let result = engine.transcribe(&samples)?;

    let cleaned = fluentspeech_whisper::rejoin_acronyms(&result.text);
    println!("{cleaned}");
    eprintln!("[whisper] RTF={:.2} (<1 faster than realtime)", result.rtf);
    Ok(())
}
