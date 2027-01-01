"""@file config.py
@brief Loading and checking a study: paramDict, tags, nodes and settings.

A *study* is a folder with ``system/paramDict`` (suite settings) and, for a
tagged suite, ``tags/<tag>/`` folders each with its own ``system/paramDict``
(prefix, processors, parameters).  Everything here is read-only; nothing is
written to disk.
"""

from __future__ import annotations

import itertools
import os
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from . import foamdict
from .util import natural_key, suggest

#: Entries a tag paramDict may override (everything else comes from the main file).
TAG_KEYS = [
    "solver",
    "prefix",
    "processors",
    "parameters",
    "requiredParameters",
    "geoParameters",
    "sets",
    "meshFile",
    "meshOut",
    "runComment",
    "runTag",
    "authorNote",
    "storeAllTime",
    "logTimeZone",
    "runScript",
    "continueFromPrevious",
]

#: Every entry the engine reads, used to catch typos (``utilisationTarget``).
KNOWN_KEYS = {
    "calibrationIdleMax",
    *TAG_KEYS,
    "tag",
    "tagCases",
    "tagMerge",
    "distributed",
    "nodesFile",
    "tagNodesFile",
    "tagAffinityFallback",
    "coreScreening",
    "coreList",
    "coreEffMin",
    "optimalCore",
    "availableCores",
    "maxConcurrentCases",
    "utilizationTarget",
    "continueFromPrevious",
    "scheduling",
    "smokeCases",
    "smokeWait",
    "lockWait",
    "smokeFailFast",
    "minSamples",
    "timingHalfLife",
    "terminateWait",
    "nodeLoadGuard",
    "nodeLoadMargin",
    "nodeLoadInterval",
    "capacityWaitReport",
    "studyType",
    "meshParameters",
    "runUser",
    "nodeIp",
    "sshIp",
    "identitySource",
    "node",
    "workerRuntime",
    "containerImage",
    "containerUser",
    "containerSource",
    "containerMount",
    "containerEnvScript",
    "containerGroup",
    "containerShmSize",
    "containerAllmake",
    "containerAllmakeLocal",
    "containerAllmakeTimeout",
    "containerKeep",
    "ompNumThreads",
    "mpiBinding",
    "containerKeepOnFailure",
    "strictNumbering",
    "updateDefaultModel",
    "loadWarnRepeat",
    "pollInterval",
    "launchRetries",
}

SCHEDULERS = ("auto", "fifo", "longestFirst", "shortestFirst", "area", "bestFit")


class ConfigError(Exception):
    """@brief A configuration problem the user must fix (message says how)."""


@dataclass
class Issue:
    """@brief One finding of the configuration check."""

    level: str  # "error" | "warn" | "info"
    message: str
    hint: str = ""


@dataclass
class NodeSpec:
    """@brief One worker node from ``nodes.conf``."""

    name: str
    transport: str  # "local" or "ssh"
    rank: int
    cores: str  # "auto" or an integer text
    temp_root: str
    env_script: str = "none"


@dataclass
class TagSpec:
    """@brief One tag (sub-study) with its parameter values."""

    name: str
    root: Path
    entries: dict[str, Any]
    prefix: str
    processors: int
    param_names: list[str]
    geo_params: list[str]
    combos: list[list[str]]
    solver: str = ""
    mesh_file: str = ""
    mesh_out: str = ""
    run_script: str = "Allrun"
    comment: str = ""
    run_tag: str = ""
    note: str = ""
    duplicates: list[list[str]] = field(default_factory=list)
    chain: bool = (
        False  # continueFromPrevious for this tag: its cases run one after the other, each from the last
    )
    fan: bool = False  # continueFromPrevious first: the first case is the parent, all others start from it in parallel

    @property
    def study_dir(self) -> Path:
        """@brief Folder with the archived cases."""
        return self.root / "parametricStudy"

    @property
    def db_dir(self) -> Path:
        """@brief Folder with ``caseMatrix.csv`` and ``paramTable.csv``."""
        return self.root / "paramDatabase"

    @property
    def log_dir(self) -> Path:
        """@brief Folder with the case logs."""
        return self.root / "parametricLogs"

    @property
    def status_dir(self) -> Path:
        """@brief Folder with the ``*.status`` files."""
        return self.root / "parametricStatus"

    @property
    def study_type(self) -> str:
        """@brief ``parametricStudy``, ``gridIndependence`` or both."""
        n = sum(1 for p in self.param_names if p in self.geo_params)
        if n == 0:
            return "parametricStudy"
        return "gridIndependence" if n == len(self.param_names) else "gridIndependence+parametricStudy"


