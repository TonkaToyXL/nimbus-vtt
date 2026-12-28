import io
import json
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))

import voice_to_text


@pytest.fixture(autouse=True)
def cli_paths(monkeypatch, tmp_path):
    monkeypatch.setattr(voice_to_text, "SUPPORT_DIR", tmp_path)
    monkeypatch.setattr(voice_to_text, "LOG_PATH", tmp_path / "logs" / "voice.log")


@pytest.mark.parametrize(
    ("transcript", "expected", "event"),
    [
        ("synthetic private dictation", "synthetic private dictation", "transcribed"),
        ("thank you.", "", "phantom filtered"),
        ("", "", "transcribed"),
    ],
)
def test_transcription_logs_only_metadata(monkeypatch, capsys, transcript, expected, event):
    model = Mock(return_value={"text": transcript})
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=model))
    monkeypatch.setattr(
        voice_to_text, "load_audio_mono", lambda path: (np.full(16000, 0.01, dtype=np.float32), 16000)
    )

    assert voice_to_text.transcribe_audio("fixture.wav", {}, mode="off") == (
        expected, expected, voice_to_text.EXIT_OK
    )
    assert model.call_args.kwargs["verbose"] is None
    for output in (capsys.readouterr().err, voice_to_text.LOG_PATH.read_text()):
        assert f"{event} chars={len(transcript)}" in output
        if transcript:
            assert transcript not in output


def test_transcription_error_does_not_log_model_exception_text(monkeypatch, capsys):
    detail = "synthetic private dictation"
    model = Mock(side_effect=ValueError(detail))
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=model))
    monkeypatch.setattr(
        voice_to_text, "load_audio_mono", lambda path: (np.ones(16000, dtype=np.float32), 16000)
    )

    assert voice_to_text.transcribe_audio("fixture.wav", {}) == ("", "", voice_to_text.EXIT_MODEL_ERR)
    for output in (capsys.readouterr().err, voice_to_text.LOG_PATH.read_text()):
        assert "ValueError" in output
        assert detail not in output


@pytest.mark.parametrize(
    ("override", "config", "expected_model", "fails"),
    [
        ("test/override", {"model": "test/config"}, "test/override", False),
        (None, {"model": "test/config"}, "test/config", False),
        (None, {}, voice_to_text.DEFAULT_MODEL, False),
        (None, {}, voice_to_text.DEFAULT_MODEL, True),
    ],
)
def test_prefetch_loads_model_directly(monkeypatch, capsys, override, config, expected_model, fails):
    loader = Mock(side_effect=RuntimeError("model unavailable") if fails else None)
    monkeypatch.setitem(sys.modules, "mlx_whisper.load_models", SimpleNamespace(load_model=loader))

    with pytest.raises(SystemExit) as exc:
        voice_to_text.cmd_prefetch(SimpleNamespace(model=override), config)

    loader.assert_called_once_with(expected_model)
    assert exc.value.code == (voice_to_text.EXIT_MODEL_ERR if fails else voice_to_text.EXIT_OK)
    assert ("prefetch complete" in capsys.readouterr().err) is not fails


@pytest.mark.parametrize("contents", ["null", "[]", '[["language", "fr"]]', '"text"', "{"])
def test_config_falls_back_to_defaults_for_invalid_root(tmp_path, contents):
    path = tmp_path / "config.json"
    path.write_text(contents)

    assert voice_to_text.config_load()["language"] == "en"
    assert path.read_text() == contents


def test_config_creates_and_loads_object(tmp_path):
    path = tmp_path / "config.json"
    assert voice_to_text.config_load()["language"] == "en"
    assert json.loads(path.read_text())["language"] == "en"

    path.write_text('{"language": "fr"}')
    config = voice_to_text.config_load()
    assert config["language"] == "fr"
    assert config["model"] == voice_to_text.DEFAULT_MODEL


