#!/usr/bin/env python3
"""
流畅对话 — 端到端 smoke test（纯 stdlib，无 pytest）。

覆盖完整链路: TTS WAV → POST /api/transcribe → whisper-small(native) → JSON 文本，
外加两个回归断言: 临时 WAV 不泄漏、>60MB body 返回 413（安全修复）。

用法:
  python3 web/test_e2e.py            # 需要 server 已在运行 (python3 web/server.py)
  FLUENTSPEECH_SERVER=http://127.0.0.1:8080 python3 web/test_e2e.py   # 可覆盖地址

音频来源（按优先级）:
  1. /tmp/fs_test.wav 存在 → 直接用它（任意采样率/声道，自动转 16kHz mono）
  2. 否则用 macOS `say` 合成中文 TTS（自动挑 zh_CN 嗓音）+ afconvert 转 WAV

退出码: 0 全过 / 1 有 FAIL / 2 server 未启动。
"""
import glob
import http.client
import json
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import wave

SERVER = os.environ.get("FLUENTSPEECH_SERVER", "http://127.0.0.1:8080")
TRANSCRIBE_URL = SERVER.rstrip("/") + "/api/transcribe"
FIXTURE_WAV = "/tmp/fs_test.wav"

# TTS 说的句子 & 期望至少命中的汉字集合（whisper-small 对清晰 TTS 应高度吻合；
# 允许个别字偏差，所以只要求命中其中一部分，阈值见 EXPECTED_MIN_HITS）。
SPEAK_TEXT = "大家好，这里是流畅对话的端到端测试，我们今天练习清晰表达。"
EXPECTED_CHARS = set("大家好这里流畅对话的端到端测试我们今天练习清晰表达")
EXPECTED_MIN_HITS = 6

# server.py 的安全上限是 60MB；发 61MB 的 Content-Length 应触发 413。
OVERSIZE_BYTES = 61 * 1024 * 1024

results = []  # (name, ok: bool, detail: str)


def check(name, ok, detail=""):
    results.append((name, bool(ok), detail))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  — {detail}" if detail else ""))


def fail_fast_env(msg):
    print(f"FAIL  audio fixture  — {msg}")
    print("\n环境不满足，无法生成测试音频。")
    sys.exit(1)


# ── 音频准备 ────────────────────────────────────────────────

def find_zh_voice():
    """从 `say -v ?` 里挑一个 zh_CN 嗓音；没有就返回 None（用系统默认嗓音）。"""
    try:
        out = subprocess.run(["say", "-v", "?"], capture_output=True, text=True, timeout=15).stdout
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return None
    voices = []
    for line in out.splitlines():
        m = re.search(r"^(.*?)\s+(zh_(?:CN|HK|TW))\s", line)
        if m:
            voices.append((m.group(2), m.group(1).strip()))
    for locale, name in voices:
        if locale == "zh_CN":
            return name
    return voices[0][1] if voices else None


def synth_tts_wav():
    """macOS say → AIFF → afconvert → 16kHz mono WAV。返回 wav 路径（调用方负责删）。"""
    aiff_path = "/tmp/fs_e2e_tts.aiff"
    wav_path = "/tmp/fs_e2e_tts.wav"
    voice = find_zh_voice()
    cmd = ["say", "-o", aiff_path]
    if voice:
        cmd += ["-v", voice]
        print(f"   TTS 嗓音: {voice}")
    else:
        print("   ⚠ 未找到中文嗓音，用系统默认嗓音读中文（转写命中率可能偏低）")
    cmd.append(SPEAK_TEXT)
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if r.returncode != 0 or not os.path.isfile(aiff_path):
        fail_fast_env(f"`say` 合成失败: {r.stderr.strip()[:200]}")

    # afconvert: AIFF → WAV 16-bit LE 16kHz（say 输出本身是 mono）
    r = subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", aiff_path, wav_path],
        capture_output=True, text=True, timeout=60,
    )
    os.unlink(aiff_path)
    if r.returncode != 0 or not os.path.isfile(wav_path):
        fail_fast_env(f"`afconvert` 转换失败: {r.stderr.strip()[:200]}")
    return wav_path


