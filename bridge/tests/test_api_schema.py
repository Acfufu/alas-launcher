"""API tests for /api/v1/schema and /api/v1/i18n endpoints."""

from __future__ import annotations

import pytest

from support import build_instance_config, build_mod_schema_args, build_schema_args, build_schema_menu


def test_schema_default_server_cn(make_bridge):
    harness = make_bridge()
    response = harness.get("/schema")
    assert response.status_code == 200
    payload = response.json()
    assert set(payload) == {"menu", "args", "mod", "server", "read_only"}
    assert payload["mod"] == "alas"
    assert payload["server"] == "cn"
    assert payload["read_only"] is False
    assert payload["menu"] == build_schema_menu()
    emulator = payload["args"]["Alas"]["Emulator"]
    assert emulator["PackageName"]["option"] == build_schema_args()["Alas"]["Emulator"]["PackageName"]["option_cn"]
    assert emulator["ServerName"]["option"] == ["disabled", "cn"]
    # No option_cn override for ScreenshotMethod -> full option list stays.
    assert emulator["ScreenshotMethod"]["option"] == ["auto", "a", "b"]
    assert emulator["ScreenshotMethod"]["type"] == "select"


def test_schema_en_server_collapses_single_option_to_state(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema", params={"server": "en"}).json()
    assert payload["server"] == "en"
    emulator = payload["args"]["Alas"]["Emulator"]
    assert emulator["PackageName"]["option"] == ["auto", "com.YoStarEN.AzurLane"]
    assert emulator["ServerName"]["option"] == ["disabled", "en"]
    # option_en is ["a"], which is in option_bold -> collapsed to "state".
    assert emulator["ScreenshotMethod"]["option"] == ["a"]
    assert emulator["ScreenshotMethod"]["type"] == "state"


def test_schema_jp_and_tw_servers(make_bridge):
    harness = make_bridge()
    jp = harness.get("/schema", params={"server": "jp"}).json()
    assert jp["server"] == "jp"
    assert jp["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.YoStarJP.AzurLane"]
    # No option_jp for ServerName/ScreenshotMethod -> full lists.
    assert jp["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "cn", "en", "jp", "tw"]

    tw = harness.get("/schema", params={"server": "tw"}).json()
    assert tw["server"] == "tw"
    assert tw["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.hkmanjuu.azurlane.gp"]
    assert tw["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "cn", "en", "jp", "tw"]


def test_schema_server_auto_resolves_to_cn(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema", params={"server": "auto"}).json()
    assert payload["server"] == "cn"


def test_schema_server_accepts_package_name(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema", params={"server": "com.YoStarEN.AzurLane"}).json()
    assert payload["server"] == "en"
    assert payload["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.YoStarEN.AzurLane"]


@pytest.mark.parametrize(
    ("params", "detail"),
    [
        ({"server": "bogus"}, "Unknown server: bogus"),
        ({"server": ""}, "server must not be empty"),
        ({"server": "   "}, "server must not be empty"),
    ],
)
def test_schema_invalid_server_returns_400(make_bridge, params, detail):
    harness = make_bridge()
    response = harness.get("/schema", params=params)
    assert response.status_code == 400
    assert response.json()["detail"] == detail


def test_schema_instance_resolves_server_from_package_name(make_bridge):
    harness = make_bridge(
        instances={
            "asia": build_instance_config({"Alas.Emulator.PackageName": "com.YoStarEN.AzurLane"}),
            "sakura": build_instance_config({"Alas.Emulator.PackageName": "com.YoStarJP.AzurLane"}),
        }
    )
    asia = harness.get("/schema", params={"instance": "asia"}).json()
    assert asia["server"] == "en"
    assert asia["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "en"]
    assert asia["args"]["Alas"]["Emulator"]["ScreenshotMethod"]["type"] == "state"

    sakura = harness.get("/schema", params={"instance": "sakura"}).json()
    assert sakura["server"] == "jp"
    assert sakura["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.YoStarJP.AzurLane"]


def test_schema_explicit_server_wins_over_instance(make_bridge):
    harness = make_bridge(
        instances={"asia": build_instance_config({"Alas.Emulator.PackageName": "com.YoStarEN.AzurLane"})}
    )
    payload = harness.get("/schema", params={"instance": "asia", "server": "jp"}).json()
    assert payload["server"] == "jp"


def test_schema_instance_with_default_package_resolves_cn(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema", params={"instance": "alas"}).json()
    assert payload["server"] == "cn"


def test_schema_missing_instance_returns_404(make_bridge):
    harness = make_bridge()
    response = harness.get("/schema", params={"instance": "ghost"})
    assert response.status_code == 404


def test_schema_mod_instance_name_returns_404(make_bridge):
    harness = make_bridge(
        instances={"maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1"}}}}
    )
    # "maa1.maa" is not a valid instance lookup name ("maa1" is).
    response = harness.get("/schema", params={"instance": "maa1.maa"})
    assert response.status_code == 404


def test_schema_path_route_equals_default(make_bridge):
    harness = make_bridge()
    direct = harness.get("/schema").json()
    via_path = harness.get("/schema/alas").json()
    assert via_path == direct


def test_schema_mod_maa_is_read_only(make_bridge):
    harness = make_bridge()
    response = harness.get("/schema/maa")
    assert response.status_code == 200
    payload = response.json()
    assert payload["mod"] == "maa"
    assert payload["read_only"] is True
    assert payload["args"] == build_mod_schema_args("maa")
    assert payload["menu"] == {"task": {"Scheduler": "Scheduler"}}


def test_schema_mod_fpy(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema/fpy").json()
    assert payload["mod"] == "fpy"
    assert payload["read_only"] is True
    assert payload["args"] == build_mod_schema_args("fpy")


def test_schema_unknown_mod_returns_404(make_bridge):
    harness = make_bridge()
    response = harness.get("/schema/unknown-mod")
    assert response.status_code == 404


def test_schema_mod_accepts_server_query(make_bridge):
    harness = make_bridge()
    payload = harness.get("/schema/maa", params={"server": "en"}).json()
    assert payload["server"] == "en"
    assert payload["mod"] == "maa"


def test_i18n_known_languages(make_bridge):
    harness = make_bridge()
    zh = harness.get("/i18n/zh-CN")
    assert zh.status_code == 200
    assert zh.json() == {"Alas": {"Emulator": {"Serial": "模拟器"}}}
    en = harness.get("/i18n/en-US")
    assert en.status_code == 200
    assert en.json() == {"Alas": {"Emulator": {"Serial": "Emulator"}}}


@pytest.mark.parametrize("lang", ["missing", "zh_CN", "..", "fr-FR"])
def test_i18n_unknown_language_returns_404(make_bridge, lang):
    harness = make_bridge()
    response = harness.get(f"/i18n/{lang}")
    assert response.status_code == 404
