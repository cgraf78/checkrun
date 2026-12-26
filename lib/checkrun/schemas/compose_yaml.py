"""Read YAML the way Docker Compose does.

PyYAML follows YAML 1.1, where `no` and `on` are booleans and `33:33` is a number
to the base 60. Compose follows YAML 1.2 there, so `restart: no` is the valid text
"no". It keeps some 1.1 forms: octal numbers like 0440, dates, and merge keys. All
rules here were compared with the output of `docker compose config`.
"""

from __future__ import annotations

import copy
import re
from typing import Any

import yaml  # type: ignore[import-not-found]


class SwitchWord(str):
    """A plain yes, no, on or off: text that Compose also takes for a boolean."""


class _Loader(yaml.SafeLoader):
    def flatten_mapping(self, node: yaml.MappingNode) -> None:
        # `!reset` removes what another file has set.
        node.value = [(key, value) for key, value in node.value if value.tag != "!reset"]
        super().flatten_mapping(node)

    def construct_sequence(self, node: yaml.SequenceNode, deep: bool = False) -> list[Any]:
        node.value = [value for value in node.value if value.tag != "!reset"]
        return super().construct_sequence(node, deep=deep)


def _construct_word(loader: _Loader, node: yaml.ScalarNode) -> SwitchWord:
    return SwitchWord(loader.construct_scalar(node))


def _construct_date(loader: _Loader, node: yaml.ScalarNode) -> Any:
    try:
        return loader.construct_yaml_timestamp(node)
    except ValueError:
        return node.value  # Such as 2024-13-01.


def _construct_tagged(loader: _Loader, _suffix: str, node: yaml.Node) -> Any:
    """Return the value behind a tag such as `!override`, as if it had none."""

    plain = copy.copy(node)
    # Quoted and block text stays text, whatever it looks like.
    is_plain = getattr(node, "style", None) is None
    plain.tag = loader.resolve(type(node), node.value, (is_plain, not is_plain))
    return loader.construct_object(plain, deep=True)


_PREFIX = "tag:yaml.org,2002:"
_WORD = "tag:checkrun,switch-word"
_REPLACED = {_PREFIX + name for name in ("bool", "int", "float", "value")}

_Loader.yaml_implicit_resolvers = {
    first: [(tag, pattern) for tag, pattern in resolvers if tag not in _REPLACED]
    for first, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
for _tag, _pattern, _first in (
    (_WORD, r"yes|Yes|YES|no|No|NO|on|On|ON|off|Off|OFF", "yYnNoO"),
    (_PREFIX + "bool", r"true|True|TRUE|false|False|FALSE", "tTfF"),
    (
        _PREFIX + "int",
        r"[-+]?(0b[01_]+|0x[0-9a-fA-F_]+|0o?[0-7_]+|0|[1-9][0-9_]*)",
        "-+0123456789",
    ),
    (
        _PREFIX + "float",
        r"[-+]?(\.[0-9]+|[0-9][0-9_]*(\.[0-9_]*)?)([eE][-+]?[0-9]+)?"
        r"|[-+]?\.(inf|Inf|INF)|\.(nan|NaN|NAN)",
        "-+0123456789.",
    ),
):
    _Loader.add_implicit_resolver(_tag, re.compile(rf"(?:{_pattern})\Z"), list(_first))
_Loader.add_constructor(_WORD, _construct_word)
_Loader.add_constructor(_PREFIX + "timestamp", _construct_date)
_Loader.add_multi_constructor("!", _construct_tagged)


def load_documents(stream: Any) -> list[Any]:
    """Return the documents of a Compose file, which Compose merges.

    Compose refuses an empty one, also at the end, so it is returned as None.
    """

    return list(yaml.load_all(stream, Loader=_Loader)) or [None]  # noqa: S506 (a SafeLoader)
