#!/usr/bin/env python3
"""Dispatch Lead CI builds (GitHub Actions with automatic Codemagic mac_mini_m2 fallback) and wait for Feather publish.

Run through scripts/ci/build.sh:

    scripts/ci/build.sh <branch> ["<subtitle>" ["<notes>"]]

Environment:
    CI_BACKEND=auto     auto | gh | codemagic
                        auto: GH macos-15 (120s) -> GH macos-15-intel (120s) -> Codemagic mac_mini_m2 fallback
    PUBLISH=true        set false/0/no to build and verify without publishing to Feather
    QUEUE_LIMIT=120     seconds a GH runner may stay queued before trying the next runner / backend
    TRACK=""            optional Feather track slug (blank = auto from branch name)
    TRACK_TITLE=""      optional Feather card title suffix
    SUBTITLE=""         fallback subtitle if not passed as positional arg 2
    NOTES=""            fallback changelog notes if not passed as positional arg 3
    RETRY_AFTER_FIX=""  override failure cache after an external fix (e.g. secret or Drive sharing)
    DRY_RUN=1           preflight, version tag, and step limits only; dispatches nothing
    CODEMAGIC_APP_ID="" Codemagic app id (default: read from local .agents/rules/ci.json)
    CODEMAGIC_HELPER="" optional explicit path to shared ios-ci-build/scripts/codemagic.py
    ALLOW_PERSONAL_GH=1 opt-in fallback to personal gh/git if gh-bot/git-bot is unavailable

Exit codes: 0 built (and published); 1 failed; 2 usage or preflight; 3 rerun refused;
4 no runner picked the job up; 143 stopped by a signal.
"""
from __future__ import annotations

import importlib.util
import json
import math
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Sequence, Tuple

REPO = "Rus-IP/lead"
FEATHER = "Rus-IP/feather-repo"
WORKFLOW = "build.yml"
APP = "swiftgram"
ARM, INTEL = "macos-15", "macos-15-intel"

CODEMAGIC_WORKFLOW_ID = "lead-ipa"
CODEMAGIC_ARTIFACT_NAME = "Lead-injected.ipa"
CODEMAGIC_STEP_TIMEOUT_S = 900
CODEMAGIC_TOTAL_TIMEOUT_S = 1500
CODEMAGIC_QUEUE_LIMIT_S = 300
CODEMAGIC_ARTIFACT_TTL_S = 600

# Kept equal to the timeout-minutes in .github/workflows/build.yml (test_ci_build.py checks it).
CEILINGS_MIN = {
    "Install ldid": 5,
    "Install dpkg": 10,
    "Build packages": 15,
    "Upload packages": 5,
    "Inject into IPA": 10,
    "Upload IPA": 5,
    "Publish to Feather repo": 5,
}
JOB_CEILING_MIN = 30
PUBLISH_CEILING_MIN = 10
SAMPLES = 5
HEAD_TAIL = 40

TRANSIENT = re.compile(
    r"runner has received a shutdown signal|lost communication with the server|"
    r"The hosted runner encountered an error|curl: \((?:6|7|18|28|35|52|56)\)|Could not resolve host|"
    r"Connection reset by peer|502 Bad Gateway|503 Service Unavailable|Failed to download action",
    re.I,
)
CAPACITY = re.compile(
    r"The job was not acquired by Runner|capacity constraints|"
    r"No runner matching the specified labels",
    re.I,
)
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
FRAC_SEC_RE = re.compile(r"\.(\d+)")

ACTIVE: Dict[str, Any] = {"backend": None, "repo": None, "run": None, "cm": None, "cm_token": None}


# ---------- pure logic (tested by test_ci_build.py) ----------

def step_keys(names: Sequence[str]) -> List[str]:
    seen: Dict[str, int] = {}
    keys: List[str] = []
    for name in names:
        n = seen.get(name, 0)
        seen[name] = n + 1
        keys.append(name if n == 0 else f"{name} #{n + 1}")
    return keys


def kept_samples(samples: Sequence[float]) -> List[float]:
    five = list(samples)[:SAMPLES]
    if not five:
        return []
    med = statistics.median(five)
    return [s for s in five if med <= 0 or s <= 3 * med]


def _formula(base: float) -> float:
    return max(3 * base, base + 120)


def step_limit(this_runner: Sequence[float], other_runner: Sequence[float], ceiling_s: int) -> Tuple[int, str]:
    this = list(this_runner)[:SAMPLES]
    other = list(other_runner)[:SAMPLES]
    if len(this) >= 3:
        kept = kept_samples(this)
        limit, how = _formula(statistics.mean(kept)), f"mean of {len(kept)} runs"
    elif this:
        worst = max(this)
        limit, how = max(4 * worst, worst + 300), f"{len(this)} run(s) only"
    elif len(other) >= 3:
        limit, how = _formula(1.5 * statistics.mean(kept_samples(other))), "other runner x1.5"
    else:
        return ceiling_s, "no norm: first build, ceilings"
    limit_int = int(math.ceil(limit / 60.0) * 60)
    if ceiling_s:
        limit_int = min(limit_int, ceiling_s)
    return limit_int, how


