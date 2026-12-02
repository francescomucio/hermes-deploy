"""Discord voice-chat tweaks (one plugin, three jobs).

1. Languages. Hermes's default `stt.language: en` forces English, which makes
   Whisper TRANSLATE Italian; plain auto-detect labels short Italian clips as
   French or Polish (2026-12-01). The pre_transcription hook runs Whisper's own
   language detection, keeps only STT_LANGUAGES (default "it,en") and passes
   the winner as the transcription language.

2. Approvals. Hermes shows dangerous-command approvals only as buttons in the
   text channel, so in a voice call nobody knows one is waiting. The Discord
   adapter's send_exec_approval is wrapped to also SAY the request in the voice
   channel bound to that text channel. A spoken answer ("Sì.", "Yes, go ahead")
   from the owner (DISCORD_ALLOWED_USERS) is rewritten to the bare "yes"/"no"
   Hermes's plain-text approval routing expects; Whisper's punctuation and
   Italian would otherwise never match. Only short, unambiguous phrases count,
   and only while an approval is actually pending for that session.

3. Compact replies. A voice turn gets a channel prompt (ephemeral system
   prompt, not saved in history) asking for a short, spoken-style answer.

Everything fails open: an error here never blocks a transcription, an
approval card or a message.
"""

import asyncio
import json
import logging
import os
import re
import unicodedata

logger = logging.getLogger(__name__)

ALLOWED_LANGS = tuple(
    code.strip().lower() for code in os.getenv("STT_LANGUAGES", "it,en").split(",") if code.strip()
)
_state = {"lang": ALLOWED_LANGS[0] if ALLOWED_LANGS else "en"}  # last detected spoken language
_tasks: set = set()  # strong refs to fire-and-forget speech tasks

VOICE_STYLE = (
    "The user is talking to you by voice and your reply will be read aloud. Answer in one to "
    "three short, conversational sentences in the language they spoke. No lists, tables, code "
    "blocks, links, emoji or markdown. If the full answer needs more, give the gist and offer to "
    "post the details in the text channel."
)

_YES = {
    "si", "sisi", "si si", "certo", "si certo", "vai", "si vai", "vai pure", "procedi", "si procedi",
    "ok", "okay", "ok vai", "va bene", "si va bene", "approva", "approvo", "confermo", "conferma",
    "fallo", "si fallo", "esegui", "yes", "yeah", "yep", "sure", "go ahead", "yes go ahead",
    "do it", "yes do it", "approve", "approved", "confirm", "go", "yes please",
}
_NO = {
    "no", "no no", "nope", "annulla", "nega", "negato", "stop", "fermati", "non farlo", "no non farlo",
    "lascia stare", "cancel", "deny", "denied", "dont", "dont do it", "no dont", "no stop",
}
_POLITE = re.compile(r"\b(grazie|please|thanks|thank you|pure)\b")

_SPOKEN_REQUEST = {
    "it": "Mi serve la tua approvazione per eseguire un comando: {what}. Rispondi sì o no.",
    "en": "I need your approval to run a command: {what}. Say yes or no.",
}


# ── 1. Languages ────────────────────────────────────────────────────────────

def pick_language(*, file_path=None, provider=None, model=None, language=None, **_):
    if provider != "local" or (isinstance(language, str) and language.strip()):
        return None  # cloud STT, or a language set explicitly in config: leave it
    if len(ALLOWED_LANGS) < 2:
        return {"language": ALLOWED_LANGS[0]} if ALLOWED_LANGS else None
    try:
        from faster_whisper.audio import decode_audio
        from tools.transcription_tools import _get_or_load_local_model, _load_stt_config

        local_cfg = _load_stt_config().get("local") or {}
        whisper = _get_or_load_local_model(model or local_cfg.get("model") or "base", local_cfg)
        if whisper is None:
            return None
        audio = decode_audio(file_path, sampling_rate=whisper.feature_extractor.sampling_rate)
        _, _, probs = whisper.detect_language(audio=audio, vad_filter=True)
        scores = {code: p for code, p in probs if code in ALLOWED_LANGS}
        if not scores:
            return None
        best = max(scores, key=scores.get)
        _state["lang"] = best
        logger.info("voice-chat: language %s (%s)", best,
                    ", ".join(f"{c}={p:.2f}" for c, p in sorted(scores.items())))
        return {"language": best}
    except Exception as exc:
        logger.warning("voice-chat: language detection failed, using default: %s", exc)
        return None


