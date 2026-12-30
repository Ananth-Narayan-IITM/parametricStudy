"""@file containers.py
@brief Container runtime: one persistent container per node, compiled once, reused by every study.

The solver of a DAFoam study lives in the user's source tree on the node
(``containerSource``, for example ``~/AM24D038/DAFoam``).  ``./Allmake`` builds it **inside a
container** (the compiled libraries and the pip-installed package end up in the container's own
file system, not in the mounted tree), so the container is the thing that holds the build.

The master therefore keeps **one container per node**, named from the source folder and the image:

* **New node** (no such container): the container is created, ``./Allmake`` compiles once, a stamp
  (the newest modification time of the sources) is written inside the container, then the case starts.
* **Old node** (container running, same image, stamp equals the sources): nothing is compiled, the case
  just solves.
* **Changed sources** (stamp differs) or ``containerAllmake always``: ``./Allmake`` runs again in the
  same container.  A changed image replaces the container (refused while it is busy).

All of this happens **lazily**: a node is prepared only when the scheduler first sends a case to it,
while the other nodes keep working.  The decision and the build run on the node under ``flock`` on the
source folder, so two studies never build the same tree at the same time.  Cases run with
``docker exec`` in their job folder below the mount (the node's ``tempRoot`` lies inside
``containerSource``).  With ``containerKeep false`` the container is removed when the run ends;
``allParametric --clean-containers`` removes the kept ones.  Only the master (this Python code) knows
about all this: no code is installed on the node.
"""

from __future__ import annotations

import hashlib
import shlex
import threading
from dataclasses import dataclass
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .engine import Engine, NodeRT

LABEL = "parametricStudy=1"
STAMP = "$HOME/.parametricStudy_build"


@dataclass
class ContainerInfo:
    """@brief What the master knows about the container of one node."""

    name: str
    source: str
    mount: str


def _on(value: str, default: bool) -> bool:
    """@brief Read a yes/no setting."""
    v = value.strip().lower()
    if v in ("true", "yes", "on", "1"):
        return True
    if v in ("false", "no", "off", "0"):
        return False
    return default


