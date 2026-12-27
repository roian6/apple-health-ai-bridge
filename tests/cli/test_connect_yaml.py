from typing import Final

import pytest

from health_bridge.connect_yaml import Profile

_COMMAND: Final = '/opt/Bridge #1/雪 "beta"'
_ARGS: Final = ["mcp", "start", "--db", "/path/with: space/health.sqlite"]
_HERMES: Final[dict[str, object]] = {"command": _COMMAND, "args": _ARGS}
_GOOSE: Final[dict[str, object]] = {
    "name": "Health Bridge",
    "type": "stdio",
    "cmd": _COMMAND,
    "args": _ARGS,
    "enabled": True,
    "envs": {},
    "timeout": 300,
}


@pytest.mark.parametrize(
    ("group", "descriptor"), [("mcp_servers", _HERMES), ("extensions", _GOOSE)]
)
@pytest.mark.parametrize(
    ("template", "created"),
    [
        ("", 1),
        ("# preferences", 1),
        ("operator: '<<'\n", 1),
        ("\ufefflegacy: 'done'\n", 1),
        ("{}", 1),
        ("# header\n---\nname: 'team'\n...\n", 1),
        ("  user: 'quote me' # comment\r\n  flags: [1, 2]\r\n", 1),
        ('{user: "雪", keep: [true, "false"]}', 1),
        ("GROUP: {} # Empty group\n", 0),
        ("GROUP: {other: {cmd: '/path with spaces'}, }\n", 0),
        ("{noise: [3, 2], GROUP: {}, trailing: false}", 0),
        ("'GROUP': # extensions\n    # existing\n    keep: {a: 'two'}\nother: 3", 0),
        ('GROUP:\r\n  "an extension": # notes\r\n    env: {}\r\n', 0),
        ("note: |\n  line 1\n  line 2\nGROUP:\n  unrelated: {cmd: 'test'}", 0),
    ],
)
def test_profile_roundtrip(
    group: str, descriptor: dict[str, object], template: str, created: int
) -> None:
    source = template.replace("GROUP", group).encode()
    before = Profile(source, group)
    assert not before.entry
    assert before.created == created
    edited = before.insert(descriptor)
    after = Profile(edited, group)
    assert after.entry
    assert after.descriptor == descriptor
    assert after.original().startswith("health-bridge:")
    assert after.original().encode() in edited
    assert after.remove(created_group=created) == source
    with pytest.raises(ValueError, match=r"^$"):
        _ = after.insert(descriptor)


@pytest.mark.parametrize("group", ["mcp_servers", "extensions"])
@pytest.mark.parametrize(
    "template",
    [
        "[]",
        "scalar",
        "%YAML 1.3\n---\nmode: strict",
        "null",
        "a: [",
        "GROUP:\n",
        "GROUP: false",
        "GROUP: []",
        "one: true\n---\nGROUP: {}",
        "GROUP: {}\n'GROUP': {}",
        "GROUP: {health-bridge: {a: 1}, health-bridge: {}}",
        "GROUP:\n  health-bridge: {cmd: x, cmd: y}",
        "noise: {a: 1, a: 1}",
        "GROUP: &base {}\ncopy: *base",
        "GROUP: *missing",
        "other: &base {}\nGROUP: *base",
        "GROUP: {health-bridge: &base {}}",
        "GROUP: {<<: {health-bridge: {}}}",
        "<<: {GROUP: {}}",
        "GROUP: {'<<': {}}",
        "GROUP: !custom {}",
        "GROUP: !!python/object:fake.Foo {}",
        "other: !!python/tuple [1, 2]",
        "other: " + "[" * 100 + "]" * 100,
    ],
)
def test_refuse_ambiguous_yaml(group: str, template: str) -> None:
    with pytest.raises(ValueError, match=r"^$"):
        _ = Profile(template.replace("GROUP", group).encode(), group)


def test_ownership_covers_the_exact_entry_and_preserves_other_changes() -> None:
    source = Profile(b"mode: 'private'\n", "mcp_servers")
    edited = source.insert(_HERMES)
    owner = Profile(edited, "mcp_servers").original()
    changed = edited.replace(b"command: ", b"command:  ")
    assert Profile(changed, "mcp_servers").original() != owner
    edited = edited.replace(b"mode: 'private'", b"  other: {cmd: x}\nmode: 'new'")
    after = Profile(edited, "mcp_servers")
    assert after.original() == owner
    assert (
        after.remove(created_group=source.created)
        == b"mcp_servers:\n  other: {cmd: x}\nmode: 'new'\n"
    )


def test_preserve_comments_added_to_an_owned_group() -> None:
    source = Profile(b"", "extensions")
    edited = source.insert(_GOOSE).replace(
        b"extensions:", b"extensions: # user comment"
    )
    after = Profile(edited, "extensions")
    assert (
        after.remove(created_group=source.created)
        == b"extensions: # user comment\n  {}\n"
    )


def test_no_entry_cannot_be_read_or_removed() -> None:
    profile = Profile(b"{}", "extensions")
    with pytest.raises(ValueError, match=r"^$"):
        _ = profile.original()
    with pytest.raises(ValueError, match=r"^$"):
        _ = profile.remove(created_group=0)


def test_flow_group_keeps_a_sibling_added_after_publication() -> None:
    source = Profile(b"extensions: {}\n", "extensions")
    saved = source.insert(_GOOSE)
    edited = saved[:-2] + b",another: {cmd: '/opt/tool'}}\n"
    after = Profile(edited, "extensions")
    assert after.original() == Profile(saved, "extensions").original()
    assert (
        after.remove(created_group=source.created)
        == b"extensions: {another: {cmd: '/opt/tool'}}\n"
    )


@pytest.mark.parametrize("gap", [b"  ", b" # keep, this\n   ", b"\r\n # note\r\n "])
def test_flow_separator_after_comment_or_space(gap: bytes) -> None:
    source = Profile(b"extensions: {}\n", "extensions")
    saved = source.insert(_GOOSE)
    sibling = b"other: {cmd: '/opt/tool'}}\n"
    after = Profile(saved[:-2] + gap + b", " + sibling, "extensions")
    removed = after.remove(created_group=source.created)
    assert removed == b"extensions: {" + gap + sibling
    assert not Profile(removed, "extensions").entry
