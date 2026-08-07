//! Cross-platform microphone capture → 16 kHz mono f32 → 16-bit PCM WAV.
//!
//! This is the audio foundation for the Tauri port (P2a). It mirrors the Swift
//! `AudioCapture` (`Sources/FluentSpeechCore/Audio/AudioPipeline.swift`):
//!
//! - **RT path (cpal callback):** downmix to mono f32, `memcpy`-style push into a
//!   lock-free SPSC ring ([`rtrb`]). No allocation, no I/O on the audio thread —
//!   the same contract as the Swift `AudioRing.push` (only `memcpy` on the RT tap).
//! - **Consumer thread:** drains the ring, resamples hardware-rate → 16000 Hz mono
//!   via [`rubato`] (the Rust analogue of `AVAudioConverter`), accumulates the
//!   16 kHz f32 stream, then [`write_wav`] encodes it to 16-bit PCM.
//!
//! Mac-first (CoreAudio via cpal) but written portably: the same code path drives
//! Windows WASAPI, Linux ALSA, etc. — the payoff of choosing cpal.
//!
//! > Drop policy note: Swift's `AudioRing` drops *oldest* on overflow. `rtrb` is a
//! > strict SPSC ring whose producer cannot advance the consumer's read index, so we
//! > drop *newest* when the consumer falls behind. The dedicated consumer thread
//! > (resampling is fast) keeps this the idle path; dropped frames are counted and
//! > returned by the caller via the counter handed to [`capture_to_wav`].

use std::fs;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use anyhow::anyhow;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::Sample;
use cpal::{SampleFormat, StreamConfig};
use rubato::Resampler;

/// Target sample rate for the FluentSpeech pipeline (matches Swift `targetSampleRate`).
pub const TARGET_SAMPLE_RATE: u32 = 16_000;

/// Capture from the default input device for `seconds` and write a 16-bit PCM WAV
/// (16 kHz mono) to `out_path`.
///
/// Thin wrapper around [`capture_samples`] + [`write_wav`]: the capture/resample
/// logic lives in [`capture_samples`] so the P2c pipeline can consume raw samples
/// directly in memory without touching the filesystem.
///
/// Build is Mac-first (cpal CoreAudio) but the same code runs on Windows (WASAPI)
/// and Linux (ALSA) without `#[cfg]` — the whole point of choosing cpal.
#[allow(clippy::missing_errors_doc)]
pub fn capture_to_wav(seconds: f64, out_path: &str) -> anyhow::Result<()> {
    let output = capture_samples(seconds)?;
    write_wav(out_path, &output, TARGET_SAMPLE_RATE)
}

