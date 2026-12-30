"""@file transport.py
@brief How the master talks to a node: run a command, copy folders.

Two implementations share one interface:

* :class:`LocalTransport` - the node is this PC (no ssh);
* :class:`SshTransport`   - the node is reached with ``ssh`` and ``rsync``.

The node only ever receives bash: ``probe.sh`` and ``worker.sh`` from
``parametricStudy/node`` are piped over ssh into a job folder that is deleted again
once the results are back.  Nothing is installed or kept on a node.

``PARAMETRICSTUDY_SSH`` and ``PARAMETRICSTUDY_RSYNC`` replace the ssh and rsync commands
(the tests use fake ones that run "remote" commands on this PC).
"""

from __future__ import annotations

import os
import re
import shlex
import shutil
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from .config import NodeSpec

NODE_DIR = Path(__file__).resolve().parent / "node"

#: Files and folders that are never sent to a node or pulled back.
EXCLUDES = [
    "processor*/",
    "dynamicCode/",
    "[[]backup*[]]*",
    "log.*",
    "parametricStudy/",
    "paramDatabase/",
    "parametricLogs/",
    "parametricStatus/",
    "parametricWork/",
    "coreScalingLogs/",
]


class TransportError(Exception):
    """@brief The node could not be reached or the command failed to run."""


@dataclass
class Result:
    """@brief Outcome of a command."""

    rc: int
    out: str
    err: str

    @property
    def ok(self) -> bool:
        """@brief ``True`` for exit code 0."""
        return self.rc == 0

    @property
    def unreachable(self) -> bool:
        """@brief ``True`` when ssh itself failed (exit code 255) or timed out (124)."""
        return self.rc in (255, 124)


def retry(
    fn: Callable[[], Result],
    attempts: int = 3,
    delay: float = 1.0,
    sleep: Callable[[float], None] = time.sleep,
) -> Result:
    """@brief Call ``fn`` until it succeeds or the node answers with a real failure.

    Only network failures (:attr:`Result.unreachable`) are retried, with growing
    delays; a command that ran and failed is returned at once.

    @param fn Function returning a :class:`Result`.
    @param attempts Maximum calls.
    @param delay Seconds before the second call (doubles each time).
    @param sleep Sleep function (replaced in tests).
    @return The last result.
    """
    res = fn()
    for k in range(1, attempts):
        if not res.unreachable:
            break
        sleep(delay * (2 ** (k - 1)))
        res = fn()
    return res