class Settings:
    """@brief Typed access to the suite settings with their defaults."""

    def __init__(self, entries: dict[str, Any]):
        """@param entries Parsed main paramDict."""
        self.e = entries

    def _s(self, key: str, default: str) -> str:
        v = self.e.get(key)
        return default if v is None or isinstance(v, (list, dict)) else str(v)

    def _i(self, key: str, default: int, lo: int = 0) -> int:
        try:
            return max(lo, int(float(self._s(key, str(default)))))
        except ValueError:
            return default

    def _f(self, key: str, default: float) -> float:
        try:
            return float(self._s(key, str(default)))
        except ValueError:
            return default

    @property
    def distributed(self) -> bool:
        """@brief Whether ssh nodes are used."""
        return foamdict.as_bool(self.e.get("distributed"), False)

    @property
    def utilization(self) -> float:
        """@brief Fraction of the cores that may be used for ranks."""
        return min(1.0, max(0.05, self._f("utilizationTarget", 0.9)))

    @property
    def scheduling(self) -> str:
        """@brief Scheduler name."""
        return self._s("scheduling", "auto")

    @property
    def min_samples(self) -> int:
        """@brief Finished cases needed before estimates are trusted."""
        return self._i("minSamples", 5, 1)

    @property
    def half_life(self) -> float:
        """@brief Days after which an old observation counts half."""
        return max(1.0, self._f("timingHalfLife", 90))

    @property
    def smoke_cases(self) -> int:
        """@brief Cheap cases started first to test the setup."""
        return self._i("smokeCases", 2)

    @property
    def lock_wait(self) -> float:
        """@brief Seconds between two tries when the study is in use by another run or edit (0: stop with a message)."""
        return max(0.0, self._f("lockWait", 0.0))

    @property
    def smoke_wait(self) -> int:
        """@brief Seconds to wait for a smoke case."""
        return self._i("smokeWait", 120)

    @property
    def smoke_fail_fast(self) -> bool:
        """@brief Stop when every smoke case fails."""
        return foamdict.as_bool(self.e.get("smokeFailFast"), True)

    @property
    def load_guard(self) -> bool:
        """@brief Whether foreign CPU load is checked before a launch."""
        return foamdict.as_bool(self.e.get("nodeLoadGuard"), True)

    @property
    def load_margin(self) -> int:
        """@brief Extra free CPUs required per launch."""
        return self._i("nodeLoadMargin", 0)

    @property
    def calibration_idle_max(self) -> float:
        """@brief Cores other people may use on a node for it to count as free for ``-C`` (default 0.5)."""
        return max(0.0, self._f("calibrationIdleMax", 0.5))

    @property
    def load_interval(self) -> int:
        """@brief Seconds between CPU samples of one node."""
        return self._i("nodeLoadInterval", 5, 1)

    @property
    def poll_interval(self) -> float:
        """@brief Seconds between status polls of the nodes."""
        return max(0.2, self._f("pollInterval", 2.0))

    @property
    def launch_retries(self) -> int:
        """@brief Attempts to start one job on a node."""
        return self._i("launchRetries", 3, 1)

    @property
    def min_free_disk_gb(self) -> float:
        """@brief A node with less free disk (GB) in its temp folder takes no new case."""
        return max(0.0, self._f("minFreeDiskGB", 2.0))

    @property
    def launch_delay(self) -> float:
        """@brief Seconds before the second launch attempt (doubles per attempt)."""
        return max(0.0, self._f("launchDelay", 2.0))

    @property
    def terminate_wait(self) -> int:
        """@brief Seconds ``--terminate-cases`` waits for the solver to stop."""
        return self._i("terminateWait", 120)

    @property
    def strict_numbering(self) -> bool:
        """@brief Whether ``--append`` refuses when case numbers have a gap."""
        return foamdict.as_bool(self.e.get("strictNumbering"), False)

    @property
    def update_default_model(self) -> bool:
        """@brief Whether finished runs also refine the PC's default model (default: no; ``-C`` is the way to change it)."""
        return foamdict.as_bool(self.e.get("updateDefaultModel"), False)

    @property
    def tz(self) -> str:
        """@brief Zone for printed times."""
        return self._s("logTimeZone", "Asia/Kolkata")

    @property
    def runtime(self) -> str:
        """@brief ``openfoam`` or ``container``."""
        return self._s("workerRuntime", "openfoam")

    @property
    def tag_fallback(self) -> bool:
        """@brief Whether a tag may spill over to nodes outside its list."""
        return foamdict.as_bool(self.e.get("tagAffinityFallback"), True)

    @property
    def store_all_time(self) -> bool:
        """@brief Reconstruct and archive every written time of a parallel case."""
        return foamdict.as_bool(self.e.get("storeAllTime"), False)

    @property
    def core_screening(self) -> bool:
        """@brief Time the case for each rank count of ``coreList`` instead of a normal run."""
        return foamdict.as_bool(self.e.get("coreScreening"), False)

    @property
    def core_list(self) -> list[int]:
        """@brief Rank counts of the screening (invalid entries are reported by the check)."""
        raw = self.e.get("coreList")
        items = raw if isinstance(raw, list) else ([] if raw is None else [raw])
        out: list[int] = []
        for x in items:
            try:
                out.append(int(float(str(x))))
            except ValueError:
                out.append(-1)
        return out

    @property
    def core_eff_min(self) -> float:
        """@brief Minimum parallel efficiency counted as good (0..1)."""
        try:
            return float(self._s("coreEffMin", "0.5"))
        except ValueError:
            return 0.5

    @property
    def continue_from_previous(self) -> bool:
        """@brief Chain cases serially, each starting from the previous result."""
        return chain_mode(self.e.get("continueFromPrevious")) != ""