/// Capture from the default input device for `seconds` and return the raw
/// 16 kHz mono f32 sample stream, WITHOUT writing a file. This is the entry point
/// the P2c pipeline uses so whisper gets samples directly in memory.
///
/// All capture logging (drop count, captured-frame count) is emitted to stderr —
/// mirrors the Swift `AudioPipeline` diagnostic logging.
#[allow(clippy::missing_errors_doc)]
pub fn capture_samples(seconds: f64) -> anyhow::Result<Vec<f32>> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .ok_or_else(|| anyhow!("no default input device available"))?;

    let supported = device.default_input_config()?;
    let sample_format: SampleFormat = supported.sample_format();
    let hw_rate = supported.sample_rate().0 as f64;
    if hw_rate <= 0.0 {
        return Err(anyhow!("device reported a non-positive sample rate"));
    }
    let channels = supported.channels() as usize;
    let stream_config: StreamConfig = supported.into();

    eprintln!(
        "[audio] tap install: hw {hw_rate}Hz {channels}ch {sample_format} → \
         {TARGET_SAMPLE_RATE}Hz mono f32"
    );

    // ~4 s of hardware-rate mono headroom (mirrors Swift `ringCapacityFrames`).
    let ring_cap = (hw_rate as usize).max(1024) * 4;
    let (mut prod, cons) = rtrb::RingBuffer::<f32>::new(ring_cap);

    let dropped = Arc::new(AtomicUsize::new(0));
    let done = Arc::new(AtomicBool::new(false));

    // Consumer thread: drain ring → resample to 16 kHz mono f32 → accumulate.
    let done_c = Arc::clone(&done);
    let consumer = thread::Builder::new()
        .name("fs-audio-consumer".into())
        .spawn(move || consume(cons, done_c, hw_rate))?;

    // Build the input stream (typed-agnostic raw callback → single closure that
    // handles every cpal SampleFormat, so the producer is captured once).
    let dropped_cb = Arc::clone(&dropped);
    let stream = device.build_input_stream_raw(
        &stream_config,
        sample_format,
        move |data: &cpal::Data, _: &cpal::InputCallbackInfo| {
            push_mono(&mut prod, &dropped_cb, data, channels);
        },
        |err| eprintln!("[audio] stream error: {err}"),
        None,
    );
    // If stream construction fails, signal the consumer so it can exit instead of
    // hanging forever waiting on `done`.
    let stream = match stream {
        Ok(s) => s,
        Err(e) => {
            done.store(true, Ordering::Relaxed);
            let _ = consumer.join();
            return Err(anyhow::Error::new(e).context("building cpal input stream failed"));
        }
    };

    stream.play()?;
    eprintln!("[audio] capturing for {seconds}s …");

    thread::sleep(Duration::from_secs_f64(seconds));

    // Stop producing, then let the consumer drain + flush.
    done.store(true, Ordering::Relaxed);
    drop(stream);

    let output = match consumer.join() {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => return Err(e),
        Err(panic) => std::panic::resume_unwind(panic),
    };

    let dropped_total = dropped.load(Ordering::Relaxed);
    if dropped_total > 0 {
        eprintln!("[audio] WARNING: {dropped_total} mic frames dropped to ring overflow");
    }
    eprintln!(
        "[audio] captured {} frames ({:.3}s @ {TARGET_SAMPLE_RATE}Hz)",
        output.len(),
        output.len() as f64 / f64::from(TARGET_SAMPLE_RATE)
    );

    Ok(output)
}

/// RT-safe producer: downmix `data` (any cpal sample format) to mono f32 and push
/// into the ring. No allocation — the only shared-state writes are rtrb's lock-free
/// `push` and a relaxed atomic for the drop counter (mirrors Swift `totalDroppedFrames`).
fn push_mono(
    prod: &mut rtrb::Producer<f32>,
    dropped: &AtomicUsize,
    data: &cpal::Data,
    channels: usize,
) {
    let nch = channels.max(1);
    let inv = 1.0_f32 / nch as f32;

    // `Data::as_slice::<T>` returns Some only when T's format matches the host's,
    // so exactly one arm runs. Covers every format cpal exposes (i8/i16/i32/i64,
    // u8/u16/u32/u64, f32, f64) — the i16/i32/f32 the task names, plus the rest
    // for free, all via cpal's `Sample::to_sample::<f32>()`.
    macro_rules! downmix {
        ($t:ty) => {
            if let Some(typed) = data.as_slice::<$t>() {
                for frame in typed.chunks_exact(nch) {
                    let mut acc = 0.0_f32;
                    for &s in frame {
                        acc += s.to_sample::<f32>();
                    }
                    if prod.push(acc * inv).is_err() {
                        dropped.fetch_add(1, Ordering::Relaxed);
                    }
                }
                return;
            }
        };
    }
    downmix!(i8);
    downmix!(i16);
    downmix!(i32);
    downmix!(i64);
    downmix!(u8);
    downmix!(u16);
    downmix!(u32);
    downmix!(u64);
    downmix!(f32);
    downmix!(f64);
}