def ceiling_for(key: str) -> int:
    base = re.sub(r" #\d+$", "", key)
    return 60 * CEILINGS_MIN.get(base, JOB_CEILING_MIN)


def classify(step: str, log_text: str, conclusion: Optional[str]) -> str:
    """success | capacity | transient | failed"""
    if conclusion == "success":
        return "success"
    if CAPACITY.search(log_text or ""):
        return "capacity"
    if step == "Set up job" or TRANSIENT.search(log_text or ""):
        return "transient"
    return "failed"


def head_tail(lines: Sequence[str], n: int = HEAD_TAIL) -> List[str]:
    cleaned = [ANSI.sub("", line) for line in lines]
    if len(cleaned) <= 2 * n:
        return cleaned
    return cleaned[:n] + [f"… {len(cleaned) - 2 * n} lines left out …"] + cleaned[-n:]


def parse_ts(s: Optional[str]) -> Optional[datetime]:
    """Parse ISO-8601 timestamps safely on Python 3.9 (handles Z/z and 1-9 fractional digits)."""
    if not s or not isinstance(s, str):
        return None
    text = s.strip()
    if not text:
        return None
    if text[-1] in ("Z", "z"):
        text = text[:-1] + "+00:00"
    text = FRAC_SEC_RE.sub(lambda m: "." + (m.group(1)[:6].ljust(6, "0")), text, count=1)
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def version_tag_from_control_text(text: str) -> str:
    """Extract 'Lead <ver>' from Debian control file contents, or '' if absent."""
    for line in (text or "").splitlines():
        m = re.match(r"^Version:\s*(\S+)", line.strip())
        if m:
            return f"Lead {m.group(1)}"
    return ""


def parse_backend(value: Optional[str]) -> str:
    backend = (value or "auto").strip().lower()
    if backend not in ("auto", "gh", "codemagic"):
        raise ValueError(f"Invalid CI_BACKEND={value!r}: expected auto, gh, or codemagic")
    return backend


def matches_published_line(line: str, app: str, sha: str = "", full_log: str = "") -> bool:
    if not re.search(rf"\bPUBLISHED app={re.escape(app)}(?:\s|$)", line):
        return False
    if not sha:
        return True
    prefix = sha[:7]
    if re.search(rf"\bsha={re.escape(prefix)}\w*", line):
        return True
    if re.search(rf"(?:^|[^0-9a-fA-F]){re.escape(prefix)}(?:$|[^0-9a-fA-F])", line):
        return True
    if full_log and re.search(rf"\bINPUT_SHORT_SHA:\s*{re.escape(prefix)}[0-9a-fA-F]*\b", full_log):
        return True
    return False


# ---------- local config & shared codemagic module loading ----------

def _git_main_repo_dir() -> Optional[str]:
    try:
        common = sh(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], quiet=True).strip()
    except RuntimeError:
        return None
    if not common:
        return None
    real = os.path.realpath(common)
    return os.path.dirname(real) if os.path.basename(real) == ".git" else real


def resolve_codemagic_app_id(env: Optional[Dict[str, str]] = None) -> str:
    """Resolve Codemagic app_id from CODEMAGIC_APP_ID env or local non-git .agents/rules/ci.json."""
    source = os.environ if env is None else env
    from_env = (source.get("CODEMAGIC_APP_ID") or "").strip()
    if from_env:
        return from_env

    candidates: List[str] = []
    main_repo = _git_main_repo_dir()
    if main_repo:
        candidates.append(os.path.join(main_repo, ".agents", "rules", "ci.json"))
    try:
        candidates.append(os.path.join(os.path.realpath(os.getcwd()), ".agents", "rules", "ci.json"))
    except OSError:
        pass

    for path in candidates:
        data = load_json(path, None)
        if isinstance(data, dict):
            app_id = (data.get("codemagic_app_id") or "").strip()
            if app_id:
                return app_id
    raise RuntimeError(
        "Codemagic app_id not configured. Set CODEMAGIC_APP_ID or create local .agents/rules/ci.json "
        'with {"codemagic_app_id": "<app_id>"}.'
    )


