"""Shared application context for the bridge.

``BridgeContext`` wires together the immutable settings, the read-only config
observer, the SSE event hub and the engine process manager, and provides the
small helpers routers and the lifespan watcher share (status snapshots,
scheduler recomputation, event snapshot building).
"""

from __future__ import annotations

import os
import time
from dataclasses import dataclass, field
from typing import Any

from .eventbus import EventHub
from .observer import ObserverError, ReadOnlyConfigObserver
from .runner import ProcessManager
from .settings import BridgeSettings, resolve_upstream_sha

_STATUS_KEYS = ("state", "alive", "running_func", "pid", "mod")


def status_payload(status: dict[str, Any]) -> dict[str, Any]:
    return {key: status.get(key) for key in _STATUS_KEYS}


@dataclass
class BridgeContext:
    settings: BridgeSettings
    observer: ReadOnlyConfigObserver
    hub: EventHub
    manager: ProcessManager
    upstream_sha: str | None
    started_at: float = field(default_factory=time.time)
    bridge_pid: int = field(default_factory=os.getpid)

    @classmethod
    def build(cls, settings: BridgeSettings) -> BridgeContext:
        observer = ReadOnlyConfigObserver(settings.runtime_root)
        hub = EventHub(log_cache=settings.log_cache, event_ring=settings.event_ring)
        manager = ProcessManager(settings, hub)
        return cls(
            settings=settings,
            observer=observer,
            hub=hub,
            manager=manager,
            upstream_sha=resolve_upstream_sha(settings),
        )

    # ------------------------------------------------------------------
    # Status
    # ------------------------------------------------------------------

    def instances_statuses(self) -> list[dict[str, Any]]:
        records = self.observer.list_instances()
        return self.manager.all_statuses(records)

    def publish_statuses(self) -> list[dict[str, Any]]:
        records = self.observer.list_instances()
        statuses = self.manager.all_statuses(records)
        for status in statuses:
            try:
                self.hub.publish_status(status["name"], status_payload(status))
            except Exception:
                pass
        return statuses

    def instances_summary(self) -> dict[str, Any]:
        statuses = self.instances_statuses()
        items = [
            {"name": item["name"], "mod": item.get("mod"), "alive": bool(item["alive"])}
            for item in statuses
        ]
        return {
            "total": len(items),
            "running": sum(1 for item in items if item["alive"]),
            "instances": items,
        }

    # ------------------------------------------------------------------
    # Scheduler
    # ------------------------------------------------------------------

    def scheduler_snapshot(self, name: str) -> dict[str, Any]:
        """Read-only three-column snapshot for ``name`` (raises ObserverError)."""

        return self.observer.scheduler_snapshot(name)

    def refresh_scheduler(self, name: str) -> dict[str, Any] | None:
        """Recompute and publish a dead instance's schedule (best effort)."""

        try:
            snapshot = self.observer.scheduler_snapshot(name)
        except ObserverError:
            return None
        try:
            self.hub.publish_scheduler(name, snapshot)
        except Exception:
            pass
        return snapshot

    # ------------------------------------------------------------------
    # SSE initial snapshot
    # ------------------------------------------------------------------

    def build_event_snapshot(self) -> list[tuple[str, dict[str, Any]]]:
        """Snapshot frames for a fresh SSE connection.

        Contains status for every current instance, the latest scheduler
        snapshot (recomputed read-only when none is cached) and cached log
        lines. Deleted/renamed instances are absent (audit M4).
        """

        frames: list[tuple[str, dict[str, Any]]] = []
        records = self.observer.list_instances()
        for record in records:
            status = self.manager.status(record.name, record.mod)
            frames.append(("status", {"instance": record.name, **status_payload(status)}))
            scheduler = self.hub.latest_scheduler(record.name)
            if scheduler is None:
                try:
                    snapshot = self.observer.scheduler_snapshot(record.name)
                except ObserverError:
                    snapshot = None
                if snapshot is not None:
                    scheduler = {"instance": record.name, **snapshot}
            if scheduler is not None:
                frames.append(
                    (
                        "scheduler",
                        {
                            "instance": record.name,
                            "current": scheduler.get("current"),
                            "pending": list(scheduler.get("pending", [])),
                            "waiting": list(scheduler.get("waiting", [])),
                        },
                    )
                )
            for log in self.hub.recent_logs(record.name):
                frames.append(("log", log))
        return frames
