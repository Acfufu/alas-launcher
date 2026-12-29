"""Rich ConsoleRenderable -> ANSI rendering plus log metadata extraction.

The engine child process renders each Rich renderable emitted by
``module.logger.set_func_logger`` into a self-contained ANSI string using
``Console(force_terminal=True, color_system="truecolor", width=120)``. The
bridge then derives the log ``level`` and any ``log/error/<ts>`` screenshot
directory mentioned in the rendered text for SSE ``log`` events.

``rich`` is imported lazily/optionally so unit tests of the bridge itself do
not need the engine environment; without rich the renderer degrades to
``str(renderable)`` and metadata parsing still works on plain text.
"""

from __future__ import annotations

import re
import threading
from dataclasses import dataclass
from typing import Any

try:  # pragma: no cover - exercised indirectly through the engine venv
    from rich.console import Console
    from rich.style import Style
    from rich.theme import Theme

    _HAS_RICH = True
except Exception:  # pragma: no cover - minimal bridge-only environments
    Console = None  # type: ignore[assignment]
    Style = None  # type: ignore[assignment]
    Theme = None  # type: ignore[assignment]
    _HAS_RICH = False

DEFAULT_WIDTH = 120

# Mirrors module.logger.WEB_THEME so the ANSI output matches the old webui.
WEB_THEME_STYLES: dict[str, dict[str, Any]] = {
    "web.brace": {"bold": True},
    "web.bool_true": {"color": "bright_green", "italic": True},
    "web.bool_false": {"color": "bright_red", "italic": True},
    "web.none": {"color": "magenta", "italic": True},
    "web.path": {"color": "magenta"},
    "web.filename": {"color": "bright_magenta"},
    "web.str": {"color": "green", "italic": False, "bold": False},
    "web.time": {"color": "cyan"},
    "rule.text": {"bold": True},
}

_ANSI_RE = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])")
_LEVEL_RE = re.compile(r"\b(CRITICAL|FATAL|ERROR|WARNING|WARN|INFO|DEBUG|TRACE)\b", re.IGNORECASE)
_ERROR_DIR_RE = re.compile(r"(?:[A-Za-z]:)?[^\s'\"`<>()\[\]{}]*log/error/\d+")

_LEVEL_ALIASES = {
    "WARN": "WARNING",
    "FATAL": "CRITICAL",
}

_console: Any = None
_console_lock = threading.Lock()


@dataclass(frozen=True)
class LogMeta:
    level: str | None = None
    error_dir: str | None = None


def _build_theme():
    if not _HAS_RICH or Theme is None or Style is None:
        return None
    return Theme({name: Style(**attrs) for name, attrs in WEB_THEME_STYLES.items()})


def make_console(width: int = DEFAULT_WIDTH):
    """Create the ANSI console used for rendering engine log renderables."""

    if not _HAS_RICH or Console is None:
        return None
    return Console(
        force_terminal=True,
        force_interactive=False,
        color_system="truecolor",
        width=width,
        no_color=False,
        markup=False,
        safe_box=False,
        theme=_build_theme(),
    )


def _get_console():
    global _console
    if not _HAS_RICH:
        return None
    with _console_lock:
        if _console is None:
            _console = make_console()
        return _console


def render_ansi(renderable: Any, *, width: int = DEFAULT_WIDTH, console: Any | None = None) -> str:
    """Render a Rich renderable (or plain string) into an ANSI-colored string."""

    target = console if console is not None else (_get_console() if width == DEFAULT_WIDTH else make_console(width))
    if target is not None:
        try:
            # Console.capture() redirects process-global state on the Rich
            # console instance; serialize captures even for caller-provided
            # consoles so concurrent watcher/emit threads never interleave.
            with _console_lock:
                with target.capture() as capture:
                    target.print(renderable)
                text = capture.get()
            # Captured terminal output ends every line with ESC[0m + CRLF; strip
            # both so SSE lines do not carry a phantom trailing break.
            return text.rstrip("\r\n")
        except Exception:
            pass
    try:
        return str(renderable).rstrip("\r\n")
    except Exception:
        return ""


class _null_context:
    def __enter__(self):
        return self

    def __exit__(self, *exc_info):
        return False


def strip_ansi(text: str) -> str:
    """Remove ANSI escape sequences from ``text``."""

    if not text:
        return ""
    return _ANSI_RE.sub("", text)


def parse_log_line(text: str) -> LogMeta:
    """Extract the log level and ``log/error/<ts>`` directory from a log line."""

    if not text:
        return LogMeta()
    plain = strip_ansi(text)

    level: str | None = None
    match = _LEVEL_RE.search(plain[:200])
    if match is None:
        match = _LEVEL_RE.search(plain)
    if match is not None:
        raw = match.group(1).upper()
        level = _LEVEL_ALIASES.get(raw, raw)

    error_dir: str | None = None
    dir_match = _ERROR_DIR_RE.search(plain)
    if dir_match is not None:
        candidate = dir_match.group(0).rstrip(".,;:")
        if candidate:
            error_dir = candidate

    return LogMeta(level=level, error_dir=error_dir)


def parse_log_line_dict(text: str) -> dict[str, str | None]:
    meta = parse_log_line(text)
    return {"level": meta.level, "error_dir": meta.error_dir}