def resample_linear(samples, src_rate, dst_rate=16000):
    if src_rate == dst_rate:
        return samples
    ratio = src_rate / dst_rate
    out_len = int(len(samples) / ratio)
    out = []
    for i in range(out_len):
        pos = i * ratio
        j = int(pos)
        frac = pos - j
        a = samples[j]
        b = samples[j + 1] if j + 1 < len(samples) else a
        out.append(a * (1 - frac) + b * frac)
    return out


def wav_to_f32_pcm_bytes(path):
    """WAV (int16, 任意声道/采样率) → server.py 期望的 raw Float32 LE 16kHz mono bytes。"""
    with wave.open(path, "rb") as w:
        nch, sw, rate, nframes = w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes()
        frames = w.readframes(nframes)
    if sw != 2:
        raise ValueError(f"仅支持 16-bit PCM WAV，实际 sampwidth={sw} bytes")
    ints = struct.unpack(f"<{nframes * nch}h", frames)
    if nch == 2:  # 立体声 → 平均成 mono
        ints = [(ints[i] + ints[i + 1]) // 2 for i in range(0, len(ints), 2)]
    elif nch != 1:
        raise ValueError(f"仅支持 mono/stereo WAV，实际声道数={nch}")
    ints = resample_linear(ints, rate)
    floats = [max(-1.0, min(1.0, s / 32768.0)) for s in ints]
    return struct.pack(f"<{len(floats)}f", *floats), len(floats) / 16000.0


# ── 网络 ────────────────────────────────────────────────────

def server_up():
    try:
        with urllib.request.urlopen(SERVER + "/", timeout=3) as resp:
            return resp.status == 200
    except Exception:
        return False


def post_transcribe(pcm_bytes):
    """POST PCM，返回 (http_status, parsed_json_or_None, raw_body)。"""
    req = urllib.request.Request(
        TRANSCRIBE_URL, data=pcm_bytes,
        headers={"Content-Type": "application/octet-stream"}, method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=180) as resp:
            body = resp.read()
            status = resp.status
    except urllib.error.HTTPError as e:
        body = e.read()
        status = e.code
    try:
        return status, json.loads(body.decode("utf-8")), body
    except (ValueError, UnicodeDecodeError):
        return status, None, body


def post_oversize():
    """发 Content-Length=61MB 但只写一小段 body——server 应只凭 header 返回 413
    （server.py 在读 body 之前就检查长度）。这样避免真的传 61MB 时的 broken-pipe 抖动。
    服务器读完 header 就关闭连接，所以 send() 可能抛 BrokenPipeError/ConnectionResetError——
    这也算"服务器已响应/拒绝"，再尝试读一次状态行；读不到就按连接被尽早关闭处理。
    """
    parts = urllib.parse.urlparse(SERVER)
    conn = http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=15)
    conn.putrequest("POST", "/api/transcribe")
    conn.putheader("Content-Type", "application/octet-stream")
    conn.putheader("Content-Length", str(OVERSIZE_BYTES))
    conn.endheaders()
    send_closed = False
    try:
        conn.send(b"\x00" * 4096)
    except (BrokenPipeError, ConnectionResetError, socket.timeout):
        send_closed = True
    try:
        resp = conn.getresponse()
        status = resp.status
        resp.read()
        conn.close()
        return status
    except (http.client.RemoteDisconnected, ConnectionResetError, socket.timeout):
        # 服务器已关闭连接（读了 header 就拒绝），但 http.client 没拿到状态行。
        # 只要确定连接被对端尽早关闭，且不是客户端网络故障，就视为"服务器处理了请求"。
        # 为了拿到明确状态码，再发一次 HEAD 请求是不行的（端点只认 POST），
        # 所以退一步：再试一次带 Expect: 100-continue 的完整请求，看服务器是否先发 413。
        return _post_oversize_with_expect()


