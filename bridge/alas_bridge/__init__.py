"""Out-of-tree anti-corruption layer (``alas_bridge``) for ALAS on macOS.

The bridge is a headless FastAPI process that owns the boundary between the
Swift native shell and the unmodified ``LmeSzinc/master`` ALAS engine:

* ``runner``   -- ``BridgedAlas`` + spawn-based ``ProcessManager`` (one child
                  process per instance; SIGTERM -> SIGKILL process-group stop)
* ``observer`` -- read-only config / scheduler computation that never calls
                  ``config_override()`` and never mutates disk config (H4)
* ``ansi``     -- Rich renderable -> ANSI string rendering + log metadata
* ``routers``  -- every endpoint of architecture doc §5.2 under ``/api/v1``
* ``mcp_server`` -- stdio MCP server (stdlib only) talking to ``/api/v1``

Run with ``python -m alas_bridge`` (see ``__main__.py`` for the env contract).
"""

from typing import TYPE_CHECKING

__version__ = "0.1.2"

__all__ = ["__version__", "create_app"]

if TYPE_CHECKING:
    # Declared for type checkers; resolved lazily at runtime by __getattr__.
    from .app import create_app


def __getattr__(name: str):
    # Keep `import alas_bridge` dependency-light (no FastAPI import until the
    # app factory is actually requested, e.g. by the MCP server's helpers or
    # by unit tests importing individual modules).
    if name == "create_app":
        from .app import create_app

        return create_app
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