def _codemagic_candidate_paths() -> List[str]:
    candidates: List[str] = []
    explicit = (os.environ.get("CODEMAGIC_HELPER") or "").strip()
    if explicit:
        candidates.append(explicit if explicit.endswith(".py") else os.path.join(explicit, "codemagic.py"))

    scripts_env = (os.environ.get("IOS_CI_BUILD_SCRIPTS") or "").strip()
    if scripts_env:
        candidates.append(os.path.join(scripts_env, "codemagic.py"))

    roots: List[str] = []
    main_repo = _git_main_repo_dir()
    if main_repo:
        roots.append(main_repo)
    roots.append(os.path.realpath(os.getcwd()))

    for start in roots:
        cur = start
        for _ in range(6):
            candidates.append(os.path.join(cur, ".agents", "skills", "ios-ci-build", "scripts", "codemagic.py"))
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent

    home = os.path.expanduser("~")
    candidates.append(os.path.join(home, ".gemini", "config", "skills", "ios-ci-build", "scripts", "codemagic.py"))
    candidates.append(os.path.join(home, ".agents", "skills", "ios-ci-build", "scripts", "codemagic.py"))
    return candidates


def load_codemagic():
    """Dynamically load shared ios-ci-build/scripts/codemagic.py."""
    for path in _codemagic_candidate_paths():
        if path and os.path.isfile(path):
            spec = importlib.util.spec_from_file_location("ios_ci_build_codemagic", path)
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                return mod
    try:
        import codemagic as mod  # type: ignore
        return mod
    except ImportError as exc:
        raise RuntimeError(
            "Shared codemagic.py helper not found. Set CODEMAGIC_HELPER or install "
            ".agents/skills/ios-ci-build/scripts/codemagic.py."
        ) from exc


# ---------- GitHub and git ----------

def resolve_gh_bin() -> str:
    if shutil.which("gh-bot"):
        return "gh-bot"
    if os.environ.get("ALLOW_PERSONAL_GH") == "1":
        return "gh"
    raise RuntimeError(
        "gh-bot not found on PATH (required by github-app.md). "
        "Install gh-bot or explicitly set ALLOW_PERSONAL_GH=1."
    )


def resolve_git_net_bin() -> str:
    if shutil.which("git-bot"):
        return "git-bot"
    if os.environ.get("ALLOW_PERSONAL_GH") == "1":
        return "git"
    raise RuntimeError(
        "git-bot not found on PATH (required by github-app.md). "
        "Install git-bot or explicitly set ALLOW_PERSONAL_GH=1."
    )


def sh(args: Sequence[str], check: bool = True, quiet: bool = False) -> str:
    p = subprocess.run(list(args), capture_output=True, text=True)
    if check and p.returncode != 0:
        if not quiet:
            sys.stderr.write(p.stderr)
        raise RuntimeError(f"{' '.join(args[:4])}… failed ({p.returncode})")
    return p.stdout


def gh_json(args: Sequence[str], check: bool = True) -> Any:
    out = sh([resolve_gh_bin()] + list(args), check=check)
    return json.loads(out) if out.strip() else None


def say(msg: str) -> None:
    print(f"[{datetime.now(timezone.utc).strftime('%H:%M:%S')}] {msg}", flush=True)


def run_jobs(repo: str, run_id: str) -> List[Dict[str, Any]]:
    d = gh_json(["api", f"repos/{repo}/actions/runs/{run_id}/jobs"])
    return (d or {}).get("jobs") or []


def run_info(repo: str, run_id: str) -> Optional[Dict[str, Any]]:
    return gh_json(["api", f"repos/{repo}/actions/runs/{run_id}"])


def run_has_artifact(repo: str, run_id: str, name: str) -> bool:
    d = gh_json(["api", f"repos/{repo}/actions/runs/{run_id}/artifacts"], check=False) or {}
    return any(isinstance(a, dict) and a.get("name") == name for a in (d.get("artifacts") or []))


def cancel_gh(repo: str, run_id: str, wait: bool = True) -> None:
    sh([resolve_gh_bin(), "run", "cancel", str(run_id), "-R", repo], check=False)
    if not wait:
        return
    for _ in range(60):
        if (run_info(repo, run_id) or {}).get("status") == "completed":
            return
        time.sleep(5)