class Transport:
    """@brief Interface and shared behaviour of node transports."""

    def __init__(self, node: NodeSpec, timeout: float = 60.0):
        """@param node The node. @param timeout Seconds before a command is given up."""
        self.node = node
        self.timeout = timeout

    def resolve(self) -> None:
        """@brief Replace a leading ``$HOME``, ``${HOME}`` or ``~`` of the node's paths by the home folder of the node.

        Done once per run, before the first command that uses a path.  Nothing to do for a local node
        (``nodes.conf`` is expanded when it is read).

        @throws TransportError when the home folder of the node cannot be read.
        """

    # to be provided by subclasses ------------------------------------
    def run(self, cmd: str, stdin: str | None = None, timeout: float | None = None) -> Result:
        """@brief Run a shell command on the node."""
        raise NotImplementedError

    def push_dir(self, local: Path, remote: str, excludes: list[str] | None = None) -> Result:
        """@brief Copy a local folder to ``remote`` (contents of ``local`` into ``remote``)."""
        raise NotImplementedError

    def pull_dir(self, remote: str, local: Path, excludes: list[str] | None = None) -> Result:
        """@brief Copy the contents of ``remote`` into the local folder."""
        raise NotImplementedError

    # shared --------------------------------------------------------
    def run_script(self, script: str, args: list[str], timeout: float | None = None) -> Result:
        """@brief Pipe a bash script from ``parametricStudy/node`` into ``bash -s`` on the node.

        @param script File name inside ``parametricStudy/node``.
        @param args Arguments for the script.
        @param timeout Seconds.
        @return The result.
        """
        text = (NODE_DIR / script).read_text()
        quoted = " ".join(shlex.quote(a) for a in args)
        return self.run(f"bash -s -- {quoted}", stdin=text, timeout=timeout)

    def probe(self, jobs: list[str]) -> tuple[dict[str, str], dict[str, list[str]]]:
        """@brief Facts about the node and the state of the given jobs.

        @param jobs Job folders on the node.
        @return ``(facts, job lines)`` where job lines map folder to
                ``[state, rc, start, end, peakKB, load]``.
        @throws TransportError when the node does not answer.
        """
        res = retry(lambda: self.run_script("probe.sh", [self.node.temp_root, *jobs], timeout=self.timeout))
        if not res.ok:
            raise TransportError(f"{self.node.name}: probe failed (exit {res.rc}): {res.err.strip()[:200]}")
        facts: dict[str, str] = {}
        job_lines: dict[str, list[str]] = {}
        for line in res.out.splitlines():
            if line.startswith("job "):
                f = line.split()
                job_lines[f[1]] = f[2:]
            elif "=" in line:
                k, v = line.split("=", 1)
                facts[k.strip()] = v.strip()
        return facts, job_lines

    def launch(self, job_dir: str, env: dict[str, str]) -> Result:
        """@brief Start ``worker.sh`` detached in a prepared job folder.

        @param job_dir Job folder on the node (must already hold ``case/``).
        @param env Lines for ``job.env``.
        @return Result; ``ok`` when the worker is running (its pid file exists).
        """
        envtext = "".join(f"{k}={shlex.quote(str(v))}\n" for k, v in env.items())
        script = (NODE_DIR / "worker.sh").read_text()
        d = shlex.quote(job_dir)
        # one ssh call: write job.env and worker.sh, start detached, wait for the pid file
        stdin = (
            f"cat > {d}/job.env <<'__PS_ENV__'\n{envtext}__PS_ENV__\n"
            f"cat > {d}/worker.sh <<'__PS_WORKER__'\n{script}\n__PS_WORKER__\n"
            f"cd {d} || exit 3\n"
            "rm -f job.state job.rc job.end job.pid job.peak job.load job.killed job.aborted\n"
            "setsid nohup bash worker.sh </dev/null >worker.log 2>&1 &\n"
            "for _ in $(seq 1 50); do [ -s job.pid ] && exit 0; sleep 0.1; done\n"
            "echo 'worker did not start' >&2; exit 4\n"
        )
        return self.run("bash -s", stdin=stdin, timeout=self.timeout)

    def scan_jobs(self, temp_root: str) -> list[tuple[str, str]]:
        """@brief Job folders on the node with the study that owns them (``PS_OWNER`` of ``job.env``).

        Used to find running jobs again when the master's registry was lost or damaged.

        @param temp_root Temp folder of the node.
        @return ``(job folder, owner study folder)`` pairs.
        """
        r = self.run(
            f'for d in {shlex.quote(temp_root)}/jobs/*/*/*; do [ -f "$d/job.env" ] || continue; '
            'o=$( . "$d/job.env" >/dev/null 2>&1; printf "%s" "$PS_OWNER" ); printf "%s\\t%s\\n" "$d" "$o"; done; exit 0'
        )
        out = []
        for line in r.out.splitlines() if r.ok else []:
            d, _, o = line.partition("\t")
            if d:
                out.append((d, o))
        return out

    def job_overview(self, temp_root: str) -> list[tuple[str, str, bool, int]]:
        """@brief Every job folder of the node: ``(folder, owner study, worker alive, size kB)``.

        @param temp_root Temp folder of the node.
        @return One tuple per folder under ``<temp_root>/jobs/*/*/*``; the owner is empty without a ``job.env``.
        """
        script = (
            f'for d in {shlex.quote(temp_root)}/jobs/*/*/*; do [ -d "$d" ] || continue; '
            'o=$( [ -f "$d/job.env" ] && . "$d/job.env" >/dev/null 2>&1; printf "%s" "$PS_OWNER" ); '
            'a=0; p=$(cat "$d/job.pid" 2>/dev/null); [ -n "$p" ] && kill -0 "$p" 2>/dev/null && a=1; '
            'k=$(du -sk "$d" 2>/dev/null | cut -f1); printf "%s\\t%s\\t%s\\t%s\\n" "$d" "$o" "$a" "${k:-0}"; done; exit 0'
        )
        r = self.run(script, timeout=120)
        out = []
        for line in r.out.splitlines() if r.ok else []:
            parts = line.split("\t")
            if len(parts) == 4:
                out.append((parts[0], parts[1], parts[2] == "1", int(parts[3]) if parts[3].isdigit() else 0))
        return out

    def size_kb(self, job_dir: str) -> int:
        """@brief Size of a job folder on the node in kB (0 when unknown)."""
        r = self.run(f"du -sk {shlex.quote(job_dir)} 2>/dev/null | cut -f1")
        txt = r.out.strip().splitlines()[0] if r.ok and r.out.strip() else ""
        return int(txt) if txt.isdigit() else 0

    def prepare_job(self, local_case: Path, job_dir: str) -> Result:
        """@brief Create the job folder and copy the case into ``job_dir/case``."""
        r = self.run(f"rm -rf {shlex.quote(job_dir)} && mkdir -p {shlex.quote(job_dir)}/case")
        if not r.ok:
            return r
        return self.push_dir(local_case, f"{job_dir}/case", [])

    def signal(self, job_dir: str, sig: str = "TERM") -> Result:
        """@brief Send a signal to the worker of a job (it stops the case and records TERMINATED)."""
        d = shlex.quote(job_dir)
        return self.run(f'p=$(cat {d}/job.pid 2>/dev/null); [ -n "$p" ] && kill -{sig} "$p"; exit 0')

    def abort_file(self, job_dir: str) -> Result:
        """@brief Create ``case/ABORT`` so the solver (controlDict) writes and stops.

        ``job.aborted`` records the request outside the case: the OpenFOAM ``abort`` function object deletes
        ``ABORT`` when it acts, and the case must still end as TERMINATED, not DONE.
        """
        d = shlex.quote(job_dir)
        return self.run(f"touch {d}/job.aborted {d}/case/ABORT")

    def remove_job(self, job_dir: str) -> Result:
        """@brief Delete a job folder after its results were pulled (and its empty parents)."""
        d = shlex.quote(job_dir)
        return self.run(
            f'rm -rf {d}; p=$(dirname {d}); rmdir "$p" 2>/dev/null; rmdir "$(dirname "$p")" 2>/dev/null; exit 0'
        )

    def read_file(self, path: str, tail: int = 0) -> str:
        """@brief Text of a file on the node (last ``tail`` lines when ``tail`` > 0)."""
        cmd = f"tail -n {tail} {shlex.quote(path)}" if tail else f"cat {shlex.quote(path)}"
        r = self.run(cmd + " 2>/dev/null")
        return r.out if r.ok else ""

    def follow_command(self, path: str, pidfile: str, lines: int = 20) -> str:
        """@brief Shell command that prints the last ``lines`` of a file and then every new line, until the job ends.

        ``tail -f`` stops with the process named in ``pidfile`` (the worker), so a finished case ends the stream.
        """
        q = shlex.quote
        return f"p=$(cat {q(pidfile)} 2>/dev/null); exec tail -n {int(lines)} ${{p:+--pid=$p}} -f {q(path)}"

    def follow_file(self, path: str, pidfile: str, lines: int = 20) -> int:
        """@brief Stream a growing file of the node to this terminal; returns the exit code (130 after Ctrl-C)."""
        raise NotImplementedError


