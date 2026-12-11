"""Offline recognition worker. Loads only bundled code and verified local model data."""
import argparse
import ctypes as c
import json
import os
from pathlib import Path
import select
import struct
import sys
import threading
import time

# -I excludes both the working directory and PYTHONPATH; allow only this bundled directory.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from horizon_punctuation import Punctuator


def read_wave(path):
    import numpy as np
    # The app passes PCM WAV; handle integer, float and WAVE_FORMAT_EXTENSIBLE from imports too.
    with open(path, 'rb') as stream:
        if stream.read(4) != b'RIFF': raise ValueError('Expected PCM WAVE audio')
        stream.read(4)
        if stream.read(4) != b'WAVE': raise ValueError('Expected WAVE audio')
        fmt, audio = None, None
        while header := stream.read(8):
            if len(header) != 8: raise ValueError('Truncated WAVE header')
            kind, size = struct.unpack('<4sI', header)
            if kind == b'fmt ': fmt = stream.read(size)
            elif kind == b'data': audio = stream.read(size)
            else: stream.seek(size, 1)
            if size % 2: stream.seek(1, 1)
            if fmt is not None and audio is not None: break
    if fmt is None or audio is None: raise ValueError('Missing WAVE data')
    if len(fmt) < 16: raise ValueError('Truncated WAVE format')
    kind, channels, rate, _, _, bits = struct.unpack_from('<HHIIHH', fmt)
    if kind == 0xfffe and len(fmt) >= 40: kind = struct.unpack_from('<H', fmt, 24)[0]
    if channels < 1 or rate < 1: raise ValueError('Invalid WAVE format')
    if kind == 3 and bits == 32: samples = np.frombuffer(audio, dtype='<f4')
    elif kind == 1 and bits in (16, 32):
        samples = np.frombuffer(audio, dtype='<i2' if bits == 16 else '<i4').astype(np.float32) / (2 ** (bits - 1))
    elif kind == 1 and bits == 24:
        raw = np.frombuffer(audio, dtype=np.uint8).reshape(-1, 3).astype(np.int32)
        values = raw[:, 0] | (raw[:, 1] << 8) | (raw[:, 2] << 16)
        samples = ((values ^ 0x800000) - 0x800000).astype(np.float32) / 8388608
    else: raise ValueError('Unsupported PCM WAVE format')
    samples = np.ascontiguousarray(samples.reshape(-1, channels).mean(axis=1), dtype=np.float32)
    if not samples.size or not np.isfinite(samples).all(): raise ValueError('Invalid audio samples')
    return samples, rate


class SpeechRecognizer:
    def __init__(self, library, model_path):
        lib = c.CDLL(str(library))

        def bind(name, args, result=c.c_int):
            function = getattr(lib, name)
            function.argtypes, function.restype = args, result
            return function

        ptr, ptrptr = c.c_void_p, c.POINTER(c.c_void_p)
        self._last_error = bind('speech_last_error', [], c.c_char_p)
        load = bind('speech_model_load', [c.c_char_p, ptr, ptrptr])
        self._free_model = bind('speech_model_free', [ptr], None)
        self._new_request = bind('speech_request_new', [ptr, ptrptr])
        self._free_request = bind('speech_request_free', [ptr], None)
        self._audio = bind('speech_request_set_audio', [ptr, c.POINTER(c.c_float), c.c_size_t, c.c_int])
        self._transcribe = bind('speech_transcribe', [ptr])
        self._result = bind('speech_request_result', [ptr], ptr)
        self._text = bind('speech_result_text', [ptr], c.c_char_p)
        if lib.speech_api_version_major() != 4:
            raise RuntimeError('Unsupported speech API')
        self._model = ptr()
        self._check(load(os.fsencode(model_path), None, c.byref(self._model)))

    def _check(self, status):
        if status != 0:
            raise RuntimeError((self._last_error() or b'Recognition failed').decode())

    def transcribe(self, audio_path):
        samples, rate = read_wave(audio_path)
        request = c.c_void_p()
        try:
            self._check(self._new_request(self._model, c.byref(request)))
            self._check(
                self._audio(request, samples.ctypes.data_as(c.POINTER(c.c_float)), samples.size, rate)
            )
            self._check(self._transcribe(request))
            return (self._text(self._result(request)) or b'').decode('utf-8')
        finally:
            self._free_request(request)

    def close(self):
        if self._model:
            self._free_model(self._model)
            self._model = c.c_void_p()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()