@pytest.mark.parametrize("framed", [False, True])
def test_server_rejects_invalid_requests_and_keeps_serving(monkeypatch, tmp_path, framed):
    path = tmp_path / "fixture.wav"
    path.touch()
    transcribe = Mock(return_value=("clean", "raw", voice_to_text.EXIT_OK))
    monkeypatch.setattr(voice_to_text, "preload_model", Mock(return_value=voice_to_text.EXIT_OK))
    monkeypatch.setattr(voice_to_text, "transcribe_audio", transcribe)
    requests = [
        ("{", "invalid json:"),
        ("null", "request must be a JSON object"),
        ("[]", "request must be a JSON object"),
        ('{"audio_path": 1}', "audio_path must be a string"),
        ('{"audio_path": null}', "audio_path must be a string"),
        ("{}", "missing audio_path"),
        ('{"audio_path": ""}', "missing audio_path"),
    ]
    valid = json.dumps({"audio_path": str(path), "mode": "off"})
    stdin = io.StringIO("\n" + "\n".join(line for line, _ in requests) + "\n" + valid + "\n")
    buffer = io.BytesIO()
    with io.TextIOWrapper(buffer, encoding="utf-8") as stdout, monkeypatch.context() as patch:
        patch.setattr(sys, "stdin", stdin)
        patch.setattr(sys, "stdout", stdout)
        voice_to_text.cmd_serve(SimpleNamespace(framed=framed), {})
        buffer.seek(0)
        if framed:
            replies = []
            while header := buffer.read(4):
                replies.append(json.loads(buffer.read(int.from_bytes(header, "big"))))
        else:
            replies = [json.loads(line) for line in buffer]

    assert replies[0] == {"ready": True}
    for (_, error), reply in zip(requests, replies[1:-1], strict=True):
        assert reply["text"] == ""
        assert reply["error"].startswith(error)
    assert replies[-1] == {"text": "clean", "raw": "raw"}
    transcribe.assert_called_once_with(str(path), voice_to_text.config_load(), vad=True, mode="off")


@pytest.mark.parametrize("sample_rate,duration,expected", [(48000, 1, ""), (8000, 2, "thank you."), (16000, 1, "")])
def test_transcription_resamples_audio_and_uses_source_duration(monkeypatch, sample_rate, duration, expected):
    source = np.column_stack((
        np.full(sample_rate * duration, 0.005, dtype=np.float32),
        np.full(sample_rate * duration, 0.015, dtype=np.float32),
    ))
    read = Mock(return_value=(source, sample_rate))
    model = Mock(return_value={"text": "thank you."})
    monkeypatch.setitem(sys.modules, "soundfile", SimpleNamespace(read=read))
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=model))

    assert voice_to_text.transcribe_audio("fixture.wav", {}, mode="off") == (
        expected, expected, voice_to_text.EXIT_OK
    )
    read.assert_called_once_with("fixture.wav", dtype="float32")
    model.assert_called_once()
    waveform = model.call_args.args[0]
    assert waveform.shape == (voice_to_text.SAMPLE_RATE * duration,)
    assert waveform.dtype == np.float32
    assert waveform[len(waveform) // 2] == pytest.approx(0.01, abs=1e-5)


def test_transcription_detects_speech_in_trailing_partial_window(monkeypatch):
    sample_rate = 48000
    source = np.zeros(38400, dtype=np.float32)
    source[24000:] = 0.1
    text = "speech at the end"
    model = Mock(return_value={"text": text})
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=model))
    monkeypatch.setattr(voice_to_text, "load_audio_mono", lambda path: (source, sample_rate))

    assert voice_to_text.compute_rms_from_audio(source, sample_rate) == pytest.approx(0.1)
    assert voice_to_text.transcribe_audio("fixture.wav", {}, mode="off") == (
        text, text, voice_to_text.EXIT_OK
    )
    model.assert_called_once()


def test_transcription_skips_empty_non_native_audio(monkeypatch):
    model = Mock()
    monkeypatch.setitem(sys.modules, "mlx_whisper", SimpleNamespace(transcribe=model))
    monkeypatch.setattr(
        voice_to_text, "load_audio_mono", lambda path: (np.empty(0, dtype=np.float32), 48000)
    )

    assert voice_to_text.transcribe_audio("fixture.wav", {}) == ("", "", voice_to_text.EXIT_OK)
    model.assert_not_called()