class LocalTransport(Transport):
    """@brief The node is this PC."""

    def run(self, cmd: str, stdin: str | None = None, timeout: float | None = None) -> Result:
        """@brief Run ``cmd`` with ``bash -c``."""
        try:
            p = subprocess.run(
                ["bash", "-c", cmd],
                input=stdin,
                capture_output=True,
                text=True,
                timeout=timeout or self.timeout,
                check=False,
                close_fds=True,
            )
            return Result(p.returncode, p.stdout, p.stderr)
        except subprocess.TimeoutExpired:
            return Result(124, "", "timeout")

    def follow_file(self, path: str, pidfile: str, lines: int = 20) -> int:
        """@brief ``tail -f`` of a file of this PC to this terminal."""
        try:
            return subprocess.call(["bash", "-c", self.follow_command(path, pidfile, lines)])
        except KeyboardInterrupt:
            return 130

    def push_dir(self, local: Path, remote: str, excludes: list[str] | None = None) -> Result:
        """@brief ``rsync -a`` between two local folders."""
        return _rsync(["rsync", "-a", *_ex(excludes), f"{local}/", f"{remote}/"], self.timeout)

    def pull_dir(self, remote: str, local: Path, excludes: list[str] | None = None) -> Result:
        """@brief ``rsync -a`` between two local folders."""
        local.mkdir(parents=True, exist_ok=True)
        return _rsync(
            ["rsync", "-a", "--partial", "--delete", *_ex(excludes), f"{remote}/", f"{local}/"], self.timeout
        )