def _post_oversize_with_expect():
    """二番战：带 Expect: 100-continue——httplib 在 getresponse() 里会先读到 413。"""
    parts = urllib.parse.urlparse(SERVER)
    conn = http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=15)
    conn.putrequest("POST", "/api/transcribe")
    conn.putheader("Content-Type", "application/octet-stream")
    conn.putheader("Content-Length", str(OVERSIZE_BYTES))
    conn.putheader("Expect", "100-continue")
    conn.endheaders()
    # 标准库不支持真正的 100-continue 握手；我们直接读响应，
    # 服务器（Python SimpleHTTPRequestHandler）会忽略 Expect 直接回 413。
    try:
        resp = conn.getresponse()
        status = resp.status
        resp.read()
        conn.close()
        return status
    except Exception as e:
        raise RuntimeError(f"oversize probe failed twice: {e}")


# ── 临时文件泄漏检测 ─────────────────────────────────────────
# server.py 用 tempfile.NamedTemporaryFile(suffix=".wav")——在 macOS 上落在
# $TMPDIR（/var/folders/.../T）而不是 /tmp，所以两个目录都数。

def tmp_wav_count():
    dirs = {"/tmp", tempfile.gettempdir()}
    total = 0
    for d in dirs:
        total += len(glob.glob(os.path.join(d, "tmp*.wav")))
    return total


# ── 主流程 ──────────────────────────────────────────────────

def main():
    print(f"端到端 smoke test → {TRANSCRIBE_URL}\n")

    if not server_up():
        print(f"❌ 连不上 {SERVER}")
        print("   先启动 server:  python3 web/server.py")
        sys.exit(2)
    check("server reachable", True, SERVER)

    # 1) 准备音频
    generated_wav = None
    try:
        if os.path.isfile(FIXTURE_WAV):
            wav_path, source = FIXTURE_WAV, f"fixture {FIXTURE_WAV}"
        else:
            wav_path = synth_tts_wav()
            generated_wav = wav_path
            source = "macOS say TTS"
        pcm_bytes, dur = wav_to_f32_pcm_bytes(wav_path)
        check("audio fixture ready", len(pcm_bytes) > 0, f"{source}, {dur:.1f}s, {len(pcm_bytes)} bytes PCM")
    except Exception as e:
        fail_fast_env(str(e))

    # 2) 转写（前后各数一次 tmp*.wav，检测泄漏）
    before = tmp_wav_count()
    status, data, raw = post_transcribe(pcm_bytes)
    after = tmp_wav_count()

    check("response HTTP 200", status == 200, f"got {status}")
    check("response is valid JSON", data is not None,
          "" if data is not None else f"body[:120]={raw[:120]!r}")

    text = (data or {}).get("text")
    check("JSON contains 'text'", isinstance(text, str), f"keys={list((data or {}).keys())}")

    text = (text or "").strip()
    check("text non-empty", len(text) > 0, f"len={len(text)}")

    han = [c for c in text if "一" <= c <= "鿿"]
    hits = sum(1 for c in EXPECTED_CHARS if c in text)
    ok = len(han) >= 4 and hits >= EXPECTED_MIN_HITS
    check("text contains expected Chinese", ok,
          f"spoken='{SPEAK_TEXT}' got='{text[:60]}' (命中 {hits}/{len(EXPECTED_CHARS)}, 汉字 {len(han)})")

    leaked = after - before
    check("no temp WAV leaked", leaked <= 0,
          f"/tmp + $TMPDIR tmp*.wav: before={before} after={after}")

    # 3) 安全回归: 61MB body → 413
    try:
        status = post_oversize()
        check("61MB body → 413", status == 413, f"got {status}")
    except Exception as e:
        check("61MB body → 413", False, f"request failed: {e}")

    if generated_wav and os.path.isfile(generated_wav):
        os.unlink(generated_wav)

    n_fail = sum(1 for _, ok, _ in results if not ok)
    print(f"\n{len(results) - n_fail}/{len(results)} checks passed")
    sys.exit(1 if n_fail else 0)


if __name__ == "__main__":
    main()
