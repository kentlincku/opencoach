import re
import unicodedata


def _fold_latin(match):
    # Latin letters with diacritics (café, naïve, résumé) -> ASCII base letters; the English
    # G2P accepts ASCII words only. Other scripts are left for the rules below.
    return ''.join(c for c in unicodedata.normalize('NFKD', match.group()) if not unicodedata.combining(c))


def _format_clock_time(match):
    hour, minute = int(match.group(1)), match.group(2)
    if minute == "00":
        return str(hour) if match.group(3) else f"{hour} o'clock"
    if minute.startswith("0"):
        return f"{hour} oh {int(minute)}"
    return f"{hour} {minute}"


def clean_text_for_speech(text: str) -> str:
    """Remove display-only markup and CJK text before English speech synthesis."""
    cleaned = re.sub(r"[\U00010000-\U0010ffff\u2600-\u27BF\uE000-\uF8FF]", "", text or "")
    cleaned = cleaned.translate(str.maketrans({"，": ",", "、": ",", "。": ".", "！": "!", "？": "?"}))
    cleaned = re.sub(r"[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF\u3040-\u30FF\u31F0-\u31FF\uAC00-\uD7AF]+", " ", cleaned)
    cleaned = re.sub(r"[\u00C0-\u024F]+", _fold_latin, cleaned)
    cleaned = cleaned.translate(str.maketrans({"\u2018": "'", "\u2019": "'", "\u201C": '"', "\u201D": '"', "\u2013": "\u2014"}))
    # Markdown structure from chat models: list markers and line breaks become pauses,
    # a free-standing hyphen/dash becomes a comma (the G2P has no token for a bare "-").
    cleaned = re.sub(r"(?m)^[ \t]*(?:[-*+\u2022]|\d+[.)])[ \t]+", "", cleaned)
    cleaned = re.sub(r"[ \t]*\n+[ \t]*", lambda m: ". " if "\n\n" in m.group() else ", ", cleaned)
    cleaned = re.sub(r"(?<=[.!?:;])\s+\d+[.)]\s+(?=[A-Za-z\"'])", " ", cleaned)
    cleaned = re.sub(r"(?<=\s)[-\u2013\u2014](?=\s)", ",", cleaned)
    # Chat-model shorthand the English G2P cannot read: clock times, "a/b" or "a / b", "1-2" ranges, "5/5" ratings.
    cleaned = re.sub(
        r"(?<![0-9:])([01]?[0-9]|2[0-3]):([0-5][0-9])(?![0-9:])(?=(\s*(?:[AaPp]\.?[Mm]\b|[AaPp]\.[Mm]\.))?)",
        _format_clock_time,
        cleaned,
    )
    cleaned = re.sub(r"(?<=[0-9]):(?=[0-9])", " to ", cleaned)
    cleaned = re.sub(r"(?<=[A-Za-z])/(?=[A-Za-z])|(?<=[A-Za-z0-9\"'.)])\s+/\s+(?=[A-Za-z0-9\"'(])", " or ", cleaned)
    cleaned = re.sub(r"(?<![0-9.,])([0-9]+)\s*[-\u2014]\s*([0-9]+)(?![0-9.,])", r"\1 to \2", cleaned)
    cleaned = re.sub(r"(?<![0-9.,/])([0-9]+)/([0-9]+)(?![0-9/])", r"\1 out of \2", cleaned)
    cleaned = re.sub(r"(?<=[0-9])%", " %", cleaned)
    cleaned = re.sub(r"(?<=[A-Za-z0-9])&(?=[A-Za-z0-9])", " & ", cleaned)
    cleaned = re.sub(r"\*\*([^*]+)\*\*", r"\1", cleaned)
    cleaned = re.sub(r"\*([^*]+)\*", r"\1", cleaned)
    cleaned = re.sub(r"[#_~`^>*\[\]{}|]", "", cleaned)
    # Stray quote at a word edge ('I'll -> I'll) and a free-standing "+" add nothing spoken.
    cleaned = re.sub(r"(?<![A-Za-z])'(?=[A-Za-z])|(?<=[A-Za-z.!?,])'(?![A-Za-z])", "", cleaned)
    cleaned = re.sub(r"(?:(?<=\s)|^)\+(?=\s|$)", "", cleaned)
    cleaned = re.sub(r"\.{2,}", ", ", cleaned)
    cleaned = re.sub(r"\s+([,.;:!?])", r"\1", cleaned)
    cleaned = re.sub(r"([,.;:!?])(?:\s*[,.](?=\s|$))+", r"\1", cleaned)
    cleaned = re.sub(r",\s*", ", ", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return cleaned if re.search(r"[A-Za-z0-9]", cleaned) else ""