def state_dir() -> str:
    d = os.path.join(sh(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"]).strip(), "lead-ci")
    os.makedirs(d, exist_ok=True)
    return d


def load_json(path: str, default: Any) -> Any:
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_json(path: str, data: Any) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1, ensure_ascii=False)
    os.replace(tmp, path)


def read_version_tag(branch: str) -> str:
    for rel in ("layout/DEBIAN/control", "control"):
        proc = subprocess.run(
            ["git", "show", f"origin/{branch}:{rel}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            tag = version_tag_from_control_text(proc.stdout)
            if tag:
                return tag
        if os.path.isfile(rel):
            try:
                with open(rel, encoding="utf-8") as f:
                    tag = version_tag_from_control_text(f.read())
                if tag:
                    return tag
            except OSError:
                pass
    return ""


def branch_has_file(branch: str, rel_path: str) -> bool:
    proc = subprocess.run(
        ["git", "cat-file", "-e", f"origin/{branch}:{rel_path}"],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


# ---------- GH step history and limits ----------

def history(sdir: str) -> List[Tuple[str, Dict[str, Any]]]:
    path = os.path.join(sdir, "history.json")
    cache = load_json(path, {})
    runs = gh_json(["run", "list", "-R", REPO, "-w", WORKFLOW, "--status", "success", "-L", "25",
                    "--json", "databaseId"]) or []
    ids = [str(r["databaseId"]) for r in runs]
    per_runner: Dict[str, int] = {}
    for rid in ids:
        if rid not in cache:
            jobs = run_jobs(REPO, rid)
            if not jobs:
                continue
            job = jobs[0]
            labels = job.get("labels") or []
            steps = job.get("steps") or []
            keys = step_keys([s.get("name", "") for s in steps])
            rows = []
            for key, s in zip(keys, steps):
                a, b = parse_ts(s.get("started_at")), parse_ts(s.get("completed_at"))
                if s.get("conclusion") == "success" and a and b:
                    rows.append([key, (b - a).total_seconds()])
            cache[rid] = {"runner": labels[0] if labels else "?", "steps": rows}
        runner = cache[rid]["runner"]
        per_runner[runner] = per_runner.get(runner, 0) + 1
        if per_runner.get(ARM, 0) >= SAMPLES and per_runner.get(INTEL, 0) >= SAMPLES:
            break
    save_json(path, cache)
    return [(rid, cache[rid]) for rid in ids if rid in cache]


def samples_by_step(hist: Sequence[Tuple[str, Dict[str, Any]]], runner: str) -> Dict[str, List[float]]:
    out: Dict[str, List[float]] = {}
    for _, rec in hist:
        if rec["runner"] != runner:
            continue
        for key, secs in rec["steps"]:
            lst = out.setdefault(key, [])
            if len(lst) < SAMPLES:
                lst.append(secs)
    return out


def limits_for(hist: Sequence[Tuple[str, Dict[str, Any]]], runner: str) -> Dict[str, Tuple[int, str]]:
    other = INTEL if runner == ARM else ARM
    this_s, other_s = samples_by_step(hist, runner), samples_by_step(hist, other)
    keys = list(dict.fromkeys(list(this_s) + list(other_s) + list(CEILINGS_MIN)))
    return {k: step_limit(this_s.get(k, []), other_s.get(k, []), ceiling_for(k)) for k in keys}


def print_limits(limits: Dict[str, Tuple[int, str]], runner: str) -> None:
    shown = [k for k in limits if re.sub(r" #\d+$", "", k) in CEILINGS_MIN]
    parts = [f"{k} {limits[k][0] // 60} min" for k in shown]
    hows = sorted({limits[k][1] for k in shown})
    say(f"step limits on {runner}: " + "; ".join(parts) + f" ({', '.join(hows)})")


# ---------- GH logs & watch ----------

def step_log(run_id: str, job_id: Any, step_name: str) -> Tuple[List[str], bool]:
    out = sh(
        [resolve_gh_bin(), "run", "view", str(run_id), "-R", REPO, "--log", "--job", str(job_id)],
        check=False,
        quiet=True,
    )
    rows = [line.split("\t", 2) for line in out.splitlines()]
    mine = [r[2] for r in rows if len(r) == 3 and r[1] == step_name]
    whole = [r[2] if len(r) == 3 else "\t".join(r) for r in rows]
    strip = lambda ls: [re.sub(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ", "", line) for line in ls]
    return (strip(mine), True) if mine else (strip(whole), False)


def print_step(run_id: str, job_id: Any, step_name: str, why: str) -> str:
    lines, exact = step_log(run_id, job_id, step_name)
    say(
        f"{why}. Step \"{step_name}\"{'' if exact else ' (whole job log: the step has no lines of its own)'}, "
        f"first and last {HEAD_TAIL} lines:"
    )
    for line in head_tail(lines):
        print("    " + line)
    print(f"    (full log: gh-bot run view {run_id} -R {REPO} --log --job {job_id})", flush=True)
    return "\n".join(lines)


def find_new_run(before: set, since: datetime) -> str:
    for _ in range(45):
        runs = gh_json(["run", "list", "-R", REPO, "-w", WORKFLOW, "-L", "10",
                        "--json", "databaseId,createdAt,event"]) or []
        fresh = [
            r
            for r in runs
            if str(r["databaseId"]) not in before
            and r.get("event") == "workflow_dispatch"
            and (parse_ts(r.get("createdAt")) or since) >= since
        ]
        if fresh:
            return str(min(fresh, key=lambda r: r["createdAt"])["databaseId"])
        time.sleep(2)
    raise RuntimeError("the dispatched run did not appear")


def dispatch_gh(args: Dict[str, Any], runner: str) -> str:
    before = {
        str(r["databaseId"])
        for r in (gh_json(["run", "list", "-R", REPO, "-w", WORKFLOW, "-L", "10", "--json", "databaseId"]) or [])
    }
    since = datetime.now(timezone.utc).replace(microsecond=0)
    time.sleep(1)
    payload = {
        "ref": args["branch"],
        "inputs": {
            "runner": runner,
            "publish": "true" if args["publish"] else "false",
            "track": args["track"],
            "track_title": args["track_title"],
            "subtitle": args["subtitle"],
            "notes": args["notes"],
        },
    }
    proc = subprocess.run(
        [
            resolve_gh_bin(),
            "api",
            "--method",
            "POST",
            f"repos/{REPO}/actions/workflows/{WORKFLOW}/dispatches",
            "--input",
            "-",
        ],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        raise RuntimeError(f"gh api workflow dispatch failed ({proc.returncode})")
    rid = find_new_run(before, since)
    ACTIVE.update(backend="gh", repo=REPO, run=rid, cm=None, cm_token=None)
    return rid


def wait_for_runner(rid: str, runner: str, queue_limit: int) -> bool:
    t0 = time.time()
    while True:
        jobs = run_jobs(REPO, rid)
        if jobs and jobs[0].get("status") != "queued":
            return True
        info = run_info(REPO, rid) or {}
        if info.get("status") == "completed":
            return True
        if time.time() - t0 >= queue_limit:
            cancel_gh(REPO, rid)
            ACTIVE.update(run=None)
            say(f"no {runner} runner in {queue_limit} s: run {rid} cancelled")
            return False
        time.sleep(10)


def _fetch_job_annotations_text(job_id: Any, retry_empty: bool = False) -> str:
    for attempt in range(2 if retry_empty else 1):
        ann = gh_json(["api", f"repos/{REPO}/check-runs/{job_id}/annotations"], check=False) or []
        text = "\n".join(a.get("message", "") for a in ann if isinstance(a, dict)).strip()
        if text or attempt == 1:
            return text
        time.sleep(2)
    return ""


def watch_gh(rid: str, limits: Dict[str, Tuple[int, str]]) -> Tuple[str, str]:
    """success | capacity | transient | failed | overrun, plus log text."""
    while True:
        info = run_info(REPO, rid) or {}
        jobs = run_jobs(REPO, rid)
        job = jobs[0] if jobs else {}
        steps = job.get("steps") or []
        keys = step_keys([s.get("name", "") for s in steps])
        if info.get("status") == "completed":
            ACTIVE.update(run=None)
            if info.get("conclusion") == "success":
                return "success", ""
            failed = next(
                ((k, s) for k, s in zip(keys, steps) if s.get("conclusion") in ("failure", "cancelled", "timed_out")),
                None,
            )
            if not job or not steps:
                check_run_text = ""
                if job and job.get("id"):
                    check_run_text = _fetch_job_annotations_text(
                        job["id"], retry_empty=(info.get("conclusion") == "failure")
                    )
                if CAPACITY.search(check_run_text) or info.get("conclusion") in ("cancelled", "timed_out"):
                    say(f"run {rid} ended {info.get('conclusion')} before any step ran (GitHub runner capacity issue)")
                    return "capacity", check_run_text
                say(f"run {rid} ended {info.get('conclusion')} before any job started: gh-bot run view {rid} -R {REPO}")
                return "failed", check_run_text
            name = failed[1]["name"] if failed else "?"
            text = print_step(rid, job["id"], name, f"run {rid} ended {info.get('conclusion')}")
            return classify(name, text, info.get("conclusion")), text
        now = datetime.now(timezone.utc)
        for key, s in zip(keys, steps):
            if s.get("status") != "in_progress" or not s.get("started_at"):
                continue
            limit, how = limits.get(key) or (ceiling_for(key), "ceiling")
            started = parse_ts(s["started_at"])
            if not started:
                continue
            took = (now - started).total_seconds()
            if took > limit:
                say(f"step \"{s['name']}\" at {int(took)} s, over its {limit // 60} min limit ({how}): cancelling run {rid}")
                cancel_gh(REPO, rid)
                ACTIVE.update(run=None)
                text = print_step(rid, job["id"], s["name"], f"run {rid} cancelled")
                return "overrun", text
        time.sleep(30)


# ---------- GH publish watcher ----------

def publish_limit() -> Tuple[int, str]:
    runs = gh_json(["run", "list", "-R", FEATHER, "-w", "publish.yml", "--status", "success", "-L", "20",
                    "--json", "displayTitle,createdAt,updatedAt"]) or []
    own = [r for r in runs if r.get("displayTitle", "").startswith(f"publish {APP} ")]
    pool = own if len(own) >= 3 else runs
    secs = []
    for r in pool:
        a, b = parse_ts(r.get("createdAt")), parse_ts(r.get("updatedAt"))
        if a and b:
            secs.append((b - a).total_seconds())
    return step_limit(secs, [], PUBLISH_CEILING_MIN * 60)


def find_publish(sha: str, since: datetime) -> Optional[str]:
    checked = set()
    deadline = time.time() + 300
    while time.time() < deadline:
        runs = gh_json(["run", "list", "-R", FEATHER, "-w", "publish.yml", "-L", "10",
                        "--json", "databaseId,displayTitle,createdAt,status"]) or []
        for r in runs:
            created = parse_ts(r.get("createdAt"))
            if created is None or created < since:
                continue
            title = r.get("displayTitle", "")
            m = re.match(rf"^publish {re.escape(APP)} ([0-9a-fA-F]{{7,}})$", title)
            if m and sha.lower().startswith(m.group(1).lower()):
                return str(r["databaseId"])
            if not title.startswith("publish ") and r.get("status") == "completed" and r["databaseId"] not in checked:
                checked.add(r["databaseId"])
                log = sh(
                    [resolve_gh_bin(), "run", "view", str(r["databaseId"]), "-R", FEATHER, "--log"],
                    check=False,
                    quiet=True,
                )
                line = next(
                    (ln for ln in log.splitlines() if matches_published_line(ln, APP, sha, full_log=log)),
                    "",
                )
                if line:
                    return str(r["databaseId"])
        time.sleep(10)
    return None


def wait_publish_gh(build_id: str, sha: str) -> int:
    since = parse_ts((run_info(REPO, build_id) or {}).get("created_at")) or datetime.now(timezone.utc)
    limit, how = publish_limit()
    say(f"waiting for feather-repo publish.yml (limit {limit // 60} min, {how})")
    pid = find_publish(sha, since)
    if not pid:
        say("publish.yml run for this build did not appear in 5 min: check the build's Publish step log")
        return 1
    ACTIVE.update(backend="gh", repo=FEATHER, run=pid, cm=None, cm_token=None)
    t0 = None
    while True:
        info = run_info(FEATHER, pid) or {}
        if info.get("status") == "completed":
            ACTIVE.update(run=None)
            break
        started = parse_ts(info.get("run_started_at"))
        t0 = started or t0
        if t0 and (datetime.now(timezone.utc) - t0).total_seconds() > limit:
            say(f"publish run {pid} over its {limit // 60} min limit: cancelling")
            cancel_gh(FEATHER, pid)
            ACTIVE.update(run=None)
            info = run_info(FEATHER, pid) or {}
            break
        time.sleep(15)
    log = sh([resolve_gh_bin(), "run", "view", pid, "-R", FEATHER, "--log"], check=False, quiet=True)
    line = next((ln for ln in log.splitlines() if matches_published_line(ln, APP, sha, full_log=log)), "")
    if info.get("conclusion") != "success" or not line:
        lines = [re.sub(r"^[^\t]*\t[^\t]*\t\S+ ", "", ln) for ln in log.splitlines()]
        say(f"publish run {pid} ended {info.get('conclusion')}; first and last {HEAD_TAIL} lines:")
        for ln in head_tail(lines):
            print("    " + ln)
        return 1
    print(line[line.index("PUBLISHED app="):], flush=True)
    return 0


# ---------- Codemagic backend ----------

def run_codemagic_backend(args: Dict[str, Any], sha: str, version_tag: str) -> Tuple[int, Optional[str], str]:
    """Run Lead build on Codemagic mac_mini_m2 and publish via short-lived URL.

    Returns (exit_code, build_id, failure_reason).
    """
    if not branch_has_file(args["branch"], "codemagic.yaml"):
        say(
            f"origin/{args['branch']} has no codemagic.yaml: merge feat/swiftgram-13.2 or add codemagic.yaml "
            "before building on Codemagic"
        )
        return 2, None, "missing codemagic.yaml"

    app_id = resolve_codemagic_app_id()
    cm = load_codemagic()
    token = cm.get_api_token()
    bid = cm.trigger_build(app_id, CODEMAGIC_WORKFLOW_ID, args["branch"], token=token)
    ACTIVE.update(backend="codemagic", repo=None, run=bid, cm=cm, cm_token=token)
    say(f"Codemagic build {bid} ({CODEMAGIC_WORKFLOW_ID} on mac_mini_m2) triggered for {args['branch']} {sha[:7]}")

    try:
        build = cm.poll_build(
            bid,
            step_timeout_s=CODEMAGIC_STEP_TIMEOUT_S,
            total_timeout_s=CODEMAGIC_TOTAL_TIMEOUT_S,
            queue_limit_s=CODEMAGIC_QUEUE_LIMIT_S,
            token=token,
            cancel_on_signal=True,
            say_fn=say,
        )
    except cm.CodemagicSignalError:
        ACTIVE.update(run=None, cm=None, cm_token=None)
        return 143, bid, "signal"
    except cm.CodemagicBuildError as exc:
        ACTIVE.update(run=None, cm=None, cm_token=None)
        say(f"Codemagic build {bid} failed ({exc.status}): {exc}")
        return (4 if exc.status == "queue_timeout" else 1), bid, exc.status
    except cm.CodemagicError as exc:
        try:
            cm.cancel_build(bid, token=token)
        except Exception:
            pass
        ACTIVE.update(run=None, cm=None, cm_token=None)
        say(f"Codemagic build {bid} error: {exc}")
        return 1, bid, "error"
    finally:
        ACTIVE.update(run=None, cm=None, cm_token=None)

    say(f"Codemagic build {bid} finished on mac_mini_m2")
    if not args["publish"]:
        say("PUBLISH=false: built and checked on Codemagic, nothing published")
        return 0, bid, ""

    short_sha = ((build.get("commit") or {}).get("hash") or "")[:7] or sha[:7]
    art_name, signed_url = cm.create_artifact_public_url(
        build.get("artefacts") or [],
        lambda n: n == CODEMAGIC_ARTIFACT_NAME,
        ttl_seconds=CODEMAGIC_ARTIFACT_TTL_S,
        token=token,
    )
    say(f"created {CODEMAGIC_ARTIFACT_TTL_S}s Feather download link for {art_name}")
    try:
        cm.publish_to_feather(
            resolve_gh_bin(),
            signed_url,
            app=APP,
            short_sha=short_sha,
            branch=args["branch"],
            track=args["track"],
            track_title=args["track_title"],
            subtitle=args["subtitle"],
            notes=args["notes"],
            version_tag=version_tag,
            source_repo=REPO,
            wait=True,
            say_fn=say,
            on_run_selected=lambda rid: ACTIVE.update(backend="gh", repo=FEATHER, run=rid, cm=None, cm_token=None),
        )
    finally:
        ACTIVE.update(run=None)
    return 0, bid, ""


# ---------- main ----------

def on_signal(signum: int, _frame: Any) -> None:
    rid = ACTIVE.get("run")
    backend = ACTIVE.get("backend")
    if rid:
        say(f"stopped by signal {signum}: cancelling {backend} run {rid}")
        if backend == "codemagic":
            cm = ACTIVE.get("cm")
            if cm is not None:
                try:
                    cm.cancel_build(rid, token=ACTIVE.get("cm_token"))
                except Exception:
                    pass
        elif ACTIVE.get("repo"):
            try:
                cancel_gh(ACTIVE["repo"], rid, wait=False)
            except Exception:
                pass
    sys.exit(143)


def preflight(branch: str) -> str:
    sh([resolve_git_net_bin(), "fetch", "-q", "--prune", "origin"])
    refs = sh(["git", "for-each-ref", "--format=%(refname:short) %(committerdate:short)", "refs/remotes/origin"])
    remote = dict(line.split(" ", 1) for line in refs.splitlines() if " " in line)
    if f"origin/{branch}" not in remote:
        say(f"origin/{branch} does not exist: push it first")
        sys.exit(2)
    return sh(["git", "rev-parse", f"origin/{branch}"]).strip()


def main(argv: Sequence[str]) -> int:
    if not (1 <= len(argv) <= 3) or not argv[0].strip():
        print(__doc__.split("Environment:")[0].strip(), file=sys.stderr)
        return 2
    branch = argv[0].strip()
    subtitle = (argv[1] if len(argv) >= 2 else os.environ.get("SUBTITLE", "")).strip()
    notes = (argv[2] if len(argv) >= 3 else os.environ.get("NOTES", "")).strip()

    try:
        backend = parse_backend(os.environ.get("CI_BACKEND", "auto"))
    except ValueError as exc:
        say(str(exc))
        return 2

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, on_signal)

    os.chdir(sh(["git", "rev-parse", "--show-toplevel"]).strip())
    publish = os.environ.get("PUBLISH", "true").lower() not in ("false", "0", "no")
    queue_limit = int(os.environ.get("QUEUE_LIMIT", "120"))
    track = os.environ.get("TRACK", "").strip()
    track_title = os.environ.get("TRACK_TITLE", "").strip()

    sha = preflight(branch)
    version_tag = read_version_tag(branch)
    say(
        f"building Lead {branch} {sha[:7]} ({version_tag or 'no version tag'}); "
        f"backend: {backend}; track: {track or 'auto'}; publish: {'yes' if publish else 'no'}"
    )
    if notes:
        print("notes:\n" + "\n".join("    " + ln for ln in notes.splitlines()), flush=True)

    sdir = state_dir()
    fails_path = os.path.join(sdir, "failures.json")
    fails = load_json(fails_path, [])
    retry_reason = os.environ.get("RETRY_AFTER_FIX", "").strip()
    earlier = [f for f in fails if f.get("sha") == sha]
    if earlier and not retry_reason:
        f = earlier[-1]
        say(
            f"refused: run {f.get('run')} already failed on commit {sha[:7]} ({f.get('why')}). "
            "Fix the branch first, or set RETRY_AFTER_FIX=\"<what changed outside git>\"."
        )
        return 3

    if os.environ.get("DRY_RUN"):
        if backend in ("auto", "gh"):
            hist = history(sdir)
            for runner in (ARM, INTEL):
                print_limits(limits_for(hist, runner), runner)
        has_cm = branch_has_file(branch, "codemagic.yaml")
        try:
            app_id_ok = bool(resolve_codemagic_app_id())
        except RuntimeError:
            app_id_ok = False
        token_ok = False
        try:
            cm_mod = load_codemagic()
            token_ok = bool(cm_mod.get_api_token())
        except Exception:
            token_ok = False
        say(
            f"Codemagic readiness: codemagic.yaml on origin/{branch} = {'yes' if has_cm else 'NO'}; "
            f"app_id = {'yes' if app_id_ok else 'NO'}; token = {'yes' if token_ok else 'NO'}; "
            f"workflow = {CODEMAGIC_WORKFLOW_ID}"
        )
        if backend == "codemagic" and (not has_cm or not app_id_ok):
            return 2
        say("dry run: nothing dispatched")
        return 0

    args = {
        "branch": branch,
        "publish": publish,
        "track": track,
        "track_title": track_title,
        "subtitle": subtitle,
        "notes": notes,
    }

    if backend == "codemagic":
        rc, bid, reason = run_codemagic_backend(args, sha, version_tag)
        if rc == 1 and reason not in ("queue_timeout",):
            fails.append(
                {
                    "sha": sha,
                    "backend": "codemagic",
                    "run": bid,
                    "why": reason,
                    "retry_after_fix": retry_reason,
                    "at": datetime.now(timezone.utc).isoformat(),
                }
            )
            save_json(fails_path, fails)
        return rc

    hist = history(sdir)
    queue_or_cap_skipped = set()
    retried = False
    runner = ARM
    rid = ""

    while True:
        limits = limits_for(hist, runner)
        print_limits(limits, runner)
        rid = dispatch_gh(args, runner)
        say(f"run {rid} on {runner}: https://github.com/{REPO}/actions/runs/{rid}")
        other = INTEL if runner == ARM else ARM
        if not wait_for_runner(rid, runner, queue_limit):
            queue_or_cap_skipped.add(runner)
            if other in queue_or_cap_skipped:
                if backend == "auto":
                    say("GitHub Actions macOS pools timed out on both ARM and Intel: falling back to Codemagic mac_mini_m2")
                    rc, bid, reason = run_codemagic_backend(args, sha, version_tag)
                    if rc == 1 and reason not in ("queue_timeout",):
                        fails.append(
                            {
                                "sha": sha,
                                "backend": "codemagic",
                                "run": bid,
                                "why": reason,
                                "retry_after_fix": retry_reason,
                                "at": datetime.now(timezone.utc).isoformat(),
                            }
                        )
                        save_json(fails_path, fails)
                    return rc
                say("no GitHub Actions runner of either kind picked the job up; try again later or set CI_BACKEND=codemagic")
                return 4
            runner = other
            continue

        result, _ = watch_gh(rid, limits)
        if result == "success":
            break
        if result == "capacity":
            queue_or_cap_skipped.add(runner)
            if other not in queue_or_cap_skipped:
                say(f"GitHub Actions runner capacity failure on {runner}: trying {other}")
                runner = other
                continue
            if backend == "auto":
                say("GitHub Actions runner capacity failure on both ARM and Intel: falling back to Codemagic mac_mini_m2")
                rc, bid, reason = run_codemagic_backend(args, sha, version_tag)
                if rc == 1 and reason not in ("queue_timeout",):
                    fails.append(
                        {
                            "sha": sha,
                            "backend": "codemagic",
                            "run": bid,
                            "why": reason,
                            "retry_after_fix": retry_reason,
                            "at": datetime.now(timezone.utc).isoformat(),
                        }
                    )
                    save_json(fails_path, fails)
                return rc
            say("GitHub Actions runner capacity failure on both pools; try again later or set CI_BACKEND=codemagic")
            return 4
        if result == "transient" and not retried:
            retried = True
            say(f"run {rid}: transient error, one automatic retry on {runner}")
            continue

        fails.append(
            {
                "sha": sha,
                "backend": "gh",
                "run": rid,
                "why": result,
                "retry_after_fix": retry_reason,
                "at": datetime.now(timezone.utc).isoformat(),
            }
        )
        save_json(fails_path, fails)
        say(f"run {rid} {result}: read the lines above; fix the cause before building again")
        return 1

    say(f"run {rid} built on {runner}")
    if not publish:
        if not run_has_artifact(REPO, rid, "lead-ipa"):
            say(f"run {rid} finished without uploading 'lead-ipa' artifact (check DECRYPTED_IPA_URL secret)")
            return 1
        say("PUBLISH=false: built and checked (lead-ipa artifact verified), nothing published")
        return 0
    return wait_publish_gh(rid, sha)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except RuntimeError as exc:
        say(f"error: {exc}")
        sys.exit(1)
