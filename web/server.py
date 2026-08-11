#!/usr/bin/env python3
"""
流畅对话 — 本地后端服务器。
浏览器 UI + 原生 Metal Whisper（不走 CDN，不下载模型，零跨域）。

用法:
  python3 server.py          # 默认 8080
  然后浏览器打开 http://localhost:8080
"""
import json
import os
import struct
import subprocess
import sys
import tempfile
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler

ROOT = os.path.dirname(os.path.abspath(__file__))
WHISPER_BIN = os.path.join(ROOT, "..", "rust", "target", "release", "transcribe")
MODEL_PATH = os.path.expanduser("~/Library/Application Support/FluentSpeech/models/ggml-small.bin")

# 安全限制：最多接受 60MB 音频（约 20 分钟 16kHz Float32）。
# 防止恶意/意外超大 body 导致内存耗尽。
MAX_AUDIO_BYTES = 60 * 1024 * 1024


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)

    def do_POST(self):
        if self.path == "/api/transcribe":
            self._handle_transcribe()
        else:
            self.send_error(404)

    def _handle_transcribe(self):
        try:
            content_length = int(self.headers["Content-Length"])
            if content_length > MAX_AUDIO_BYTES:
                self.send_error(413, "Payload Too Large", f"音频过大（>{MAX_AUDIO_BYTES // (1024*1024)}MB）")
                return
            raw = self.rfile.read(content_length)

            # raw = 16kHz mono Float32 PCM bytes → write as WAV
            wav_path = self._pcm_to_wav(raw)
            if not wav_path:
                self._json_error("invalid audio data")
                return

            try:
                # Run native whisper (Metal-accelerated)
                text = self._run_whisper(wav_path)
            finally:
                # 无论成败，都删掉临时 WAV（否则泄漏到 /tmp）
                if os.path.exists(wav_path):
                    os.unlink(wav_path)

            self._json({"text": text})
        except Exception as e:
            self._json_error(str(e))

    def _pcm_to_wav(self, raw_bytes: bytes):
        """raw Float32 LE bytes (16kHz mono) → 16-bit PCM WAV file."""
        n_samples = len(raw_bytes) // 4
        if n_samples == 0:
            return None

        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            path = f.name
            samples = struct.unpack(f"<{n_samples}f", raw_bytes)
            # Clamp + convert to int16
            pcm = [int(max(-1.0, min(1.0, s)) * 32767) for s in samples]

            data = struct.pack(f"<{n_samples}h", *pcm)
            data_size = len(data)
            sample_rate = 16000

            header = struct.pack(
                "<4sI4s4sIHHIIHH4sI",
                b"RIFF",
                36 + data_size,
                b"WAVE",
                b"fmt ",
                16,
                1,          # PCM
                1,          # mono
                sample_rate,
                sample_rate * 2,  # byte rate
                2,          # block align
                16,         # bits per sample
                b"data",
                data_size,
            )
            f.write(header)
            f.write(data)
        return path

    def _run_whisper(self, wav_path: str) -> str:
        env = os.environ.copy()
        env["PATH"] = os.path.expanduser("~/Library/Python/3.9/bin") + ":" + env.get("PATH", "")
        result = subprocess.run(
            [WHISPER_BIN, wav_path, MODEL_PATH],
            capture_output=True,
            text=True,
            timeout=120,
            env=env,
        )
        if result.returncode != 0:
            raise RuntimeError(f"whisper failed: {result.stderr[-200:]}")
        return result.stdout.strip()

    def _json(self, data):
        body = json.dumps(data, ensure_ascii=False).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json_error(self, msg):
        body = json.dumps({"error": msg}, ensure_ascii=False).encode()
        self.send_response(500)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        print(f"[server] {args[0]}", file=sys.stderr)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
    if not os.path.isfile(WHISPER_BIN):
        print(f"❌ 找不到 whisper binary: {WHISPER_BIN}", file=sys.stderr)
        print("   先运行: cd rust && cargo build --release -p fluentspeech-whisper", file=sys.stderr)
        sys.exit(1)
    if not os.path.isfile(MODEL_PATH):
        print(f"⚠️ 模型不存在: {MODEL_PATH}", file=sys.stderr)
        print("   首次会自动下载 ~466MB", file=sys.stderr)
    print(f"✔ 流畅对话 web server → http://localhost:{port}")
    print(f"   whisper: {WHISPER_BIN}")
    print(f"   model:   {MODEL_PATH}")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