/// Consumer: drain the ring, resample `hw_rate` → 16 kHz mono f32 via rubato,
/// and return the accumulated 16 kHz samples.
fn consume(
    mut cons: rtrb::Consumer<f32>,
    done: Arc<AtomicBool>,
    hw_rate: f64,
) -> anyhow::Result<Vec<f32>> {
    let ratio = f64::from(TARGET_SAMPLE_RATE) / hw_rate;
    let params = rubato::SincInterpolationParameters {
        sinc_len: 256,
        f_cutoff: 0.95,
        oversampling_factor: 128,
        interpolation: rubato::SincInterpolationType::Cubic,
        window: rubato::WindowFunction::BlackmanHarris2,
    };
    // Fixed input chunk: rubato's `process` requires exactly `input_frames_next()`
    // frames per call. 1024 is a small, CPU-friendly granularity for the
    // non-realtime consumer thread.
    let chunk_in = 1024_usize;
    let mut resampler = rubato::SincFixedIn::<f32>::new(ratio, 2.0, params, chunk_in, 1)?;

    let mut accum: Vec<f32> = Vec::with_capacity(chunk_in * 4);
    let mut output: Vec<f32> = Vec::new();
    let mut needed = resampler.input_frames_next();

    loop {
        // Drain whatever the producer has queued.
        while let Ok(s) = cons.pop() {
            accum.push(s);
        }
        // Resample every full chunk we currently have. No reset between chunks:
        // rubato's FIR delay line + phase accumulator must carry across calls
        // (same rationale as the Swift `AVAudioConverter` no-reset comment).
        while accum.len() >= needed {
            let out = {
                let chunk = &accum[..needed];
                resampler.process(&[chunk], None)?
            };
            for ch in &out {
                output.extend_from_slice(ch);
            }
            drop(accum.drain(..needed));
            needed = resampler.input_frames_next();
        }
        if done.load(Ordering::Relaxed) {
            break;
        }
        thread::sleep(Duration::from_millis(5));
    }

    // Flush a trailing partial chunk, then drain the resampler's delay line.
    if !accum.is_empty() {
        let out = resampler.process_partial(Some(&[accum.as_slice()]), None)?;
        for ch in &out {
            output.extend_from_slice(ch);
        }
    }
    for _ in 0..16 {
        let out = resampler.process_partial::<Vec<f32>>(None, None)?;
        let more: usize = out.iter().map(Vec::len).sum();
        if more == 0 {
            break;
        }
        for ch in &out {
            output.extend_from_slice(ch);
        }
    }

    Ok(output)
}

// ---------------------------------------------------------------------------
// WAV writer (pure / unit-testable)
// ---------------------------------------------------------------------------

/// Build a 44-byte canonical 16-bit PCM WAV header for `num_samples` frames of
/// `sample_rate` Hz `channels`-channel audio. Pure: no I/O, so it is unit-tested
/// without a microphone.
#[allow(clippy::module_name_repetitions)]
pub fn wav_header(num_samples: u32, sample_rate: u32, channels: u16) -> [u8; 44] {
    let bits_per_sample: u16 = 16;
    let bytes_per_sample = u32::from(bits_per_sample) / 8;
    let channels_u32 = u32::from(channels);
    let block_align = channels * (bits_per_sample / 8);
    let byte_rate = sample_rate * channels_u32 * bytes_per_sample;
    let data_bytes = num_samples * bytes_per_sample * channels_u32;

    let mut h = [0u8; 44];
    let w = &mut &mut h[..];
    w.write_all(b"RIFF").expect("44-byte slice");
    w.write_all(&(36 + data_bytes).to_le_bytes())
        .expect("44-byte slice");
    w.write_all(b"WAVE").expect("44-byte slice");
    w.write_all(b"fmt ").expect("44-byte slice");
    w.write_all(&16u32.to_le_bytes()).expect("44-byte slice"); // PCM fmt chunk size
    w.write_all(&1u16.to_le_bytes()).expect("44-byte slice"); // PCM format
    w.write_all(&channels.to_le_bytes()).expect("44-byte slice");
    w.write_all(&sample_rate.to_le_bytes())
        .expect("44-byte slice");
    w.write_all(&byte_rate.to_le_bytes())
        .expect("44-byte slice");
    w.write_all(&block_align.to_le_bytes())
        .expect("44-byte slice");
    w.write_all(&bits_per_sample.to_le_bytes())
        .expect("44-byte slice");
    w.write_all(b"data").expect("44-byte slice");
    w.write_all(&data_bytes.to_le_bytes())
        .expect("44-byte slice");
    h
}

