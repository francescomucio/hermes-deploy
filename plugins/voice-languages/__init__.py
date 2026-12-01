"""Restrict local Whisper language detection to the user's languages.

Hermes's default `stt.language: en` forces English, which makes Whisper
TRANSLATE Italian speech; clearing it enables auto-detect over all ~100
languages, and the `base` model then labels short Italian clips as French
(2026-12-01). This hook runs Whisper's own language detection on the clip,
keeps only the allowed languages, and hands the winner to the transcription
as an explicit `language`. Fail-open: any error leaves Hermes's default.
"""

import logging
import os

logger = logging.getLogger(__name__)

ALLOWED = tuple(
    code.strip().lower()
    for code in os.getenv("STT_LANGUAGES", "it,en").split(",")
    if code.strip()
)


def pick_language(*, file_path=None, provider=None, model=None, language=None, **_):
    if provider != "local" or (isinstance(language, str) and language.strip()):
        return None  # cloud STT, or a language set explicitly in config: leave it
    if len(ALLOWED) < 2:
        return {"language": ALLOWED[0]} if ALLOWED else None
    try:
        from faster_whisper.audio import decode_audio
        from tools.transcription_tools import _get_or_load_local_model, _load_stt_config

        local_cfg = _load_stt_config().get("local") or {}
        whisper = _get_or_load_local_model(model or local_cfg.get("model") or "base", local_cfg)
        if whisper is None:
            return None
        audio = decode_audio(file_path, sampling_rate=whisper.feature_extractor.sampling_rate)
        _, _, probs = whisper.detect_language(audio=audio, vad_filter=True)
        scores = {code: p for code, p in probs if code in ALLOWED}
        if not scores:
            return None
        best = max(scores, key=scores.get)
        logger.info("voice-languages: %s (%s)", best,
                    ", ".join(f"{c}={p:.2f}" for c, p in sorted(scores.items())))
        return {"language": best}
    except Exception as exc:  # never block a transcription
        logger.warning("voice-languages: detection failed, using default: %s", exc)
        return None


def register(ctx):
    ctx.register_hook("pre_transcription", pick_language)