class SshTransport(Transport):
    """@brief The node is reached with ssh and rsync."""

    @staticmethod
    def ssh_cmd() -> list[str]:
        """@brief The ssh command (``PARAMETRICSTUDY_SSH`` or a batch-mode default)."""
        env = os.environ.get("PARAMETRICSTUDY_SSH")
        return shlex.split(env) if env else ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]

    @staticmethod
    def rsync_cmd() -> list[str]:
        """@brief The rsync command with the ssh command as its shell."""
        env = os.environ.get("PARAMETRICSTUDY_RSYNC")
        if env:
            return [*shlex.split(env), "-a"]
        return ["rsync", "-a", "-e", " ".join(shlex.quote(a) for a in SshTransport.ssh_cmd())]

    _home: str | None = None

    def resolve(self) -> None:
        """@brief Expand ``$HOME`` / ``${HOME}`` / ``~`` in tempRoot and envScript with the home of the node."""
        paths = (self.node.temp_root, self.node.env_script)
        if not any(re.match(r"(\$HOME|\$\{HOME\}|~)(/|$)", x) for x in paths):
            return
        if self._home is None:
            res = self.run('printf "%s" "$HOME"')
            if not res.ok or not res.out.strip().startswith("/"):
                raise TransportError(
                    f"cannot read $HOME of {self.node.name}: {res.err.strip()[:100] or res.out[:50]}"
                )
            self._home = res.out.strip()

        def one(x: str) -> str:
            return re.sub(r"^(\$HOME|\$\{HOME\}|~)(?=/|$)", lambda _m: self._home or "", x)

        self.node.temp_root = one(self.node.temp_root)
        self.node.env_script = one(self.node.env_script)

    def run(self, cmd: str, stdin: str | None = None, timeout: float | None = None) -> Result:
        """@brief Run ``cmd`` through ssh (stdin is ``/dev/null`` when none is given)."""
        try:
            p = subprocess.run(
                [*self.ssh_cmd(), self.node.name, cmd],
                input=stdin if stdin is not None else "",
                capture_output=True,
                text=True,
                timeout=timeout or self.timeout,
                check=False,
            )
            return Result(p.returncode, p.stdout, p.stderr)
        except subprocess.TimeoutExpired:
            return Result(124, "", "ssh timeout")

    def follow_file(self, path: str, pidfile: str, lines: int = 20) -> int:
        """@brief ``ssh node tail -f`` to this terminal (the remote tail ends with the worker or when ssh closes)."""
        try:
            return subprocess.call(
                [*self.ssh_cmd(), self.node.name, self.follow_command(path, pidfile, lines)]
            )
        except KeyboardInterrupt:
            return 130

    def _tar_push(self, local: Path, remote: str, excludes: list[str] | None) -> Result:
        """@brief ``tar | ssh node tar``: the fallback without rsync (same result: the contents of ``local`` in ``remote``)."""
        mk = f"mkdir -p {shlex.quote(remote)} && tar -C {shlex.quote(remote)} -xf -"
        return _pipe(
            ["tar", "-C", str(local), "-cf", "-", *_tar_ex(excludes), "."],
            [*self.ssh_cmd(), self.node.name, mk],
            self.timeout * 10,
        )

    def _tar_pull(self, remote: str, local: Path, excludes: list[str] | None) -> Result:
        """@brief ``ssh node tar | tar``: the fallback without rsync (the target is emptied first, like ``--delete``)."""
        for child in local.iterdir():
            shutil.rmtree(
                child, ignore_errors=True
            ) if child.is_dir() and not child.is_symlink() else child.unlink()
        cmd = f"tar -C {shlex.quote(remote)} -cf - {' '.join(shlex.quote(a) for a in _tar_ex(excludes))} ."
        return _pipe(
            [*self.ssh_cmd(), self.node.name, cmd], ["tar", "-C", str(local), "-xf", "-"], self.timeout * 10
        )

    @classmethod
    def rsync_missing(cls) -> bool:
        """@brief ``True`` when the rsync program is not installed on THIS machine (for example in a container)."""
        return shutil.which(cls.rsync_cmd()[0]) is None

    def push_dir(self, local: Path, remote: str, excludes: list[str] | None = None) -> Result:
        """@brief rsync a folder to the node (tar over ssh when rsync is not installed here)."""
        if self.rsync_missing():
            return self._tar_push(local, remote, excludes)
        return _rsync(
            [*self.rsync_cmd(), *_ex(excludes), f"{local}/", f"{self.node.name}:{remote}/"], self.timeout * 10
        )

    def pull_dir(self, remote: str, local: Path, excludes: list[str] | None = None) -> Result:
        """@brief rsync a folder from the node (tar over ssh when rsync is not installed here)."""
        local.mkdir(parents=True, exist_ok=True)
        if self.rsync_missing():
            return self._tar_pull(remote, local, excludes)
        return _rsync(
            [
                *self.rsync_cmd(),
                "--partial",
                "--delete",
                *_ex(excludes),
                f"{self.node.name}:{remote}/",
                f"{local}/",
            ],
            self.timeout * 10,
        )


