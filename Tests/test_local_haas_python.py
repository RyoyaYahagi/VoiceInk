from pathlib import Path
import struct
import sys
import tempfile
import threading
import unittest
import wave

RUNTIME_DIR = Path(__file__).resolve().parent.parent / "runtime" / "local-haas"
if str(RUNTIME_DIR) not in sys.path:
    sys.path.insert(0, str(RUNTIME_DIR))

import horizon_punctuation
import transcribe


def _build_wav_bytes(
    *,
    audio_format: int = 1,
    channels: int = 1,
    sample_rate: int = 16000,
    bits_per_sample: int = 16,
    data: bytes = b"",
) -> bytes:
    block_align = channels * (bits_per_sample // 8)
    byte_rate = sample_rate * block_align
    fmt_body = struct.pack(
        "<HHIIHH",
        audio_format,
        channels,
        sample_rate,
        byte_rate,
        block_align,
        bits_per_sample,
    )
    riff_body = (
        b"WAVE"
        + b"fmt "
        + struct.pack("<I", len(fmt_body))
        + fmt_body
        + b"data"
        + struct.pack("<I", len(data))
        + data
    )
    return b"RIFF" + struct.pack("<I", len(riff_body)) + riff_body


class ReadWaveTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory(prefix="voiceink-py-test-")
        self.tmpdir = Path(self._tmpdir.name)

    def tearDown(self) -> None:
        self._tmpdir.cleanup()

    def _write_file(self, name: str, payload: bytes) -> Path:
        path = self.tmpdir / name
        path.write_bytes(payload)
        return path

    def test_valid_16khz_mono_pcm16(self) -> None:
        path = self.tmpdir / "mono16k.wav"
        raw_samples = [0, 16384, -16384, 32767]
        with wave.open(str(path), "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(16000)
            wav.writeframes(struct.pack("<4h", *raw_samples))

        samples, rate = transcribe.read_wave(path)

        self.assertEqual(rate, 16000)
        self.assertEqual(samples.size, 4)
        self.assertAlmostEqual(float(samples[0]), 0.0, places=6)
        self.assertAlmostEqual(float(samples[1]), 0.5, places=6)
        self.assertAlmostEqual(float(samples[2]), -0.5, places=6)
        self.assertAlmostEqual(float(samples[3]), 32767 / 32768.0, places=5)

    def test_stereo_downmixes_to_mono_float32(self) -> None:
        # Left=+0.5, Right=-0.5 should average to 0.0; Left=+0.5, Right=+0.5 -> +0.5.
        payload = _build_wav_bytes(
            channels=2,
            sample_rate=16000,
            bits_per_sample=16,
            data=struct.pack("<4h", 16384, -16384, 16384, 16384),
        )
        path = self._write_file("stereo.wav", payload)

        samples, rate = transcribe.read_wave(path)

        self.assertEqual(rate, 16000)
        self.assertEqual(samples.size, 2)
        self.assertAlmostEqual(float(samples[0]), 0.0, places=6)
        self.assertAlmostEqual(float(samples[1]), 0.5, places=6)

    def test_zero_sample_rate_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=1,
            sample_rate=0,
            bits_per_sample=16,
            data=struct.pack("<2h", 0, 1000),
        )
        path = self._write_file("bad_rate.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_zero_channels_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=0,
            sample_rate=16000,
            bits_per_sample=16,
            data=struct.pack("<2h", 0, 1000),
        )
        path = self._write_file("bad_channels.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_unsupported_bit_depth_raises_value_error(self) -> None:
        payload = _build_wav_bytes(
            channels=1,
            sample_rate=16000,
            bits_per_sample=8,
            data=b"\x80\x80\x80\x80",
        )
        path = self._write_file("pcm8.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_empty_file_raises_value_error(self) -> None:
        path = self._write_file("empty.wav", b"")

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_empty_data_chunk_raises_value_error(self) -> None:
        payload = _build_wav_bytes(channels=1, sample_rate=16000, bits_per_sample=16, data=b"")
        path = self._write_file("no_samples.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)

    def test_truncated_fmt_chunk_raises_value_error(self) -> None:
        # Malformed fmt chunks shorter than 16 bytes should report ValueError rather than struct.error.
        riff_body = (
            b"WAVE"
            + b"fmt "
            + struct.pack("<I", 4)
            + b"\x01\x00\x01\x00"
            + b"data"
            + struct.pack("<I", 4)
            + b"\x00\x00\x00\x00"
        )
        payload = b"RIFF" + struct.pack("<I", len(riff_body)) + riff_body
        path = self._write_file("truncated_fmt.wav", payload)

        with self.assertRaises(ValueError):
            transcribe.read_wave(path)


class HorizonPunctuationTests(unittest.TestCase):
    def test_prepare_strips_marks_but_preserves_numeric_separators(self) -> None:
        text = "価格は1,200円で、3.14時に10:30開始。"
        cleaned, positions = horizon_punctuation.prepare(text)

        self.assertEqual(cleaned, "価格は1,200円で3.14時に10:30開始")
        self.assertEqual(len(cleaned), len(positions))
        self.assertEqual("".join(text[i] for i in positions), cleaned)

    def test_prepare_empty_and_marks_only(self) -> None:
        self.assertEqual(horizon_punctuation.prepare(""), ("", []))
        self.assertEqual(horizon_punctuation.prepare("。、！？"), ("", []))

    def test_insert_predictions_japanese_sentence(self) -> None:
        text = "明日の会議は午前十時に始まります"
        cleaned, positions = horizon_punctuation.prepare(text)
        labels = {6: ",", len(cleaned): "."}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, "明日の会議は、午前十時に始まります。")

    def test_insert_predictions_does_not_duplicate_existing_marks(self) -> None:
        text = "明日の会議は、午前十時に始まります。"
        cleaned, positions = horizon_punctuation.prepare(text)
        labels = {6: ",", len(cleaned): "."}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, text)

    def test_insert_predictions_skips_mid_latin_word_and_zero_label(self) -> None:
        text = "hello world"
        cleaned, positions = horizon_punctuation.prepare(text)
        # Position 2 is inside "hello" (next char 'l' is not whitespace and 'e' is not CJK).
        labels = {2: ",", 5: ",", len(cleaned): "0"}

        result = horizon_punctuation.insert_predictions(text, cleaned, positions, labels)

        self.assertEqual(result, "hello、 world")

    def test_insert_predictions_empty_labels_or_empty_text(self) -> None:
        self.assertEqual(horizon_punctuation.insert_predictions("", "", [], {}), "")
        text = "テスト"
        cleaned, positions = horizon_punctuation.prepare(text)
        self.assertEqual(horizon_punctuation.insert_predictions(text, cleaned, positions, {}), text)

    def test_insert_predictions_rejects_out_of_bounds_or_unknown_label(self) -> None:
        text = "テスト"
        cleaned, positions = horizon_punctuation.prepare(text)

        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {0: "."})
        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {len(cleaned) + 1: "."})
        with self.assertRaises(ValueError):
            horizon_punctuation.insert_predictions(text, cleaned, positions, {1: "!"})

    def test_punctuator_call_handles_empty_whitespace_and_length_cap_without_model(self) -> None:
        # Bypass ONNX/tokenizer initialization to verify pure Python guardrails offline.
        punctuator = horizon_punctuation.Punctuator.__new__(horizon_punctuation.Punctuator)
        punctuator.lock = threading.Lock()
        called = []

        def fake_labels(cleaned: str) -> dict[int, str]:
            called.append(cleaned)
            return {len(cleaned): "."}

        punctuator._labels = fake_labels

        self.assertEqual(punctuator(""), "")
        self.assertEqual(punctuator("   "), "   ")
        self.assertEqual(punctuator("。、"), "。、")
        over_limit = "あ" * 16001
        self.assertEqual(punctuator(over_limit), over_limit)
        self.assertEqual(called, [])

        self.assertEqual(punctuator("音声入力テスト"), "音声入力テスト。")
        self.assertEqual(called, ["音声入力テスト"])


if __name__ == "__main__":
    unittest.main()