def chain_mode(value: Any) -> str:
    """@brief The ``continueFromPrevious`` entry as a mode.

    @param value The entry (``true``/``chain``: one case after the other, each from the previous result;
        ``first``: the first case is the parent, every other case starts from it and they run in parallel).
    @return ``"chain"``, ``"first"`` or ``""`` (off).
    """
    word = str(value).strip().lower() if value is not None else ""
    if word in ("first", "fan", "parent"):
        return "first"
    return "chain" if foamdict.as_bool(value, False) or word == "chain" else ""


def physical_cores_local() -> int:
    """@brief Physical cores of this PC (affinity-clamped), at least 1."""
    try:
        import subprocess

        out = subprocess.run(
            ["lscpu", "-p=core,socket"], capture_output=True, text=True, timeout=5, check=False
        ).stdout
        pairs = {tuple(line.split(",")[:2]) for line in out.splitlines() if line and not line.startswith("#")}
        n = len(pairs)
    except (OSError, ValueError):
        n = 0
    try:
        aff = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        aff = os.cpu_count() or 1
    return max(1, min(n or aff, aff))


def parse_nodes(path: Path, study_root: Path) -> list[NodeSpec]:
    """@brief Read ``nodes.conf``.

    @param path The file; a missing file means one local node.
    @param study_root Used to place the temporary root of local nodes.
    @return Node list in file order.
    @throws ConfigError for a malformed line.
    """
    local_temp = str(study_root / "parametricSuite" / "work")
    if not path.is_file():
        return [NodeSpec("local", "local", 0, "auto", local_temp)]
    nodes: list[NodeSpec] = []
    seen: set[str] = set()
    for no, raw in enumerate(path.read_text().splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        f = line.split()
        if len(f) < 4:
            raise ConfigError(
                f"{path}:{no}: expected 'name transport rank cores [tempRoot] [envScript]' (paths may start with $HOME, ${{HOME}} or ~: the home of that node), got '{line}'"
            )
        name, transport = f[0], f[1]
        if transport not in ("local", "ssh"):
            raise ConfigError(f"{path}:{no}: transport must be 'local' or 'ssh', not '{transport}'")
        if name in seen:
            raise ConfigError(f"{path}:{no}: node '{name}' is listed twice")
        seen.add(name)
        try:
            rank = int(f[2])
        except ValueError:
            raise ConfigError(f"{path}:{no}: rank must be an integer, not '{f[2]}'") from None
        cores = f[3]
        if cores != "auto" and not (cores.isdigit() and int(cores) >= 1):
            raise ConfigError(f"{path}:{no}: cores must be 'auto' or a positive integer, not '{cores}'")
        temp = f[4] if len(f) > 4 else "auto"
        if temp in ("auto", "none", "-"):  # 'none' as a placeholder must never become a folder named "none"
            if transport == "ssh":
                raise ConfigError(
                    f"{path}:{no}: ssh node '{name}' needs an explicit tempRoot (a folder on that node)"
                )
            temp = local_temp
        env = f[5] if len(f) > 5 else "none"
        if transport == "local":  # this PC: expand $HOME, ${HOME}, ~ and other variables now
            temp = os.path.expanduser(os.path.expandvars(temp))
            env = env if env == "none" else os.path.expanduser(os.path.expandvars(env))
        nodes.append(NodeSpec(name, transport, rank, cores, temp, env))
    if not nodes:
        raise ConfigError(f"{path}: no node listed")
    return nodes


def parse_speed_conf(path: Path) -> dict[str, float]:
    """@brief Read ``nodeSpeed.conf`` (``name factor`` per line).

    @param path The file (may be missing).
    @return Node name to user-defined speed.
    """
    out: dict[str, float] = {}
    if not path.is_file():
        return out
    for raw in path.read_text().splitlines():
        f = raw.split("#", 1)[0].split()
        if len(f) >= 2:
            try:
                v = float(f[1])
            except ValueError:
                continue
            if v > 0:
                out[f[0]] = v
    return out


class Study:
    """@brief A fully loaded study (read-only view of the folder)."""

    def __init__(self, root: Path):
        """@brief Load the study.

        @param root Study folder.
        @throws ConfigError when ``system/paramDict`` is missing or broken.
        """
        self.root = root.resolve()
        main_file = self.root / "system" / "paramDict"
        if not main_file.is_file():
            raise ConfigError(
                f"{main_file} not found",
            )
        try:
            self.main = foamdict.load(main_file)
        except (foamdict.FoamParseError, OSError) as exc:
            raise ConfigError(f"cannot read paramDict: {exc}") from exc
        self.settings = Settings(self.main)
        self.tagged = foamdict.as_bool(self.main.get("tag"), False)
        self.tags: list[TagSpec] = []
        self.issues: list[Issue] = []
        self._load_tags()
        self.nodes = self._load_nodes()
        self.tag_nodes = self._load_tag_nodes()
        self.speed_override = parse_speed_conf(self.root / "system" / "nodeSpeed.conf")

    # ------------------------------------------------------------------
    @property
    def tag_names(self) -> list[str]:
        """@brief Names of the tags in run order."""
        return [t.name for t in self.tags]

    def tag(self, name: str) -> TagSpec:
        """@brief Look up a tag.

        @param name Tag name.
        @return The tag.
        @throws ConfigError with a suggestion for a typo.
        """
        for t in self.tags:
            if t.name == name:
                return t
        hint = suggest(name, self.tag_names)
        raise ConfigError(
            f"unknown tag '{name}'"
            + (f" (did you mean '{hint}'?)" if hint else f" (tags: {', '.join(self.tag_names)})")
        )

    @property
    def prefix(self) -> str:
        """@brief Case-name prefix shared by all tags."""
        return self.tags[0].prefix if self.tags else str(self.main.get("prefix", "c"))

    @property
    def timings_dir(self) -> Path:
        """@brief Folder of the study's own timing model."""
        return Path(os.environ.get("PARAMETRIC_TIMINGS_DIR", self.root / "paramTimings"))

    @property
    def history_file(self) -> Path:
        """@brief The history file."""
        return self.root / "parametricHistory.txt"

    # ------------------------------------------------------------------
    def _tag_entries(self, name: str, root: Path) -> dict[str, Any]:
        """@brief Main entries overlaid with the tag's own entries."""
        merged = {k: v for k, v in self.main.items() if k in TAG_KEYS or k not in KNOWN_KEYS}
        tag_file = root / "system" / "paramDict"
        if root != self.root:
            if not tag_file.is_file():
                raise ConfigError(f"tag '{name}': {tag_file} not found")
            try:
                own = foamdict.load(tag_file)
            except foamdict.FoamParseError as exc:
                raise ConfigError(f"tag '{name}': {exc}") from exc
            for k, v in own.items():
                merged[k] = v
        return merged

    def _load_tags(self) -> None:
        """@brief Build the :class:`TagSpec` list."""
        if self.tagged:
            names = foamdict.as_list(self.main.get("tagCases"))
            if not names:
                raise ConfigError(
                    "tag is true but tagCases is empty",
                )
            roots = [(n, self.root / "tags" / n) for n in names]
            for n, r in roots:
                if not r.is_dir():
                    raise ConfigError(f"tag '{n}': folder {r} does not exist")
            if len(set(names)) != len(names):
                raise ConfigError("tagCases lists a tag twice")
        else:
            roots = [("main", self.root)]
        for name, root in roots:
            self.tags.append(self._make_tag(name, root))
        prefixes = {t.prefix for t in self.tags}
        if len(prefixes) > 1:
            raise ConfigError(
                f"all tags must use the same prefix, found: {', '.join(sorted(prefixes))}",
            )

    def unlisted_tags(self) -> list[tuple[str, TagSpec | None, str]]:
        """@brief The tag folders in ``tags/`` that ``tagCases`` does not list (read only, for ``-m``).

        @return ``(name, spec, problem)`` per folder; ``spec`` is ``None`` when its paramDict cannot be read (``problem`` says why).
        """
        out: list[tuple[str, TagSpec | None, str]] = []
        if not self.tagged or not (self.root / "tags").is_dir():
            return out
        listed = {t.name for t in self.tags}
        for d in sorted((self.root / "tags").iterdir(), key=lambda p: natural_key(p.name)):
            if not d.is_dir() or d.name in listed:
                continue
            try:
                out.append((d.name, self._make_tag(d.name, d), ""))
            except (ConfigError, foamdict.FoamParseError, OSError) as exc:
                out.append((d.name, None, str(exc)))
        return out

    def _make_tag(self, name: str, root: Path) -> TagSpec:
        """@brief Parse one tag."""
        e = self._tag_entries(name, root)
        try:
            procs = int(float(str(e.get("processors", "1"))))
        except ValueError:
            raise ConfigError(
                f"tag '{name}': processors must be an integer, got '{e.get('processors')}'"
            ) from None
        if procs < 1:
            raise ConfigError(f"tag '{name}': processors must be >= 1")
        names = foamdict.as_list(e.get("parameters")) or foamdict.as_list(e.get("meshParameters"))
        geo = foamdict.as_list(e.get("geoParameters")) or (
            names if "meshParameters" in e and "parameters" not in e else []
        )
        # constants: a required parameter that is not varied but has one value in paramDict (``Pr 1e4;``) is added to
        # every case, also to every row of ``sets``, so the rows only hold what changes
        fixed = {
            r: foamdict.as_list(e.get(r))[0]
            for r in foamdict.as_list(e.get("requiredParameters"))
            if r not in names and len(foamdict.as_list(e.get(r))) == 1
        }
        mode = chain_mode(e.get("continueFromPrevious"))  # in the tag's paramDict, or the main one for all
        chain = mode != ""
        combos, dups = self._combos(name, e, names, keep_duplicates=chain, fixed=list(fixed.values()))
        names = [*names, *fixed]
        return TagSpec(
            name=name,
            root=root,
            entries=e,
            prefix=str(e.get("prefix", "c")),
            processors=procs,
            param_names=names,
            geo_params=geo,
            combos=combos,
            solver=str(e.get("solver", "")),
            mesh_file=str(e.get("meshFile", "")),
            mesh_out=str(e.get("meshOut", "")),
            run_script=str(e.get("runScript", "Allrun")),
            comment=str(e.get("runComment", "")),
            run_tag=str(e.get("runTag", "")),
            note=str(e.get("authorNote", "")),
            duplicates=dups,
            chain=chain,
            fan=mode == "first",
        )

    @staticmethod
    def _combos(
        tag: str,
        e: dict[str, Any],
        names: list[str],
        keep_duplicates: bool = False,
        fixed: list[str] | None = None,
    ) -> tuple[list[list[str]], list[list[str]]]:
        """@brief Cartesian product or explicit ``sets``, without duplicates."""
        if not names:
            return [], []
        raw: list[list[str]]
        sets = e.get("sets")
        if isinstance(sets, list) and sets:
            raw = []
            for i, row in enumerate(sets, 1):
                r = [str(x) for x in row] if isinstance(row, list) else str(row).split()
                if len(r) != len(names):
                    raise ConfigError(
                        f"tag '{tag}': sets row {i} has {len(r)} values but parameters has {len(names)} ({' '.join(names)})"
                    )
                raw.append(r)
        else:
            lists: list[list[str]] = []
            for n in names:
                v = foamdict.as_list(e.get(n))
                if not v:
                    raise ConfigError(
                        f"tag '{tag}': parameter '{n}' has no value list; add  {n} (v1 v2 ...);"
                    )
                lists.append(v)
            raw = [list(c) for c in itertools.product(*lists)]
        raw = [[*r, *(fixed or [])] for r in raw]
        seen: set[tuple[str, ...]] = set()
        out: list[list[str]] = []
        dups: list[list[str]] = []
        for r in raw:
            key = tuple(r)
            if (
                key in seen and not keep_duplicates
            ):  # a chain (hysteresis) revisits the same values on purpose
                dups.append(r)
            else:
                seen.add(key)
                out.append(r)
        return out, dups

    def _load_nodes(self) -> list[NodeSpec]:
        """@brief Nodes used by this study (only the local one when not distributed)."""
        file = self.root / str(self.main.get("nodesFile", "system/nodes.conf"))
        nodes = parse_nodes(file, self.root)
        if not self.settings.distributed:
            local = [n for n in nodes if n.transport == "local"]
            nodes = local[:1] or [
                NodeSpec("local", "local", 0, "auto", str(self.root / "parametricSuite" / "work"))
            ]
        return nodes

    def _load_tag_nodes(self) -> dict[str, list[str]]:
        """@brief Positional tag to node list mapping (``all`` = every node)."""
        out = {t.name: [n.name for n in self.nodes] for t in self.tags}
        file = self.root / str(self.main.get("tagNodesFile", "system/tagNodes.conf"))
        if not file.is_file():
            return out
        lines = [ln.split("#", 1)[0].split() for ln in file.read_text().splitlines()]
        lines = [ln for ln in lines if ln]
        known = {n.name for n in self.nodes}
        for tag, ln in zip(self.tags, lines):
            if ln == ["all"]:
                continue
            ok = [x for x in ln if x in known]
            bad = [x for x in ln if x not in known]
            if bad:
                self.issues.append(
                    Issue(
                        "warn",
                        f"tagNodes.conf: tag '{tag.name}' lists unknown node(s) {', '.join(bad)}",
                        "fix the name or add it to nodes.conf",
                    )
                )
            if ok:
                out[tag.name] = ok
        return out

    # ------------------------------------------------------------------
    def check(self) -> list[Issue]:
        """@brief Static checks of paramDict entries and parameters.

        @return Findings (errors first); never raises.
        """
        issues = list(self.issues)
        for key in self.main:
            if key not in KNOWN_KEYS and not self._is_param_key(key):
                s = suggest(key, sorted(KNOWN_KEYS))
                issues.append(
                    Issue(
                        "warn",
                        f"unknown entry '{key}' in system/paramDict",
                        f"did you mean '{s}'?" if s else "ignored",
                    )
                )
        st = self.settings
        if st.core_screening:
            cl = st.core_list
            if not cl:
                issues.append(
                    Issue("error", "coreScreening is true but coreList is empty", "coreList (1 2 4 8);")
                )
            elif cl[0] != 1 or any(c < 1 for c in cl) or len(set(cl)) != len(cl):
                issues.append(
                    Issue(
                        "error",
                        f"coreList {cl} is not valid",
                        "positive, distinct rank counts that start with 1 (the serial baseline for the speedup)",
                    )
                )
            if not 0 < st.core_eff_min <= 1:
                issues.append(Issue("error", f"coreEffMin {st.core_eff_min} is not in (0, 1]", "e.g. 0.8"))
            if st.continue_from_previous or any(t.chain for t in self.tags):
                issues.append(
                    Issue(
                        "error",
                        "continueFromPrevious cannot be combined with coreScreening",
                        "use one of them",
                    )
                )
        word = str(self.main.get("continueFromPrevious", "")).strip().lower()
        if word and word not in (
            "true",
            "false",
            "yes",
            "no",
            "on",
            "off",
            "chain",
            "first",
            "fan",
            "parent",
            "0",
            "1",
        ):
            issues.append(
                Issue(
                    "error",
                    f"continueFromPrevious {word}: unknown value",
                    "use  true  (one case after the other),  first  (all cases start from the first) or  false",
                )
            )
        for t in self.tags:
            if not t.chain:
                continue
            moving = [
                p
                for p in t.geo_params
                if p in t.param_names and len({c[t.param_names.index(p)] for c in t.combos}) > 1
            ]
            if moving:
                issues.append(
                    Issue(
                        "error",
                        f"tag '{t.name}': continueFromPrevious with geoParameters that change ({' '.join(moving)})",
                        "the mesh must stay the same along the chain; a geoParameter with one value is fine",
                    )
                )
        sched = self.settings.scheduling
        if sched not in SCHEDULERS:
            issues.append(
                Issue("error", f"scheduling '{sched}' is not valid", f"use one of: {', '.join(SCHEDULERS)}")
            )
        for t in self.tags:
            if not t.param_names:
                issues.append(
                    Issue(
                        "error", f"tag '{t.name}': no parameters", "add  parameters (A B);  and value lists"
                    )
                )
            req = foamdict.as_list(t.entries.get("requiredParameters"))
            lacking = [r for r in req if r not in t.param_names]
            if lacking:
                issues.append(
                    Issue(
                        "error",
                        f"tag '{t.name}': requiredParameters {' '.join(lacking)} not in the parameters of paramDict "
                        f"({' '.join(t.param_names)})",
                        "a constant: give it one value (e.g.  Pr 1e4;); a varied one: put it in parameters; "
                        "or remove it from requiredParameters",
                    )
                )
            if t.duplicates:
                issues.append(
                    Issue(
                        "warn",
                        f"tag '{t.name}': {len(t.duplicates)} duplicate parameter combination(s) skipped",
                        "",
                    )
                )
            calc = t.root / "calculationScript"
            if not calc.is_file():
                issues.append(Issue("error", f"tag '{t.name}': calculationScript missing", f"create {calc}"))
            else:
                keys = {k for k, _ in foamdict.iter_entries(calc)}
                for p in t.param_names:
                    if p in t.geo_params:
                        geo = t.root / t.mesh_file if t.mesh_file else None
                        if geo is None or not foamdict.has_geo_variable(geo, p):
                            issues.append(
                                Issue(
                                    "error",
                                    f"tag '{t.name}': geo parameter '{p}' not found in {t.mesh_file or 'meshFile'}",
                                    f"add a line  {p} = <value>;  to the .geo file",
                                )
                            )
                    elif p not in keys:
                        issues.append(
                            Issue(
                                "error",
                                f"tag '{t.name}': parameter '{p}' not in calculationScript",
                                f"add a line  {p} <value>;  to {calc.name}",
                            )
                        )
            if not (t.root / t.run_script).is_file():
                issues.append(
                    Issue(
                        "error",
                        f"tag '{t.name}': run script '{t.run_script}' missing",
                        "create it or set runScript",
                    )
                )
            else:
                try:
                    run_text = (t.root / t.run_script).read_text(errors="replace")
                except OSError:
                    run_text = ""
                if t.chain:
                    text = "".join(
                        "\n".join(
                            ln
                            for ln in f.read_text(errors="replace").splitlines()
                            if not ln.lstrip().startswith("#")
                        )
                        for f in (t.root / "AllrunSimple", t.root / t.run_script, t.root / "preProcessing")
                        if f.is_file()
                    )
                    if "PS_CHAIN" not in text:
                        risky = sorted(
                            set(
                                re.findall(
                                    r"\b(setFields|setExprFields|funkySetFields|potentialFoam|mapFields|gmshToFoam|"
                                    r"blockMesh|renumberMesh|snappyHexMesh|extrudeMesh|fluentMeshToFoam|"
                                    r"changeDictionary)\b",
                                    text,
                                )
                            )
                        )
                        issues.append(
                            Issue(
                                "error",
                                f"tag '{t.name}': continueFromPrevious {'first' if t.fan else 'true'}, but the case "
                                f"script never looks at PS_CHAIN"
                                + (f" and runs {', '.join(risky)}" if risky else "")
                                + ": it would mesh and seed again and overwrite the solution handed over "
                                "(the fields follow the cell order of the previous mesh)",
                                "guard the commands that mesh, seed or renumber, as in "
                                "testCase/container/tags/lidFan/AllrunSimple:  "
                                'if [ -n "${PS_CHAIN:-}" ]; then (continuation of $PS_CHAIN_FROM: skip them) '
                                "else (mesh, setExprFields ...) fi",
                            )
                        )
                if "runDetails.sh" in run_text or "run_detailed_case" in run_text:
                    issues.append(
                        Issue(
                            "error",
                            f"tag '{t.name}': {t.run_script} is written for the old bash engine "
                            "(it sources core/runDetails.sh, which the nodes do not have)",
                            "the worker records time, log and exit code itself: make it just  "
                            'cd "$(dirname "$0")" || exit 1; exec ./AllrunSimple',
                        )
                    )
        order = {"error": 0, "warn": 1, "info": 2}
        return sorted(issues, key=lambda i: order.get(i.level, 3))

    def _is_param_key(self, key: str) -> bool:
        """@brief Whether ``key`` is a parameter value list of some tag."""
        return any(key in t.param_names for t in self.tags) or key in foamdict.as_list(
            self.main.get("parameters")
        )