/// Encode `samples` (f32 in [-1,1]) as a 16-bit PCM mono WAV at `sample_rate`.
fn write_wav(path: &str, samples: &[f32], sample_rate: u32) -> anyhow::Result<()> {
    let mut f = fs::File::create(path)?;
    let header = wav_header(samples.len() as u32, sample_rate, 1);
    f.write_all(&header)?;

    // f32 → i16 PCM, clamped. Stream the bytes so we never hold a second copy.
    let mut buf = [0u8; 2];
    for &s in samples {
        let v = (s.clamp(-1.0, 1.0) * 32767.0).round() as i16;
        buf.copy_from_slice(&v.to_le_bytes());
        f.write_all(&buf)?;
    }
    f.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::wav_header;

    fn le_u32(h: &[u8], i: usize) -> u32 {
        u32::from_le_bytes(h[i..i + 4].try_into().unwrap())
    }
    fn le_u16(h: &[u8], i: usize) -> u16 {
        u16::from_le_bytes(h[i..i + 2].try_into().unwrap())
    }

    #[test]
    fn wav_header_one_second_16k_mono() {
        // 1 second of 16 kHz mono = 16000 samples.
        let h = wav_header(16_000, 16_000, 1);
        assert_eq!(h.len(), 44);
        assert_eq!(&h[0..4], b"RIFF");
        assert_eq!(&h[8..12], b"WAVE");
        assert_eq!(&h[12..16], b"fmt ");
        assert_eq!(&h[36..40], b"data");
        // fmt chunk size = 16
        assert_eq!(le_u32(&h, 16), 16);
        // PCM
        assert_eq!(le_u16(&h, 20), 1);
        // mono
        assert_eq!(le_u16(&h, 22), 1);
        // 16000 Hz
        assert_eq!(le_u32(&h, 24), 16_000);
        // byte rate = 16000 * 1 * 2 = 32000
        assert_eq!(le_u32(&h, 28), 32_000);
        // block align = 1 * 2 = 2
        assert_eq!(le_u16(&h, 32), 2);
        // 16 bits
        assert_eq!(le_u16(&h, 34), 16);
        // data bytes = 16000 * 2 = 32000
        assert_eq!(le_u32(&h, 40), 32_000);
        // RIFF chunk size = 36 + 32000 = 32036
        assert_eq!(le_u32(&h, 4), 32_036);
    }

    #[test]
    fn wav_header_empty_and_stereo_scales() {
        // Empty: data_bytes=0, riff chunk=36.
        let h = wav_header(0, 16_000, 1);
        assert_eq!(le_u32(&h, 40), 0);
        assert_eq!(le_u32(&h, 4), 36);

        // Stereo 48k, 100 frames: data_bytes = 100 * 2ch * 2 bytes = 400.
        let h = wav_header(100, 48_000, 2);
        assert_eq!(le_u16(&h, 22), 2); // channels
        assert_eq!(le_u32(&h, 24), 48_000); // rate
        assert_eq!(le_u32(&h, 28), 48_000 * 2 * 2); // byte rate
        assert_eq!(le_u16(&h, 32), 2 * 2); // block align
        assert_eq!(le_u32(&h, 40), 400); // data bytes
        assert_eq!(le_u32(&h, 4), 36 + 400); // riff chunk
    }
}
