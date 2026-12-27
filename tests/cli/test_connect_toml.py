import tomllib
from typing import Final, cast

import pytest

from health_bridge.connect_toml import Profile

_GROUP: Final = "mcp_servers"
_DESCRIPTOR: Final[dict[str, object]] = {
    "command": '/opt/Health "Bridge"/bin/health-bridge',
    "args": ["mcp", "start", "--db", "/work/雪/owner's #1/health.sqlite"],
}


@pytest.mark.parametrize(
    "source",
    [
        b"",
        b"# local only",
        b'model = "demo" # visible\r\n[profiles.demo]\r\nlevel=1',
        b"[mcp_servers]\n",
        b"mcp_servers.other = {command='echo'} # tooling\n",
        b"[[plugins]]\nname = 'one'\n[[plugins]]\nname = 'two'\n",
        b"[mcp_servers.a]\nb='x'\n[settings]\nb=true\n[mcp_servers.c]\nx=[1,2,3]\n",
        b"# {}\nunrelated={}\n'mcp_servers' = {} # preserve\r\n",
        b"mcp_servers = {  } # intentionally empty",
        b'mcp_servers={ x={command="keep", args=[]}  }\n[other]\na=42',
        b"mcp_servers={same={v=1}}\nother={same={v=1}}\n",
    ],
)
def test_round_trip_exact_source(source: bytes) -> None:
    profile = Profile(source, _GROUP)
    assert not profile.entry
    assert profile.descriptor is None
    saved = profile.insert(_DESCRIPTOR)
    parsed = cast("dict[str,dict[str,object]]", tomllib.loads(saved.decode()))
    assert parsed[_GROUP]["health-bridge"] == _DESCRIPTOR
    check = Profile(saved, _GROUP)
    assert check.descriptor == _DESCRIPTOR
    assert check.original().encode() in saved
    assert check.remove(created_group=profile.created) == source
    with pytest.raises(ValueError, match=r"^$"):
        _ = check.insert(_DESCRIPTOR)


@pytest.mark.parametrize(
    "source",
    [
        b"\xff",
        b"[not closed",
        b"mcp_servers=1",
        b"mcp_servers=[]",
        b"[[mcp_servers]]\nname='tool'\n",
        b"mcp_servers = {}\n[mcp_servers.other]\n",
        b"mcp_servers={health-bridge={}, 'health-bridge'={}}",
        b"[mcp_servers]\n['mcp_servers']",
        b"x = true\n'x' = false",
        b"v = " + b"[" * 1200 + b"]" * 1200,
    ],
)
def test_malformed_and_ambiguous_tables_are_rejected(source: bytes) -> None:
    with pytest.raises(ValueError, match=r"^$"):
        _ = Profile(source, _GROUP)


def test_exact_block_and_unrelated_later_edits() -> None:
    source = b"# keep\r\nmodel = 'before'"
    profile = Profile(source, _GROUP)
    saved = profile.insert(_DESCRIPTOR)
    assert saved.startswith(source + b"\r\n[mcp_servers.health-bridge]\r\n")
    assert b"\n" not in saved.replace(b"\r\n", b"")
    appended = b"[mcp_servers.other]\r\ncommand = 'keep'\r\n"
    changed = Profile(saved.replace(b"before", b"after") + appended, _GROUP)
    assert changed.remove(created_group=profile.created) == (
        b"# keep\r\nmodel = 'after'\r\n" + appended
    )


@pytest.mark.parametrize("separator", [b",", b", ", b"\t,"])
def test_later_inline_sibling_survives_disconnect(separator: bytes) -> None:
    profile = Profile(b"mcp_servers = {}", _GROUP)
    saved = profile.insert(_DESCRIPTOR)
    sibling = b'other={command="demo"}} # keep\r\n'
    edited = Profile(saved[:-1] + separator + sibling, _GROUP)
    assert edited.original() == Profile(saved, _GROUP).original()
    assert edited.remove(created_group=profile.created) == b"mcp_servers = {" + sibling


def test_foreign_and_reformatted_entries_cannot_be_removed() -> None:
    profile = Profile(b"", _GROUP)
    saved = profile.insert(_DESCRIPTOR)
    reformatted = saved.replace(b"command = ", b"command=")
    assert Profile(reformatted, _GROUP).descriptor == _DESCRIPTOR
    for data in (b"", b"mcp_servers.health-bridge = 1", reformatted):
        with pytest.raises(ValueError, match=r"^$"):
            _ = Profile(data, _GROUP).remove(created_group=profile.created)


def test_duplicate_block_in_multiline_string_cannot_redirect_removal() -> None:
    profile = Profile(b"", _GROUP)
    saved = profile.insert(_DESCRIPTOR)
    decoy = b"example='''\n" + saved + b"'''\n"
    for current in (saved, saved.replace(b"args = ", b"args=")):
        with pytest.raises(ValueError, match=r"^$"):
            _ = Profile(decoy + current, _GROUP).remove(created_group=profile.created)


@pytest.mark.parametrize("tail", [b"", b", last={command='also keep'}"])
def test_inline_member_after_prepended_sibling(tail: bytes) -> None:
    source = Profile(b"mcp_servers={}", _GROUP)
    saved = source.insert(_DESCRIPTOR)
    sibling = b'other={command="keep, me"}'
    edited = saved.replace(b"{", b"{" + sibling + b", ", 1)[:-1] + tail + b"}"
    current = Profile(edited, _GROUP)
    assert current.original() == Profile(saved, _GROUP).original()
    assert current.remove(created_group=source.created) == (
        b"mcp_servers={" + sibling + tail + b"}"
    )


def test_inline_decoy_does_not_authorize_a_reformatted_entry() -> None:
    saved = Profile(b"mcp_servers={}", _GROUP).insert(_DESCRIPTOR)
    original = Profile(saved, _GROUP).original().encode()
    changed = (
        b"mcp_servers={other={"
        + original
        + b"}, "
        + original.replace(b" = ", b"=", 1)
        + b"}"
    )
    with pytest.raises(ValueError, match=r"^$"):
        _ = Profile(changed, _GROUP).original()
