"""@file containers.py
@brief Container runtime: one persistent container per node for the whole study.

The solver of a DAFoam study lives in the user's source tree on the node
(``containerSource``, for example ``~/AM24D038/DAFoam``).  That tree is bind-mounted
at ``containerMount`` inside a container that is started once per node and study;
``./Allmake`` compiles it there once (``containerAllmake``), and every case then
runs with ``docker exec`` in this container, in its job folder below the mount
(so ``tempRoot`` of the node must lie inside ``containerSource``).  The container
is removed when the run ends.  Only the master (this Python code) knows about it:
nothing is installed on the node.
"""

from __future__ import annotations

import shlex
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .engine import Engine, NodeRT


@dataclass
class ContainerInfo:
    """@brief What the master knows about the container of one node."""

    name: str
    source: str
    mount: str


class ContainerManager:
    """@brief Starts, prepares and removes the per-node containers of a study."""

    def __init__(self, eng: Engine):
        """@brief Create the manager.

        @param eng The engine (settings, nodes, console).
        """
        self.eng = eng
        m = eng.study.main
        self.image = str(m.get("containerImage", ""))
        self.user = str(m.get("containerUser", "dafoamuser"))
        self.source = str(m.get("containerSource", "auto"))
        self.mount = str(m.get("containerMount", "/home/dafoamuser/mount"))
        self.env_script = str(m.get("containerEnvScript", "/home/dafoamuser/dafoam/loadDAFoam.sh"))
        self.group = str(m.get("containerGroup", ""))
        self.shm = str(m.get("containerShmSize", ""))
        self.allmake = str(m.get("containerAllmake", "true")).lower() in ("true", "yes", "on", "1")
        try:
            self.allmake_timeout = int(str(m.get("containerAllmakeTimeout", "900")))
        except ValueError:
            self.allmake_timeout = 900
        self.info: dict[str, ContainerInfo] = {}

    def container_name(self, node: str) -> str:
        """@brief Name of the container of a node (unique per study run)."""
        return f"paramstudy-{self.eng.suite_id}-{node}"

    def resolve_source(self, n: NodeRT) -> str:
        """@brief Absolute source folder on the node (``auto`` -> ``$HOME/AM24D038/DAFoam``).

        @param n Node.
        @return The folder, or ``""`` when it cannot be determined.
        """
        if self.source != "auto":
            return self.source.rstrip("/")
        r = n.tp.run('printf %s "$HOME"')
        return f"{r.out.strip()}/AM24D038/DAFoam" if r.ok and r.out.strip() else ""

    def container_path(self, node: str, host_path: str) -> str:
        """@brief Path inside the container of a path on the node.

        @param node Node name.
        @param host_path Absolute path on the node (below the source folder).
        @return The same place seen from inside the container.
        """
        i = self.info[node]
        return i.mount + host_path[len(i.source) :]

    def validate(self, n: NodeRT) -> str:
        """@brief Check the settings of one node without changing anything.

        @param n Node (online).
        @return A problem text, or ``""``.
        """
        if not self.image:
            return "containerImage is not set in paramDict"
        src = self.resolve_source(n)
        if not src.startswith("/"):
            return "containerSource must be an absolute path or auto"
        if not n.spec.temp_root.startswith(src + "/"):
            return f"tempRoot {n.spec.temp_root} must be inside containerSource {src} (the container only sees that tree)"
        r = n.tp.run(f"docker image inspect {shlex.quote(self.image)} >/dev/null 2>&1")
        if not r.ok:
            return f"docker image '{self.image}' not available (docker missing, no permission or image not loaded)"
        r = n.tp.run(f"test -d {shlex.quote(src)} && test -w {shlex.quote(src)}")
        if not r.ok:
            return f"containerSource {src} is missing or not writable"
        return ""

    def _start(self, n: NodeRT) -> str:
        """@brief Start the container of one node and compile; returns an error text or ``""``."""
        bad = self.validate(n)
        if bad:
            return bad
        src = self.resolve_source(n)
        name = self.container_name(n.name)
        group = ""
        if self.group:
            g = n.tp.run(f"getent group {shlex.quote(self.group)} | cut -d: -f3")
            if g.ok and g.out.strip().isdigit():
                group = f"--group-add {g.out.strip()}"
        shm = f"--shm-size {shlex.quote(self.shm)}" if self.shm else ""
        cmd = (
            f"docker rm -f {name} >/dev/null 2>&1; "
            f"docker run -d --name {name} {group} -u {shlex.quote(self.user)} "
            f"--mount type=bind,src={shlex.quote(src)},target={shlex.quote(self.mount)} {shm} "
            f"{shlex.quote(self.image)} bash -c 'umask 000; trap : TERM INT; sleep infinity & wait'"
        )
        r = n.tp.run(cmd, timeout=120)
        if not r.ok:
            return f"cannot start container: {(r.err or r.out).strip()[-200:]}"
        r = n.tp.run(f"docker inspect -f '{{{{.State.Running}}}}' {name}")
        if "true" not in r.out:
            return f"container {name} is not running"
        self.info[n.name] = ContainerInfo(name, src, self.mount)
        if self.allmake:
            return self._compile(n)
        return ""

    def _compile(self, n: NodeRT) -> str:
        """@brief Run ``./Allmake`` in the container (once per node and study)."""
        i = self.info[n.name]
        self.eng.ui.info(
            f"{n.name}: compiling the solver with ./Allmake in the container (up to {self.allmake_timeout}s)"
        )
        inner = f". {shlex.quote(self.env_script)} >/dev/null 2>&1; cd {shlex.quote(i.mount)} && ./Allmake"
        log = f"{n.spec.temp_root}/allmake.{self.eng.suite_id}.log"
        r = n.tp.run(
            f"timeout {self.allmake_timeout} docker exec {i.name} bash -c {shlex.quote(inner)} > {shlex.quote(log)} 2>&1; "
            f"rc=$?; tail -n 15 {shlex.quote(log)}; exit $rc",
            timeout=self.allmake_timeout + 60,
        )
        if not r.ok:
            tail = " | ".join(r.out.strip().splitlines()[-4:])[:300]
            return f"./Allmake failed (exit {r.rc}); log {log} on the node; last lines: {tail}"
        n.tp.run(f"rm -f {shlex.quote(log)}")
        return ""

    def prepare(self, nodes: list[NodeRT]) -> None:
        """@brief Start and compile in every given node (in parallel); failing nodes are blocked.

        @param nodes Online nodes.
        """

        def one(n: NodeRT) -> None:
            err = self._start(n)
            if err:
                n.blocked = f"container: {err}"
                n.online = False
                n.error = n.blocked
                self.eng.ui.error(f"node {n.name}: {n.blocked}")

        with ThreadPoolExecutor(max_workers=max(1, len(nodes))) as ex:
            list(ex.map(one, nodes))

    def teardown(self) -> None:
        """@brief Remove all containers of this run (never raises)."""
        for node, i in self.info.items():
            n = self.eng.rt.get(node)
            if n is not None:
                n.tp.run(f"docker rm -f {i.name} >/dev/null 2>&1", timeout=60)
        self.info.clear()
