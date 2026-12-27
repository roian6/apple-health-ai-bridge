import json
from typing import Final

import pytest

from health_bridge.connect_json import ManualProfile, Profile

_NESTED: Final = ("mcp", "servers")
_ENTRY: Final[dict[str, object]] = {
    "command": "/work/Bridge CLI/health-bridge",
    "args": ["mcp", "start", "--db", "/work/資料/health.sqlite"],
}


def _openclaw(source: str) -> Profile:
    return Profile(source.encode(), _NESTED, jsonc=True, openclaw=True)


@pytest.mark.parametrize(
    ("data", "created"),
    [
        ("{}", 2),
        ('{/*$include*/ "note": "don\'t touch",}', 2),
        ('{"mcp": {}, "after": 1}', 1),
        ('{"mcp": { /* keep */ "other":{"url": "https://example.invalid"} ,},}', 1),
        ('{"mcp": {"servers": {}}, "other": 42}', 0),
        ('{"mcp": {"servers": {/* 0xFF */"π": [1,2,],},},}', 0),
        (r'{"\u006dcp": {"se\u0072vers": { /* keep */ }}}', 0),
        ('{"mcp":{"servers":{}}, "mcp.servers":1, "health-bridge": 2}', 0),
    ],
)
def test_remove_only_created_containers(data: str, created: int) -> None:
    source = "// keep quotes ' and :\r\n" + data + "\r\n"
    base = _openclaw(source)
    assert base.created == created
    assert base.entry is None
    assert base.descriptor is None
    after = _openclaw(base.insert(_ENTRY).decode())
    assert after.created == 0
    assert after.descriptor == _ENTRY
    assert (
        after.original()
        == json.dumps({"health-bridge": _ENTRY}, ensure_ascii=False)[1:-1]
    )
    assert after.remove(created_group=created) == source.encode()


@pytest.mark.parametrize(
    ("after", "expected"),
    [
        ('{"mcp": {"servers": {ENTRY}, "user": true}}', '{"mcp": { "user": true}}'),
        ('{"mcp": {"servers": {ENTRY/*keep*/}}}', '{"mcp": {"servers": {/*keep*/}}}'),
        (
            '{"mcp": {"servers": {ENTRY,"user": 1}}}',
            '{"mcp": {"servers": {"user": 1}}}',
        ),
        (
            '{"mcp": {"servers": {"user": 1, ENTRY}}}',
            '{"mcp": {"servers": {"user": 1 }}}',
        ),
        ('{"mcp": {/*user*/"servers": {ENTRY}}}', '{"mcp": {/*user*/}}'),
    ],
)
def test_keep_later_comments_and_siblings(after: str, expected: str) -> None:
    base = _openclaw("{}")
    saved = _openclaw(base.insert(_ENTRY).decode())
    changed = _openclaw(after.replace("ENTRY", saved.original()))
    assert changed.remove(created_group=base.created) == expected.encode()


def test_opencode_and_amp_use_literal_groups() -> None:
    for group in ("mcp", "amp.mcpServers"):
        initial = b'{"amp": {"mcpServers": "unrelated"}}'
        base = Profile(initial, group, jsonc=True)
        saved = base.insert(_ENTRY)
        assert json.loads(saved) == {
            group: {"health-bridge": _ENTRY},
            "amp": {"mcpServers": "unrelated"},
        }
        assert (
            Profile(saved, group, jsonc=True).remove(created_group=base.created)
            == initial
        )


@pytest.mark.parametrize(
    "source",
    [
        '{"other":"ok","$include":"another-file"}',
        r'{"profiles":[{"\u0024include": ["ab"]}]}',
        "{mcp: {servers: {}},}",
        "{'$include': '/work/other.json5'}",
        r"""{ 'quoted': 'a "word" isn\'t a key', }""",
        r"""{"escaped": "\x41"}""",
        '{"lines":"one\\\r\ntwo"}',
        "{'lines':'one\\\ntwo'}",
        "{ /* comment */ other: [0xFF,.5,-.5,+1,123.,4.e2,],}",
        '{"other":0x12}',
        '{"other":0.45,"$key":.5}',
        '{"other":1,// comment\u2028"mcp":{"servers":{}}\n}',
        '\ufeff{"enabled": true}',
        "{選択: true}",
    ],
)
def test_rich_openclaw_profiles_need_manual_instructions(source: str) -> None:
    with pytest.raises(ManualProfile):
        _ = _openclaw(source)


@pytest.mark.parametrize(
    "source",
    [
        '{"x": "$include"}',
        """{"other": "'name': 1, key: 2, 0xff, .5",}""",
        """{/* $include */ "mcp":{"servers":{}},}""",
        '{"other":"a\u2028b"}',
    ],
)
def test_include_must_be_an_actual_key(source: str) -> None:
    base = _openclaw(source)
    assert _openclaw(base.insert(_ENTRY).decode()).descriptor == _ENTRY


@pytest.mark.parametrize(
    "source",
    [
        "",
        "{} extra",
        "[]",
        '{"mcp":null}',
        '{"mcp":{"servers":[]}}',
        '{"mcp":{},"mcp":{}}',
        r'{"mcp":{"servers":{},"s\u0065rvers":{}}}',
        "{'other':1,other:2}",
        "{'mcp':",
        "{'other':2,,}",
        "{,}",
        '{"numbers":[1,,]}',
        '{"other":NaN}',
        '{"other":1e999}',
        "/* missing close",
        "{ 'never closes }",
    ],
)
def test_malformed_profiles_refused_even_on_openclaw(source: str) -> None:
    with pytest.raises(
        ValueError, check=lambda error: not isinstance(error, ManualProfile)
    ):
        _ = _openclaw(source)


def test_other_jsonc_profiles_never_fall_back_to_manual() -> None:
    with pytest.raises(
        ValueError, check=lambda error: not isinstance(error, ManualProfile)
    ):
        _ = Profile(b"{'mcp': {}}", "mcp", jsonc=True)
    assert Profile(b'{"$include":true}', "mcp", jsonc=True).created == 1


def test_unverified_edits_refused() -> None:
    base = _openclaw("{}")
    with pytest.raises(ValueError, match=r"^$"):
        _ = base.original()
    with pytest.raises(ValueError, match=r"^$"):
        _ = base.remove(created_group=2)
    installed = _openclaw(base.insert(_ENTRY).decode())
    with pytest.raises(ValueError, match=r"^$"):
        _ = installed.insert(_ENTRY)
    with pytest.raises(ValueError, match=r"^$"):
        _ = installed.remove(created_group=3)