def recognize(library, model_path, audio_path):
    with SpeechRecognizer(library, model_path) as recognizer:
        return recognizer.transcribe(audio_path)


def _format_transcription(original, get_punctuator, request_id=None):
    # Skip loading Horizon ONNX when ASR produced nothing; empty audio should not pay model-init cost.
    if not original or not original.strip():
        payload = {'text': '', 'punctuation': 'unchanged'}
    else:
        # Never silently mark incomplete punctuation as success.
        punctuated = get_punctuator()(original)
        payload = {'text': punctuated, 'punctuation': 'applied' if original != punctuated else 'unchanged'}
    if request_id is not None:
        payload['id'] = request_id
    return payload


class _IdleLineReader:
    """Read newline-delimited UTF-8 lines directly from a pipe FD so select() never misses buffered bytes."""

    def __init__(self, stream):
        self._fd = stream.fileno()
        self._buffer = bytearray()

    def readline(self, timeout):
        deadline = None if timeout is None or timeout <= 0 else time.monotonic() + timeout
        while True:
            newline = self._buffer.find(b'\n')
            if newline != -1:
                line = bytes(self._buffer[:newline + 1])
                del self._buffer[:newline + 1]
                return line.decode('utf-8')
            remaining = None if deadline is None else max(0.0, deadline - time.monotonic())
            if deadline is not None and remaining == 0.0:
                return None
            ready, _, _ = select.select([self._fd], [], [], remaining)
            if not ready:
                return None
            chunk = os.read(self._fd, 4096)
            if not chunk:
                if self._buffer:
                    line = bytes(self._buffer)
                    self._buffer.clear()
                    return line.decode('utf-8')
                return ''
            self._buffer.extend(chunk)


def run_worker(library, model_path, horizon_dir, idle_timeout):
    punctuator = None

    def get_punctuator():
        nonlocal punctuator
        if punctuator is None:
            punctuator = Punctuator(horizon_dir)
        return punctuator

    reader = _IdleLineReader(sys.stdin)
    with SpeechRecognizer(library, model_path) as recognizer:
        while True:
            raw_line = reader.readline(idle_timeout)
            # Exit cleanly on either idle timeout (None) or parent pipe EOF ('').
            if raw_line is None or raw_line == '':
                break
            stripped = raw_line.strip()
            if not stripped:
                continue
            request_id = None
            try:
                request = json.loads(stripped)
                if not isinstance(request, dict):
                    raise ValueError('Invalid request payload')
                if request.get('cmd') == 'shutdown':
                    break
                request_id = request.get('id')
                audio_path = request.get('audio')
                if not audio_path:
                    raise ValueError('Missing audio path')
                original = recognizer.transcribe(Path(audio_path))
                response = _format_transcription(original, get_punctuator, request_id=request_id)
            except Exception as error:
                # Do not emit recognized text or arbitrary input values in diagnostics.
                response = {'error': type(error).__name__}
                if request_id is not None:
                    response['id'] = request_id
            print(json.dumps(response, ensure_ascii=False), flush=True)


def monitor_parent(parent):
    while True:
        time.sleep(1)
        if os.getppid() != parent: os._exit(1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--models', type=Path, required=True)
    parser.add_argument('--audio', type=Path)
    parser.add_argument('--worker', action='store_true')
    parser.add_argument('--idle-timeout', type=float, default=60.0)
    args = parser.parse_args()

    root = Path(__file__).resolve().parent
    library = root / 'libspeech.4.dylib'
    haas_model = args.models / 'HaaS/Haas-616M-ja-v1.0-Q4_K.gguf'
    horizon_dir = args.models / 'Horizon'

    if args.worker:
        run_worker(library, haas_model, horizon_dir, args.idle_timeout)
        return

    if args.audio is None:
        parser.error('--audio is required unless --worker is set')

    threading.Thread(target=monitor_parent, args=(os.getppid(),), daemon=True).start()
    original = recognize(library, haas_model, args.audio)
    result = _format_transcription(original, lambda: Punctuator(horizon_dir))
    print(json.dumps(result, ensure_ascii=False), flush=True)


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        # Do not emit recognized text or arbitrary input values in diagnostics.
        print(json.dumps({'error': type(error).__name__}), flush=True)
        sys.exit(1)
