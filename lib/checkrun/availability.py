"""Local executable resolution for opt-in Checkrun diagnostic reports."""

from __future__ import annotations

import os
from typing import Literal, TypedDict


class Executable(TypedDict):
    """One lookup on the invoking process's current PATH."""

    name: str
    path: str | None


class Availability(TypedDict):
    """Availability is distinct from the planner's file and config eligibility."""

    status: Literal["available", "unavailable", "unknown", "not-applicable"]
    reason: str | None
    executables: list[Executable]


class Lookup:
    """Memoize filesystem lookups within one invocation without running tools.

    Every edit hook does one, so this does not import shutil for its `which`:
    that costs more than all lookups together.
    """

    def __init__(self) -> None:
        self._paths: dict[str, str | None] = {}
        self._directories = os.environ.get("PATH", os.defpath).split(os.pathsep)

    def _which(self, name: str) -> str | None:
        """Find an executable file as the shell does."""
        for directory in self._directories:
            candidate = os.path.join(directory or os.curdir, name)
            if os.access(candidate, os.X_OK) and os.path.isfile(candidate):
                return candidate
        return None

    def path(self, name: str) -> str | None:
        """Return an absolute spelling without following a version-manager shim."""
        if name not in self._paths:
            resolved = self._which(name)
            self._paths[name] = None if resolved is None else os.path.abspath(resolved)
        return self._paths[name]

    def report(self, commands: tuple[str, ...], *, runtime_probe: bool = False) -> Availability:
        """Check required executables and mark runtime feature probes as pending."""
        executables = [Executable(name=name, path=self.path(name)) for name in commands]
        if any(item["path"] is None for item in executables):
            return Availability(
                status="unavailable", reason="missing-executable", executables=executables
            )
        if runtime_probe:
            return Availability(
                status="unknown", reason="runtime-probe-required", executables=executables
            )
        return Availability(status="available", reason=None, executables=executables)

    def adapter(self, tool: str, adapter: str) -> Availability:
        """Describe a selected adapter without claiming to test runtime features."""
        words = tool.split(maxsplit=1)
        # These adapters own resolution beyond a simple PATH lookup: PHP and
        # editorconfig-checker probe competing binaries, and schema-lint can
        # select a custom validator. A blank registry label supplies no hint.
        if not words or adapter in {"editorconfig-checker", "php", "schema-lint"}:
            return Availability(status="unknown", reason="adapter-specific-lookup", executables=[])
        # Some versions lack the required flag even if the executable resolves.
        return self.report((words[0],), runtime_probe=adapter in {"crontab", "tmux"})


def describe(report: Availability) -> str:
    """Render a structured availability report for an explicitly human output."""
    label = report["status"]
    if report["reason"] is not None:
        label += f" ({report['reason']})"
    if report["executables"]:
        paths = ", ".join(
            f"{item['name']}={item['path'] or 'not found'}" for item in report["executables"]
        )
        label += f" - {paths}"
    return label