def _tar_ex(excludes: list[str] | None) -> list[str]:
    """@brief tar ``--exclude`` arguments from rsync patterns (``processor*/`` becomes ``processor*``)."""
    return [f"--exclude={e.rstrip('/')}" for e in (excludes or [])]


def _pipe(producer: list[str], consumer: list[str], timeout: float) -> Result:
    """@brief Run ``producer | consumer`` and report the first failure."""
    try:
        a = subprocess.Popen(
            producer, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL
        )
        b = subprocess.Popen(consumer, stdin=a.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        assert a.stdout is not None
        a.stdout.close()
        _, berr = b.communicate(timeout=timeout)
        aerr = a.stderr.read() if a.stderr else b""
        arc = a.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        for p in (a, b):
            p.kill()
        return Result(124, "", "tar timeout")
    except FileNotFoundError as exc:
        return Result(127, "", f"{exc.filename} is not installed")
    # tar returns 1 when a file changed while it was read: the copy is complete enough, not an error
    if b.returncode != 0:
        return Result(b.returncode, "", berr.decode(errors="replace"))
    if arc > 1:
        return Result(arc, "", aerr.decode(errors="replace"))
    return Result(0, "", "")


def make_transport(node: NodeSpec, timeout: float = 60.0) -> Transport:
    """@brief Transport for a node: local for ``local``, ssh otherwise."""
    return LocalTransport(node, timeout) if node.transport == "local" else SshTransport(node, timeout)


def _ex(excludes: list[str] | None) -> list[str]:
    """@brief rsync ``--exclude`` arguments."""
    return [a for e in (excludes or []) for a in ("--exclude", e)]


def _rsync(cmd: list[str], timeout: float) -> Result:
    """@brief Run an rsync command and wrap the outcome."""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
        return Result(p.returncode, p.stdout, p.stderr)
    except subprocess.TimeoutExpired:
        return Result(124, "", "rsync timeout")
    except FileNotFoundError:
        return Result(127, "", "rsync is not installed")
