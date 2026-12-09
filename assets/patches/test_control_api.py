"""Regression tests for the bundled control API patch (control_api.py).

Run from the repo root with fastapi importable:
    python3 -m unittest assets.patches.test_control_api   # or: python3 assets/patches/test_control_api.py

Not wired into CI: the patch syntax step is py_compile only, and these
tests need a fastapi install (the payload venv or a dev venv), which the
runner does not provision. They load the module by path with stubbed
`module.*` dependencies so no Alas checkout is required.
"""

import asyncio
import importlib.util
import json
from pathlib import Path
import sys
import threading
import types
import unittest
from unittest.mock import Mock, patch


class Request:
    def __init__(self, body=None, headers=None):
        self.body = body
        self.headers = headers if headers is not None else {"host": "127.0.0.1"}

    async def json(self):
        if isinstance(self.body, Exception):
            raise self.body
        return self.body


class ControlApiTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.settings = types.SimpleNamespace()
        self.notify = Mock(return_value=True)
        modules = {}
        for name, attributes in {
            "module.config.utils": {"alas_instance": lambda: ["alas"]},
            "module.webui.process_manager": {"ProcessManager": object},
            "module.webui.setting": {
                "State": types.SimpleNamespace(deploy_config=self.settings)
            },
            "module.notify": {"handle_notify": self.notify},
        }.items():
            module = types.ModuleType(name)
            module.__dict__.update(attributes)
            modules[name] = module
        self.module_patch = patch.dict(sys.modules, modules)
        self.module_patch.start()
        self.addCleanup(self.module_patch.stop)
        source = Path(__file__).with_name("control_api.py")
        spec = importlib.util.spec_from_file_location("test_launcher_control_api", source)
        self.api = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.api)

    async def test_notification_does_not_block_protocol_or_config_read(self):
        started = threading.Event()
        release = threading.Event()
        config_threads = []
        notify_threads = []

        def config():
            config_threads.append(threading.get_ident())
            return "provider: test"

        def push(*args, **kwargs):
            notify_threads.append(threading.get_ident())
            started.set()
            release.wait(timeout=1)
            return True

        self.notify.side_effect = push
        with patch.object(self.api, "_primary_onepush_config", side_effect=config):
            task = asyncio.create_task(
                self.api.launcher_notify(Request({"title": "ALAS", "content": "test"}))
            )
            async def wait_for_push():
                while not started.is_set():
                    await asyncio.sleep(0.001)

            try:
                await asyncio.wait_for(wait_for_push(), timeout=2)
                response = await self.api.protocol(Request())
                self.assertEqual(json.loads(response.body), {"version": 3})
                self.assertFalse(task.done(), "notification blocked the API event loop")
                self.assertEqual(len(config_threads), 1)
                self.assertEqual(len(notify_threads), 1)
                self.assertNotEqual(config_threads[0], threading.get_ident())
                self.assertNotEqual(notify_threads[0], threading.get_ident())
            finally:
                release.set()
                result = await task
            self.assertEqual(
                json.loads(result.body), {"ok": True, "pushed": True, "version": 3}
            )
            self.notify.assert_called_once_with(
                "provider: test", title="ALAS", content="test"
            )

    async def test_notification_preserves_unset_provider_result_and_limits(self):
        self.notify.return_value = False
        with patch.object(self.api, "_primary_onepush_config", return_value="provider: null"):
            response = await self.api.launcher_notify(
                Request({"title": "t" * 300, "content": "c" * 3000})
            )
        self.assertEqual(json.loads(response.body), {"ok": True, "pushed": False, "version": 3})
        self.notify.assert_called_once_with(
            "provider: null", title="t" * 200, content="c" * 2000
        )

    async def test_invalid_notification_bodies_do_not_push(self):
        for body in ({}, [], None, ValueError("invalid JSON")):
            with self.subTest(body=body):
                response = await self.api.launcher_notify(Request(body))
                self.assertEqual(response.status_code, 400)
        self.notify.assert_not_called()

    async def test_locked_or_foreign_requests_do_not_push(self):
        for field in ("Password", "WebuiSSLKey", "WebuiSSLCert"):
            with self.subTest(field=field):
                setattr(self.settings, field, "configured")
                response = await self.api.launcher_notify(Request({"content": "test"}))
                self.assertEqual(response.status_code, 401)
                delattr(self.settings, field)
        for headers in (
            {"host": "example.invalid"},
            {"host": "127.0.0.1", "origin": "https://example.invalid"},
        ):
            with self.subTest(headers=headers):
                response = await self.api.launcher_notify(Request({"content": "test"}, headers))
                self.assertEqual(response.status_code, 401)
        self.notify.assert_not_called()


if __name__ == "__main__":
    unittest.main()