class ContainerManager:
    """@brief Starts, builds, reuses and removes the per-node containers."""

    MODES = ("auto", "always", "never")

    def __init__(self, eng: Engine):
        """@brief Create the manager from the ``container*`` keys of paramDict.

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
        self.keep = _on(str(m.get("containerKeep", "true")), True)
        raw = str(m.get("containerAllmake", "auto")).strip().lower()
        # true = auto: "compile when the container is new or the sources changed" replaces "always compile"
        self.allmake = "never" if raw in ("false", "no", "off", "0") else ("auto" if _on(raw, False) else raw)
        try:
            self.allmake_timeout = int(str(m.get("containerAllmakeTimeout", "900")))
        except ValueError:
            self.allmake_timeout = 900
        self.info: dict[str, ContainerInfo] = {}
        self.threads: list[threading.Thread] = []

    # ---- names and paths ---------------------------------------------------
    def container_name(self, node: str, source: str) -> str:
        """@brief Stable name: node, source folder and image decide it (so every study finds it)."""
        h = hashlib.sha1(f"{source}|{self.image}|{self.mount}".encode()).hexdigest()[:8]
        return f"parametricStudy-{node}-{h}"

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

    def mode_problem(self) -> str:
        """@brief A text when ``containerAllmake`` has a value that is not understood."""
        if self.allmake in self.MODES:
            return ""
        return f"containerAllmake '{self.allmake}' is not one of: auto (default, true), always, never (false)"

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
            return (
                f"tempRoot {n.spec.temp_root} must be inside containerSource {src} "
                "(the container only sees that tree)"
            )
        if not n.tp.run(f"docker image inspect {shlex.quote(self.image)} >/dev/null 2>&1").ok:
            return f"docker image '{self.image}' not available (docker missing, no permission or image not loaded)"
        if (
            self.env_script
            and not n.tp.run(
                f"docker run --rm --entrypoint test {shlex.quote(self.image)} -f {shlex.quote(self.env_script)}"
            ).ok
        ):
            return (
                f"containerEnvScript {self.env_script} does not exist in the image {self.image}: OpenFOAM would not "
                "be loaded and the case stops with 'foamDictionary: command not found' "
                "(DAFoam image: /home/dafoamuser/dafoam/loadDAFoam.sh)"
            )
        if not n.tp.run(f"test -d {shlex.quote(src)} && test -w {shlex.quote(src)}").ok:
            return f"containerSource {src} is missing or not writable"
        return ""

    # ---- the script that runs on the node -------------------------------
    def _common(self, src: str, name: str) -> str:
        """@brief Shell definitions shared by the check and the prepare script."""
        q = shlex.quote
        return (
            f"SRC={q(src)}; NAME={q(name)}; IMAGE={q(self.image)}; STAMP='{STAMP}'\n"
            'newest() { cd "$SRC" 2>/dev/null && find src Allmake setup.py -type f '
            '-not -path "*/platforms/*" -not -path "*/lnInclude/*" -printf "%T@\\n" 2>/dev/null | sort -n | tail -1; }\n'
            'running() { [ "$(docker inspect -f \'{{.State.Running}}\' "$NAME" 2>/dev/null)" = true ]; }\n'
            'have() { docker exec "$NAME" bash -c "cat $STAMP 2>/dev/null" 2>/dev/null; }\n'
            'same_image() { [ "$(docker inspect -f "{{.Image}}" "$NAME" 2>/dev/null)" = '
            '"$(docker image inspect -f "{{.Id}}" "$IMAGE" 2>/dev/null)" ]; }\n'
        )

    def build_state(self, n: NodeRT) -> str:
        """@brief Read-only: what would happen at the first case on this node?

        @param n Online node.
        @return ``"current"`` or the reason why a compile will run (``""`` when unknown).
        """
        src = self.resolve_source(n)
        if not src:
            return ""
        script = (
            self._common(src, self.container_name(n.name, src))
            + 'if ! running; then echo "no container yet (first use compiles)"; exit 0; fi\n'
            + 'same_image || { echo "image changed"; exit 0; }\n'
            + '[ "$(have)" = "$(newest)" ] && echo __CURRENT__ || echo "sources changed since the last compile"\n'
        )
        r = n.tp.run("bash -s", stdin=script)
        lines = [x for x in r.out.splitlines() if x.strip()]
        if "__CURRENT__" in lines:
            return "current"
        return lines[0] if lines else ""

    def _prepare_script(self, n: NodeRT, src: str, name: str) -> str:
        """@brief The one script that decides, creates and builds under the lock."""
        q = shlex.quote
        t = self.allmake_timeout
        inner = f". {q(self.env_script)} >/dev/null 2>&1; cd {q(self.mount)} && ./Allmake"
        log = f"/tmp/parametricStudy-allmake-{self.eng.suite_id}-{n.name}.log"
        group = ""
        if self.group:
            group = f'GID=$(getent group {q(self.group)} | cut -d: -f3); [ -n "$GID" ] && GROUPARG="--group-add $GID"\n'
        shm = f"--shm-size {q(self.shm)}" if self.shm else ""
        return (
            self._common(src, name)
            + "GROUPARG=''\n"
            + group
            + f"MODE={self.allmake}\n"
            + f"exec 9<{q(src)}\n"
            + f"flock -w {t + 120} 9 || {{ echo '__FAILED__ another study holds the build lock for too long'; exit 0; }}\n"
            + "why=''\n"
            + "if running && same_image; then\n"
            + '  if [ "$MODE" = always ]; then why="containerAllmake always"; fi\n'
            + '  if [ "$MODE" = auto ] && [ "$(have)" != "$(newest)" ]; then why="sources changed since the last compile"; fi\n'
            + '  [ -z "$why" ] && [ "$MODE" != never ] && { echo __CURRENT__; exit 0; }\n'
            + '  [ "$MODE" = never ] && { echo __CURRENT__; exit 0; }\n'
            + "else\n"
            + '  if docker inspect "$NAME" >/dev/null 2>&1; then\n'
            + '    busy=$(docker top "$NAME" -eo args 2>/dev/null | grep -c "bash ./")\n'
            + '    [ "${busy:-0}" -gt 0 ] && { echo "__FAILED__ container $NAME is replaced (image changed) but is busy with another study"; exit 0; }\n'
            + '    docker rm -f "$NAME" >/dev/null 2>&1\n'
            + "  fi\n"
            + f'  docker run -d --name "$NAME" --label {LABEL} $GROUPARG -u {q(self.user)} '
            + f'--mount type=bind,src={q(src)},target={q(self.mount)} {shm} "$IMAGE" '
            + "bash -c 'umask 000; trap : TERM INT; sleep infinity & wait' >/dev/null 2>/tmp/parametricStudy-run.err "
            + "|| { echo \"__FAILED__ cannot start container: $(tail -n 2 /tmp/parametricStudy-run.err | tr '\\n' '|')\"; exit 0; }\n"
            + '  running || { echo "__FAILED__ container $NAME is not running"; exit 0; }\n'
            + '  why="new container"\n'
            + "fi\n"
            + '[ "$MODE" = never ] && { echo "__READY__ $why"; exit 0; }\n'
            + 'echo "__BUILDING__ $why"\n'
            + f'if timeout {t} docker exec "$NAME" bash -c {q(inner)} </dev/null > {log} 2>&1; then\n'
            + '  docker exec "$NAME" bash -c "echo $(newest) > $STAMP" </dev/null\n'
            + f"  rm -f {log}; echo __BUILT__\n"
            + 'else rc=$?; echo "__FAILED__ ./Allmake exit $rc, log '
            + f"{log} on the node: $(tail -n 3 {log} | tr '\\n' '|')\"; fi\n"
        )

    def _prepare(self, n: NodeRT) -> str:
        """@brief Make the node ready; returns an error text, or ``""``."""
        bad = self.mode_problem() or self.validate(n)
        if bad:
            return bad
        src = self.resolve_source(n)
        name = self.container_name(n.name, src)
        self.info[n.name] = ContainerInfo(name, src, self.mount)
        self.eng.ui.info(f"{n.name}: checking container {name}")
        t = self.allmake_timeout
        r = n.tp.run("bash -s", stdin=self._prepare_script(n, src, name), timeout=t + 300)
        out = r.out
        for line in out.splitlines():
            if line.startswith("__FAILED__"):
                self.info.pop(n.name, None)
                return line[11:].strip()[:400]
        why = next(
            (ln.split(" ", 1)[1] for ln in out.splitlines() if ln.startswith("__BUILDING__ ")), ""
        ).strip()
        if "__BUILT__" in out:
            self.eng.ui.ok(f"{n.name}: solver compiled once ({why})")
            return ""
        if "__CURRENT__" in out:
            self.eng.ui.info(f"{n.name}: container is current, nothing to compile")
            return ""
        if "__READY__" in out:
            self.eng.ui.info(f"{n.name}: container ready (containerAllmake never)")
            return ""
        self.info.pop(n.name, None)
        return f"could not prepare the container (exit {r.rc}): {(r.err or out).strip()[-200:]}"

    # ---- lazy preparation driven by the scheduler -----------------------
    def begin(self, n: NodeRT) -> None:
        """@brief Prepare a node in the background (the first case was assigned to it).

        @param n The node.
        """
        n.prep = "building"
        n.prep_since = self.eng.clock()

        def work() -> None:
            try:
                err = self._prepare(n)
            except Exception as exc:  # a crash here must never hang the run
                err = f"unexpected error while preparing the container: {exc}"
            if err:
                n.blocked = f"container: {err}"
                n.error = n.blocked
                n.online = False
                n.prep = "failed"
                self.eng.ui.error(f"node {n.name}: {n.blocked}")
            else:
                n.prep = "ready"

        th = threading.Thread(target=work, name=f"prep-{n.name}", daemon=True)
        self.threads.append(th)
        th.start()

    def teardown(self) -> None:
        """@brief End of run: remove the containers only with ``containerKeep false`` (never raises)."""
        for th in self.threads:
            th.join(timeout=5)
        if not self.keep:
            for node, i in list(self.info.items()):
                n = self.eng.rt.get(node)
                if n is not None:
                    n.tp.run(f"docker rm -f {i.name} >/dev/null 2>&1", timeout=60)
        self.info.clear()
        self.threads.clear()

    def remove_all(self, n: NodeRT) -> int:
        """@brief Remove every parametricStudy container of this node (``--clean-containers``).

        @param n Online node.
        @return Number of containers removed.
        """
        r = n.tp.run(
            # labelled containers, and the ones of the old versions that were only named paramstudy-...
            f"ids=$( {{ docker ps -a -q --filter label={LABEL}; docker ps -a -q --filter name=paramstudy-; }} | sort -u ); "
            '[ -n "$ids" ] && docker rm -f $ids | wc -l || echo 0',
            timeout=120,
        )
        try:
            return int(r.out.strip().splitlines()[-1])
        except (ValueError, IndexError):
            return 0