# ── 2a. Spoken answers to a pending approval ────────────────────────────────

def normalize_answer(text):
    """'Sì, procedi!' -> 'yes'; 'No, grazie.' -> 'no'; anything longer/unclear -> None."""
    if not isinstance(text, str):
        return None
    folded = unicodedata.normalize("NFKD", text.lower())
    folded = "".join(ch for ch in folded if not unicodedata.combining(ch))
    folded = re.sub(r"[^a-z ]+", " ", folded.replace("'", ""))
    folded = " ".join(_POLITE.sub(" ", folded).split())
    if not folded or len(folded.split()) > 4:
        return None
    if folded in _YES:
        return "yes"
    if folded in _NO:
        return "no"
    return None


def _owner_ids():
    return {u.strip() for u in os.getenv("DISCORD_ALLOWED_USERS", "").split(",") if u.strip()}


def _is_voice(event):
    mtype = getattr(event, "message_type", None)
    return getattr(mtype, "value", mtype) == "voice"


def on_dispatch(*, event=None, gateway=None, **_):
    try:
        if event is None or not _is_voice(event):
            return None
        # 3. Compact replies: ephemeral, per-turn system context.
        current = getattr(event, "channel_prompt", None) or ""
        if VOICE_STYLE not in current:
            event.channel_prompt = f"{current}\n\n{VOICE_STYLE}".strip()

        source = getattr(event, "source", None)
        answer = normalize_answer(getattr(event, "text", None))
        if answer is None or source is None or gateway is None:
            return None
        if str(getattr(source, "user_id", "")) not in _owner_ids():
            return None
        from tools.approval import has_blocking_approval
        if not has_blocking_approval(gateway._session_key_for_source(source)):
            return None
        logger.info("voice-chat: spoken approval answer %r -> %s", event.text, answer)
        return {"action": "rewrite", "text": answer}
    except Exception as exc:
        logger.warning("voice-chat: dispatch hook failed: %s", exc)
        return None


# ── 2b. Say the approval request in the voice channel ───────────────────────

def _voice_guild_for(adapter, chat_id):
    try:
        target = int(chat_id)
    except (TypeError, ValueError):
        return None
    for guild_id, text_ch in (getattr(adapter, "_voice_text_channels", None) or {}).items():
        if text_ch == target and adapter.is_in_voice_channel(guild_id):
            return guild_id
    return None


async def _speak(adapter, guild_id, text):
    path = None
    try:
        from tools.tts_tool import text_to_speech_tool
        raw = await asyncio.to_thread(text_to_speech_tool, text=text)
        result = json.loads(raw) if raw else {}
        paths = result.get("file_paths") or [result.get("file_path")]
        for path in [p for p in paths if p and os.path.isfile(p)]:
            await adapter.play_in_voice_channel(guild_id, path)
    except Exception as exc:
        logger.warning("voice-chat: could not speak approval request: %s", exc)
    finally:
        if path:
            try:
                os.unlink(path)
            except OSError:
                pass


def _install_approval_speech():
    try:
        from plugins.platforms.discord.adapter import DiscordAdapter
    except Exception as exc:
        logger.warning("voice-chat: Discord adapter unavailable, approvals stay text-only: %s", exc)
        return
    original = DiscordAdapter.send_exec_approval
    if getattr(original, "_voice_chat_wrapped", False):
        return

    async def send_exec_approval(self, chat_id, command, session_key, description=None, *args, **kwargs):
        result = await original(self, chat_id, command, session_key, description, *args, **kwargs)
        try:
            guild_id = _voice_guild_for(self, chat_id)
            if guild_id is not None:
                what = (description or "").strip().rstrip(".") or (
                    "un comando" if _state["lang"] == "it" else "a command")
                phrase = _SPOKEN_REQUEST.get(_state["lang"], _SPOKEN_REQUEST["en"]).format(what=what)
                task = asyncio.get_running_loop().create_task(_speak(self, guild_id, phrase))
                _tasks.add(task)
                task.add_done_callback(_tasks.discard)
        except Exception as exc:
            logger.warning("voice-chat: approval speech skipped: %s", exc)
        return result

    send_exec_approval._voice_chat_wrapped = True
    DiscordAdapter.send_exec_approval = send_exec_approval


def register(ctx):
    ctx.register_hook("pre_transcription", pick_language)
    ctx.register_hook("pre_gateway_dispatch", on_dispatch)
    _install_approval_speech()
