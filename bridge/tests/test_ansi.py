"""Unit tests for alas_bridge.ansi."""

from __future__ import annotations

import pytest
from rich.console import Console
from rich.panel import Panel
from rich.table import Table
from rich.text import Text

from alas_bridge import ansi


def test_make_console_configuration():
    console = ansi.make_console(width=80)
    assert isinstance(console, Console)
    assert console.is_terminal is True
    assert console.color_system == "truecolor"
    assert console.width == 80
    assert console.no_color is False


def test_make_console_handles_none_theme(monkeypatch):
    monkeypatch.setattr(ansi, "_build_theme", lambda: None)
    console = ansi.make_console(width=60)
    assert isinstance(console, Console)
    assert console.width == 60


def test_render_ansi_text_contains_ansi_escapes_and_no_trailing_newline():
    out = ansi.render_ansi(Text("hello world", style="bold red"))
    assert "\x1b[" in out
    assert "hello world" in out
    assert not out.endswith("\n")
    assert out == out.rstrip("\r\n")


def test_render_ansi_card_and_table():
    table = Table(title="Status")
    table.add_column("Name", style="web.filename")
    table.add_column("Value")
    table.add_row("Daily", "1")
    out = ansi.render_ansi(table)
    assert "\x1b[" in out
    assert "Status" in out
    assert "Daily" in out
    assert "1" in out

    panel = Panel("body text", title="Title")
    panel_out = ansi.render_ansi(panel)
    assert "body text" in panel_out
    assert "Title" in panel_out


def test_render_ansi_plain_string():
    assert ansi.render_ansi("plain text") == "plain text"
    out = ansi.render_ansi("plain text no markup [red]literal[/red]")
    assert ansi.strip_ansi(out) == "plain text no markup [red]literal[/red]"


def test_render_ansi_respects_width():
    long_line = "x" * 300
    out = ansi.render_ansi(long_line, width=40)
    plain = ansi.strip_ansi(out)
    assert max(len(line) for line in plain.splitlines()) <= 40


def test_render_ansi_uses_supplied_console():
    console = ansi.make_console(width=50)
    out = ansi.render_ansi(Text("abc", style="web.time"), console=console)
    assert "abc" in out
    assert "\x1b[" in out


def test_render_ansi_falls_back_to_str_on_render_failure():
    class Broken:
        def __rich_console__(self, console, options):
            raise RuntimeError("boom")

        def __str__(self) -> str:
            return "fallback text"

    out = ansi.render_ansi(Broken())
    assert out == "fallback text"


def test_render_ansi_falls_back_to_str_when_console_raises():
    class BrokenConsole:
        def capture(self):
            raise RuntimeError("no console")

    out = ansi.render_ansi(Text("abc"), console=BrokenConsole())
    assert out == "abc"


def test_strip_ansi_removes_csi_and_osc_sequences():
    raw = "\x1b[38;2;255;0;0mred\x1b[0m and \x1b]0;title\x07text \x1b[1;32mbold\x1b[0m"
    assert ansi.strip_ansi(raw) == "red and text bold"
    assert ansi.strip_ansi("plain") == "plain"
    assert ansi.strip_ansi("") == ""


@pytest.mark.parametrize(
    ("line", "level"),
    [
        ("2026-01-01 12:00:00.000 | INFO | hello", "INFO"),
        ("[WARNING] something", "WARNING"),
        ("[WARN] something", "WARNING"),
        ("[FATAL] crash", "CRITICAL"),
        ("[CRITICAL] crash", "CRITICAL"),
        ("[ERROR] bad", "ERROR"),
        ("[DEBUG] detail", "DEBUG"),
        ("[TRACE] detail", "TRACE"),
        ("info lowercase inside", "INFO"),
        ("no level here", None),
        ("", None),
    ],
)
def test_parse_log_line_levels(line, level):
    meta = ansi.parse_log_line(line)
    assert meta.level == level


def test_parse_log_line_level_from_ansi_colored_line():
    rendered = ansi.render_ansi(Text("ERROR", style="bold red"))
    line = f"{rendered} something happened"
    meta = ansi.parse_log_line(line)
    assert meta.level == "ERROR"
    assert meta.error_dir is None


def test_parse_log_line_level_prefers_prefix_window():
    # A level token within the first 200 visible chars wins.
    line = "INFO " + ("x" * 300) + " ERROR"
    assert ansi.parse_log_line(line).level == "INFO"


def test_parse_log_line_level_found_beyond_prefix_window():
    line = "x" * 250 + " WARNING later"
    assert ansi.parse_log_line(line).level == "WARNING"


@pytest.mark.parametrize(
    ("line", "expected"),
    [
        ("see log/error/1700000000 for details", "log/error/1700000000"),
        ("ERROR saved at ./log/error/20260101_120000/screenshot.png", "./log/error/20260101"),
        ("path /data/alas/log/error/123/", "/data/alas/log/error/123"),
        ("C:/tmp/log/error/42", "C:/tmp/log/error/42"),
        ("directory: 'log/error/99',", "log/error/99"),
        ("no error dir here", None),
    ],
)
def test_parse_log_line_error_dir(line, expected):
    meta = ansi.parse_log_line(line)
    assert meta.error_dir == expected


def test_parse_log_line_empty():
    meta = ansi.parse_log_line("")
    assert meta.level is None
    assert meta.error_dir is None


def test_parse_log_line_dict_shape():
    payload = ansi.parse_log_line_dict("\x1b[31mERROR\x1b[0m log/error/7")
    assert payload["level"] == "ERROR"
    assert payload["error_dir"] == "log/error/7"
    assert set(payload) == {"level", "error_dir"}


def test_log_meta_defaults():
    meta = ansi.LogMeta()
    assert meta.level is None
    assert meta.error_dir is None
