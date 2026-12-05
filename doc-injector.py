#!/usr/bin/env python3
# @DESCRIPTION: Analyzes ~/scripts and automatically injects an AI-generated capabilities header block using Groq
# @FREQUENCY: On Demand
# @USES_ENV: GROQ_API_KEY, GROQ_MODEL
# @CAPABILITIES:
# • Automatically generates and injects evidence-verified capabilities headers into scripts using Groq AI.
# • Tracks documentation drift through Git history and code fingerprints, proposing only diff-justified edits, additions, or removals.
# • Rejects unsupported claims using literal code-evidence matching and an independent second-pass AI review.
# • Protects existing documentation by requiring at least two verified bullets before applying header changes.
# • Supports dry-run previews, non-interactive checks, and prompt printing for external or manual workflows.
# • Flags oversized diffs and truncated code instead of guessing or writing incomplete documentation.
# • Skips model calls when code is unchanged or only comments and blank lines shift.
# • Backs off on rate limits with a maximum wait cap and falls back to preferred models.
# ==============================================================================
# USAGE
#   doc-injector.py [flags] [script|dir ...]    (no path = scan the whole scripts folder)
#
# Modes (picked per script)
#   has a @CAPABILITIES header   update: diffs the script against the commit that last touched the header and
#                                asks the model only what that diff made wrong. No code change = no model call.
#   no header                    first draft: the model reads the script and writes one.
#
# Flags
#   -h, --help         show this help
#   --auto             unattended (cron): no prompts. Only edits scripts that are clean in git and commits just
#                      the header. Skips dirty files, reports missing headers (never drafts). Exit 1 only when
#                      a human is needed. Can't be combined with --force.
#   --check            no model, no API key: list stale/missing/unverified headers. Exit 1 if stale or missing.
#   --strict           with --check: also exit 1 for unverified or unreadable headers
#   --dry-run          show proposed changes, write nothing
#   --yes              apply update-mode changes without asking
#   --force            regenerate the whole header from scratch
#   --partial          allow a first draft when the model only saw part of a big script
#   --no-review        skip the second-pass reviewer (one model call less per script)
#   --print-prompt F   print the full prompt for script F, to paste into a bigger model (revises the
#                      existing header's bullets instead of rewriting them, when there is one)
#
# Examples
#   doc-injector.py --check              what is stale right now?
#   doc-injector.py backup.sh            interactive update of one script
#   doc-injector.py --auto               the nightly cron entry
#
# State: ~/.cache/doc-injector.json remembers, per script, the commit and code fingerprint at which the
#   header was last verified, so "still accurate" isn't re-asked every run.
# ==============================================================================

import atexit
import difflib
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path

import requests

SCRIPT_DIR = Path(__file__).resolve().parent
ENV_PATH = SCRIPT_DIR / ".env"

# Exclusions
IGNORE_DIRS = {".git", "venv", "node_modules", "_archive"}
IGNORE_FILES: set[str] = set()  # doc-injector documents itself too

PREFERRED_MODELS = [
    "openai/gpt-oss-120b",
    "openai/gpt-oss-20b",
    "qwen/qwen3.8-27b",
    "allam-2-7b"
]
PROMPT_CHAR_LIMIT = 12000
MIN_VERIFIED_BULLETS = 2
DIFF_CHAR_LIMIT = 9000  # update mode refuses bigger diffs instead of guessing
UNCOMMITTED = "UNCOMMITTED"
REASONING_EFFORT = "medium"  # gpt-oss models only: low | medium | high
TEMPERATURE = 0.2  # 0 can send gpt-oss reasoning into loops that burn the whole token budget
EXCLUDE_PATTERNS = ["whisper", "guard", "orpheus", "vision"]
MAX_WAIT_SECONDS = 90  # a rate-limit wait longer than this ends the run instead of sleeping through it
_quota_exhausted = False  # set by groq_chat when Groq asks for a longer wait than MAX_WAIT_SECONDS
KNOWN_FLAGS = {"-h", "--help", "--auto", "--check", "--strict", "--dry-run", "--yes", "--force",
                "--partial", "--no-review", "--print-prompt"}
PROBLEMS: list[str] = []  # things that need a human; drives the exit code in --auto
STATE_PATH = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "doc-injector.json"

def load_dotenv(path):
    if not path.is_file(): return
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line: continue
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"\''))

load_dotenv(ENV_PATH)
GROQ_KEY = os.environ.get("GROQ_API_KEY")

def discover_best_model(token: str) -> str:
    override = os.environ.get("GROQ_MODEL", "").strip()
    if override: return override
    reason = "unknown error"
    try:
        r = requests.get("https://api.groq.com/openai/v1/models", headers={"Authorization": f"Bearer {token}"}, timeout=10)
        if r.status_code == 200:
            available = [m["id"] for m in r.json().get("data", [])]
            for pref in PREFERRED_MODELS:
                if pref in available: return pref
            chat_models = [m for m in available if not any(p in m.lower() for p in EXCLUDE_PATTERNS)]
            if chat_models: return chat_models[0]
            reason = "no usable chat model in the list"
        else:
            reason = f"model list returned HTTP {r.status_code}"
    except Exception as e:
        reason = f"model list request failed ({type(e).__name__})"
    # Fall back to the best model rather than the smallest: small reasoning models run out of tokens on this task.
    print(f"⚠ Could not discover models ({reason}); falling back to {PREFERRED_MODELS[0]}", file=sys.stderr)
    return PREFERRED_MODELS[0]

def print_help():
    """Print the USAGE section of this file's own header, so --help can never drift from the docs."""
    lines = Path(__file__).read_text(encoding="utf-8").splitlines()
    try:
        s = next(i for i, ln in enumerate(lines) if ln.strip() == "# USAGE")
        e = next(i for i in range(s + 1, len(lines)) if lines[i].startswith("# ====="))
    except StopIteration:
        print("Usage: doc-injector.py [flags] [script ...]   (see the comment block at the top of the file)")
        return
    desc = next((ln.split(":", 1)[1].strip() for ln in lines[:10] if ln.startswith("# @DESCRIPTION:")), "")
    if desc:
        print(desc + "\n")
    for ln in lines[s:e]:
        print(ln[2:] if ln.startswith("# ") else ln[1:])

def display_name(p: Path) -> str:
    try:
        return str(p.relative_to(SCRIPT_DIR))
    except ValueError:
        return str(p)

def strip_capabilities(content: str) -> str:
    lines = content.splitlines(keepends=True)
    block = find_block(lines)
    if block:
        del lines[block[0]:block[1]]
    return "".join(lines)

def code_only(content: str) -> str:
    """Drop every full-line comment (keeps the shebang). Comments describe intent,
    which is exactly what drifts; the model should describe what the code does."""
    kept = []
    for i, line in enumerate(content.splitlines()):
        if line.lstrip().startswith("#") and not (i == 0 and line.startswith("#!")):
            continue
        kept.append(line)
    return "\n".join(kept)

def leading_comment_block(content: str) -> str:
    """The documentation block at the top of a script: the shebang plus consecutive comment/blank lines
    up to the first real line of code. Inline comments are what drifts; this block is the author's overview."""
    out = []
    for line in content.splitlines():
        if line.strip() == "" or line.lstrip().startswith("#"):
            out.append(line)
        else:
            break
    return "\n".join(out)

def _norm(s: str) -> str:
    return re.sub(r"\s+", " ", s).strip()

def _squash(s: str) -> str:
    """Ignore whitespace, semicolons, quote characters and backslashes so a model joining lines with ';' doesn't cause false drops."""
    return re.sub(r"[\s;'\"`\\]+", "", s)

def evidence_ok(evidence, code_squashed: str) -> bool:
    """Evidence is one snippet or a list of them; '...' skips text. Every part must appear in the code."""
    snippets = evidence if isinstance(evidence, list) else [evidence]
    parts = []
    for sn in snippets:
        parts += [_squash(x) for x in re.split(r"\.\.\.|…", str(sn))]
    parts = [x for x in parts if len(x) >= 5]
    return bool(parts) and all(x in code_squashed for x in parts)

def verify_bullets(items, code_squashed: str):
    """Keep only claims whose quoted evidence literally appears in the code (comments excluded)."""
    good, dropped = [], []
    for it in items:
        if not isinstance(it, dict):
            continue
        claim = str(it.get("claim", "")).strip()
        if not claim:
            continue
        if evidence_ok(it.get("evidence", ""), code_squashed):
            good.append(claim)
        else:
            dropped.append((claim, it.get("evidence", "")))
    return good, dropped

def retry_wait(r) -> float | None:
    """Seconds Groq wants us to wait: the Retry-After header first, else the 'try again in 7m12.5s' text. None if unknown."""
    h = r.headers.get("retry-after")
    if h:
        try:
            return float(h)
        except ValueError:
            pass
    m = re.search(r"try again in\s+([0-9hms.]+)", r.text)
    if not m:
        return None
    units = {"h": 3600.0, "m": 60.0, "s": 1.0, "ms": 0.001}
    parts = re.findall(r"(\d+(?:\.\d+)?)(ms|h|m|s)", m.group(1))
    return sum(float(v) * units[u] for v, u in parts) if parts else None

def groq_chat(prompt: str, model_id: str, label: str, effort: str | None = None, max_retries: int = 6):
    """One chat call with 429-aware retries. Returns (reply_text, finish_reason); (None, None) on failure."""
    global _quota_exhausted
    url = "https://api.groq.com/openai/v1/chat/completions"
    payload = {"model": model_id, "messages": [{"role": "user", "content": prompt}], "temperature": TEMPERATURE}
    if "gpt-oss" in model_id:
        payload["reasoning_effort"] = effort or REASONING_EFFORT
    headers = {"Authorization": f"Bearer {GROQ_KEY}", "Content-Type": "application/json"}

    for attempt in range(1, max_retries + 1):
        try:
            r = requests.post(url, headers=headers, json=payload, timeout=90)

            if r.status_code == 429:
                wait_time = retry_wait(r)
                if wait_time is None:
                    wait_time = 15.0 * (2 ** (attempt - 1))  # no hint from the server: 15s, 30s, 60s...
                else:
                    wait_time += 2.0
                if wait_time > MAX_WAIT_SECONDS:
                    # Daily/hourly quota, not a per-minute blip: sleeping through it would just hang the run.
                    _quota_exhausted = True
                    print(f"    ⛔ Rate limit: Groq asks for a {wait_time / 60:.1f} min wait. Stopping instead of sleeping.", file=sys.stderr)
                    return None, None

                print(f"    ⏳ Rate limit reached. Waiting {wait_time:.1f}s before retry (attempt {attempt}/{max_retries})...")
                time.sleep(wait_time)
                continue

            if r.status_code != 200:
                print(f"    ⚠ Groq API Error ({r.status_code}) on {label}: {r.text}", file=sys.stderr)
                return None, None

            choice = r.json()["choices"][0]
            raw = (choice["message"].get("content") or "").strip()
            raw = re.sub(r'^```(?:json)?\s*', '', raw)
            return re.sub(r'\s*```$', '', raw), choice.get("finish_reason")

        except Exception as e:
            if attempt == max_retries:
                print(f"    ⚠ Request failed on {label}: {e}", file=sys.stderr)
                return None, None
            time.sleep(5)
    return None, None

def parse_json_list(raw: str):
    """Tolerant JSON-array parser: finds the outermost [...], allows raw control chars, repairs invalid backslash escapes."""
    start, end = raw.find("["), raw.rfind("]")
    if start == -1 or end <= start:
        return None
    chunk = raw[start:end + 1]
    repaired = re.sub(r'\\(?!["\\/bfnrtu])', r'\\\\', chunk)
    for text in (chunk, repaired):
        try:
            return [i for i in json.loads(text, strict=False) if isinstance(i, dict)]
        except Exception:
            continue
    return None

def groq_json_list(prompt: str, model_id: str, label: str, none_on_fail: bool = False):
    """Chat call that must return a JSON array of objects. A retry with an identical request would repeat itself,
    so the second attempt lowers reasoning effort to low and tells the model its last reply was unusable.
    Returns [] on failure, or None when none_on_fail is set (so an empty valid answer can be told apart)."""
    fail = None if none_on_fail else []
    attempts = [
        (REASONING_EFFORT, prompt),
        ("low", prompt + "\n\nIMPORTANT: your previous reply was empty or not valid JSON. Think briefly, then reply with ONLY the raw JSON array."),
    ]
    for effort, pr in attempts:
        raw, finish = groq_chat(pr, model_id, label, effort=effort)
        if raw is None:
            return fail
        parsed = parse_json_list(raw)
        if parsed is not None:
            return parsed
        print(f"    ⚠ Unparseable reply on {label} (finish_reason={finish}, effort={effort}); "
              f"starts {raw[:150]!r} ... ends {raw[-100:]!r}", file=sys.stderr)
    return fail

def build_generation_prompt(file_name: str, code: str, limit: int | None, paste: bool = False,
                            existing: list[str] | None = None) -> str:
    """limit=None sends everything (used by --print-prompt). paste=True asks for ready-to-paste header bullets;
    with existing bullets it asks for a revision of them instead of a rewrite."""
    truncated = limit is not None and len(code) > limit
    shown = code if limit is None else code[:limit]
    rules = (
        f"You are a DevOps engineer writing a 'Features & Safeguards' list for an infrastructure dashboard. Analyze this script ('{file_name}').\n"
        "Extract between 2 to 8 bullet points highlighting its practical utility, unique features, and operational safeguards.\n"
        "STRICT RULES:\n"
        "1. Describe ONLY behavior the code below actually performs. Never infer from names or intent. If unsure, omit it.\n"
        "2. Inline comments have been removed on purpose. Any comment block at the very top is the author's overview and may be outdated: when it conflicts with the code, trust the code.\n"
        "3. Scale the number of bullets to the script's complexity: 2 for simple scripts, NEVER more than 8. Every bullet must describe a distinct capability; merge bullets that overlap.\n"
        "4. Focus on WHAT it achieves and WHY it's useful. Do NOT state obvious mechanics ('Uses Python'), and skip argument validation, "
        "usage errors, path setup and bullets that merely list which commands are called (stat, grep, sort); describe outcomes and safeguards, "
        "not steps, unless that IS the script's purpose. Never write bullets about shell options (set -e, pipefail), umask, shebangs or imports.\n"
        "5. Do NOT mention environment variables (handled elsewhere).\n"
        "6. Each bullet must be an active, precise statement under 20 words.\n"
    )
    if paste:
        rules += "7. Return ONLY the bullets, one per line, each starting exactly with '#   • ' (a comment marker, three spaces, a bullet). No numbering, no commentary, no markdown.\n"
    else:
        rules += (
            "7. Every claim needs an 'evidence' field: a JSON list of 1-3 short snippets (each under 100 chars) copied EXACTLY from the code, "
            "covering the key lines behind the claim. You may write '...' inside a snippet to skip text, and you should OMIT double quotes and backslashes from snippets "
            "(they are ignored when matching and they break JSON). A claim can describe the overall "
            "behavior these lines produce together. If no exact snippets support the claim, drop it.\n"
            "8. Return ONLY a raw JSON array like [{\"claim\": \"...\", \"evidence\": [\"...\", \"...\"]}]. No markdown backticks.\n"
        )
        if truncated:
            rules += "9. The code was truncated. For the part you cannot see you may rely on the top comment block, quoting it as evidence, but never invent anything it does not say.\n"
    if paste and existing:
        numbered = "\n".join(f"{i}. {b}" for i, b in enumerate(existing, 1))
        rules += (
            "\nEXISTING HEADER: this script already has the bullets below. REVISE them, do not rewrite them. Keep each bullet word for word "
            "unless the code contradicts it, newer code makes it untrue (for example it says 'always' but a flag now bypasses it), or it overlaps another bullet "
            "(then fix or merge it). Remove one only if the code no longer does what it says.\n"
            "Cover every clearly notable capability the bullets miss, such as a new mode, flag or safeguard. Do not skip one because the list is full: "
            "merge overlapping or minor bullets to make room, keeping the most important behavior of each. Never add a bullet for minor mechanics.\n"
            "Return the full final list, at most 8 bullets.\n"
            f"{numbered}\n"
        )
    return rules + f"\nCODE:\n{shown}"

def query_groq_capabilities(file_name: str, code: str, model_id: str) -> list[dict]:
    return groq_json_list(build_generation_prompt(file_name, code, PROMPT_CHAR_LIMIT), model_id, file_name)

def review_claims(file_name: str, code: str, claims: list[str], model_id: str) -> list[tuple[str, str]] | None:
    """Second pass: a strict reviewer re-checks each claim against the code. Returns [(claim, reason)] to reject,
    or None when the reviewer itself failed (that must never count as 'nothing rejected')."""
    numbered = "\n".join(f"{i}. {c}" for i, c in enumerate(claims, 1))
    prompt = (
        f"You are a strict code reviewer checking documentation for the script '{file_name}'. Below are the script (comments removed) "
        "and numbered claims about it.\n"
        "For EACH claim, trace the actual control flow (what `continue`, `||`, `&&`, `set -e`, `if` branches really do) and decide whether "
        "the code does exactly what the claim says. Mark a claim unsupported if it is wrong, reversed, exaggerated, or only loosely related.\n"
        "Return ONLY a raw JSON array like [{\"n\": 1, \"supported\": true, \"reason\": \"under 15 words\"}], one entry per claim. "
        "No markdown backticks.\n\n"
        f"CLAIMS:\n{numbered}\n\nCODE:\n{code[:PROMPT_CHAR_LIMIT]}"
    )
    verdicts = groq_json_list(prompt, model_id, f"{file_name} (review)", none_on_fail=True)
    if verdicts is None:
        return None
    rejected = []
    for v in verdicts:
        try:
            n = int(v.get("n"))
        except (TypeError, ValueError):
            continue
        if v.get("supported") is False and 1 <= n <= len(claims):
            rejected.append((claims[n - 1], str(v.get("reason", "")).strip()))
    return rejected

def find_block(lines):
    """(start, end) line indexes of the @CAPABILITIES block within the first 40 lines, or None."""
    for i, line in enumerate(lines[:40]):
        if line.startswith("# @CAPABILITIES:"):
            j = i + 1
            while j < len(lines) and lines[j].startswith("#   "):
                j += 1
            return i, j
    return None

def parse_bullets(lines, start, end) -> list[str]:
    out = []
    for line in lines[start + 1:end]:
        m = re.match(r"#\s+•\s+(.*\S)\s*$", line)
        if m:
            out.append(m.group(1))
    return out

def _git(args, cwd):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, timeout=30)

def header_base_commit(path: Path, first: int, last: int):
    """Newest commit that touched the header's bullet lines (1-based, inclusive). Returns (sha, error)."""
    try:
        r = _git(["blame", "--porcelain", "-L", f"{first},{last}", "--", path.name], path.parent)
    except Exception as e:
        return None, f"git unavailable: {type(e).__name__}"
    if r.returncode != 0:
        return None, r.stderr.strip().splitlines()[-1] if r.stderr.strip() else "git blame failed"
    times, shas, cur = {}, [], None
    for line in r.stdout.splitlines():
        m = re.match(r"^([0-9a-f]{40}) \d+ \d+", line)
        if m:
            cur = m.group(1)
            shas.append(cur)
        elif line.startswith("committer-time ") and cur:
            times[cur] = int(line.split()[1])
    if not shas:
        return None, "empty blame output"
    if any(set(x) == {"0"} for x in shas):
        return UNCOMMITTED, None
    candidates = set(shas)
    if len(candidates) == 1:
        return shas[0], None
    # Newest commit = first one met walking the file's history from HEAD. Commit timestamps alone can tie
    # (same second), so topological order decides; timestamps are only a fallback.
    try:
        r = _git(["rev-list", "--topo-order", "HEAD", "--", path.name], path.parent)
        if r.returncode == 0:
            for sha in r.stdout.split():
                if sha in candidates:
                    return sha, None
    except Exception:
        pass
    return max(candidates, key=lambda x: times.get(x, 0)), None

def diff_since(path: Path, sha: str):
    try:
        r = _git(["diff", "-U3", "-w", "--ignore-blank-lines", "--no-color", sha, "--", path.name], path.parent)
    except Exception:
        return None
    return r.stdout if r.returncode == 0 else None

def has_code_changes(diff: str) -> bool:
    """True if any added or removed line is real code (not blank, not a comment)."""
    for line in diff.splitlines():
        if line[:1] in ("+", "-") and not line.startswith(("+++", "---")):
            body = line[1:]
            if body.strip() and not body.lstrip().startswith("#"):
                return True
    return False

def diff_code_squashed(diff: str) -> str:
    """Code lines of a diff (both sides, markers and comments removed), squashed for evidence matching."""
    out = []
    for line in diff.splitlines():
        if line.startswith(("diff ", "index ", "--- ", "+++ ", "@@", "\\ No newline")):
            continue
        body = line[1:] if line[:1] in ("+", "-", " ") else line
        if body.lstrip().startswith("#"):
            continue
        out.append(body)
    return _squash("\n".join(out))

def query_header_updates(file_name: str, bullets: list[str], diff: str, model_id: str):
    numbered = "\n".join(f"{i}. {b}" for i, b in enumerate(bullets, 1))
    prompt = (
        f"You maintain the 'Features & Safeguards' header of the script '{file_name}'. The header currently lists:\n"
        f"{numbered}\n\n"
        "Below is the diff of the script since that header was last edited. The diff is all you can see of the code.\n"
        "Decide which bullets the diff makes wrong or incomplete.\n"
        "STRICT RULES:\n"
        "1. Propose a change ONLY when the diff directly contradicts a bullet, removes the behavior it describes, or adds a clearly notable behavior no bullet covers.\n"
        "2. Never reword a bullet the diff does not affect, and never make cosmetic edits. If the header is still accurate, return [].\n"
        "3. Match the existing style: active, precise, under 20 words, no environment variables, no obvious mechanics.\n"
        "4. Every change needs 'evidence': a JSON list of 1-3 short snippets (each under 100 chars) copied EXACTLY from the diff's code lines, "
        "without the leading + or - and with double quotes and backslashes omitted. For a removal, quote the removed code.\n"
        "5. Return ONLY a raw JSON array, no markdown. Each item is one of:\n"
        '   {"op": "edit", "n": 2, "text": "new bullet text", "evidence": ["..."]}\n'
        '   {"op": "remove", "n": 3, "evidence": ["..."]}\n'
        '   {"op": "add", "text": "new bullet text", "evidence": ["..."]}\n\n'
        f"DIFF:\n{diff}"
    )
    return groq_json_list(prompt, model_id, f"{file_name} (update)", none_on_fail=True)

def apply_ops(bullets: list[str], ops: list[dict], diff_sq: str):
    """Apply only the ops whose evidence appears in the diff. Returns (new_bullets, applied_descriptions, dropped_ops)."""
    edits, removes, adds, applied, dropped = {}, set(), [], [], []
    for op in ops:
        kind = str(op.get("op", "")).lower()
        text = str(op.get("text", "")).strip()
        try:
            n = int(op.get("n")) if op.get("n") is not None else None
        except (TypeError, ValueError):
            n = None
        in_range = n is not None and 1 <= n <= len(bullets)
        shape_ok = (kind == "add" and bool(text)) or (kind == "edit" and bool(text) and in_range) or (kind == "remove" and in_range)
        if not (shape_ok and evidence_ok(op.get("evidence", ""), diff_sq)):
            dropped.append(op)
            continue
        if kind == "add":
            adds.append(text)
            applied.append(f"add: {text}")
        elif n in edits or n in removes:
            continue
        elif kind == "edit":
            edits[n] = text
            applied.append(f"edit #{n}: {text}")
        else:
            removes.add(n)
            applied.append(f"remove #{n}: {bullets[n - 1]}")
    new = [edits.get(i, b) for i, b in enumerate(bullets, 1) if i not in removes]
    return new + adds, applied, dropped

# ── Verification state ────────────────────────────────────────────────────────
# Per script: {"commit": HEAD when the header was last verified on a clean file, "code_hash": fingerprint of its code}.
_state_dirty = False

def load_state() -> dict:
    try:
        data = json.loads(STATE_PATH.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}

def save_state(state: dict):
    global _state_dirty
    if not _state_dirty:
        return
    try:
        STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
        tmp = STATE_PATH.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, indent=1, sort_keys=True), encoding="utf-8")
        tmp.replace(STATE_PATH)
        _state_dirty = False
    except OSError as e:
        print(f"⚠ Could not save state to {STATE_PATH} ({e})", file=sys.stderr)

def code_fingerprint(content: str) -> str:
    """Hash of the code only: comments (header included), blank lines and trailing whitespace don't count."""
    norm = "\n".join(ln.rstrip() for ln in code_only(content).splitlines() if ln.strip())
    return hashlib.sha1(norm.encode("utf-8")).hexdigest()

def clean_head(p: Path):
    """HEAD's sha if the script is tracked and identical to HEAD, else None (a dirty file can't pin a commit)."""
    try:
        if _git(["ls-files", "--error-unmatch", "--", p.name], p.parent).returncode != 0:
            return None
        if _git(["diff", "--quiet", "HEAD", "--", p.name], p.parent).returncode != 0:
            return None
        r = _git(["rev-parse", "HEAD"], p.parent)
        return r.stdout.strip() if r.returncode == 0 else None
    except Exception:
        return None

def mark_verified(p: Path, content: str, state: dict):
    """Remember that the header matches the code as it is now."""
    global _state_dirty
    key = str(p.resolve())
    entry = dict(state.get(key, {}))
    entry["code_hash"] = code_fingerprint(content)
    head = clean_head(p)
    if head:
        entry["commit"] = head
    if entry != state.get(key):
        state[key] = entry
        _state_dirty = True

def newer_commit(a: str, b: str, cwd) -> str:
    """The descendant of the two commits. Falls back to a if b is unknown (rebased away, other branch)."""
    if a == b:
        return a
    try:
        if _git(["merge-base", "--is-ancestor", a, b], cwd).returncode == 0:
            return b
    except Exception:
        pass
    return a

def check_drift(p: Path, content: str, block, state: dict) -> dict:
    """Model-free drift check shared by update mode and --check.
    status: ok | stale | unverified | unknown. A stale result also carries base, diff, bullets and too_big."""
    lines = content.splitlines()
    start, end = block
    bullets = parse_bullets(lines, start, end)
    if not bullets:
        return {"status": "unknown", "msg": "could not read the existing bullets (use --force to regenerate)"}
    entry = state.get(str(p.resolve()), {})
    if entry.get("code_hash") == code_fingerprint(content):
        return {"status": "ok", "msg": "code unchanged since the header was last verified", "bullets": bullets}
    base, err = header_base_commit(p, start + 2, end)
    verified = entry.get("commit")
    if base is None:
        if not verified:
            return {"status": "unknown", "msg": f"no usable git history ({err}); use --force to regenerate"}
        base = verified
    elif base == UNCOMMITTED:
        if not verified:
            return {"status": "unverified",
                    "msg": "header has uncommitted edits and was never verified, so drift can't be tracked; commit it or verify with a run"}
        base = verified
    elif verified:
        base = newer_commit(base, verified, p.parent)
    diff = diff_since(p, base)
    if diff is None:
        return {"status": "unknown", "msg": f"could not diff against {base[:8]}; use --force to regenerate"}
    if not diff.strip():
        return {"status": "ok", "msg": f"no code changes since {base[:8]}", "bullets": bullets}
    if not has_code_changes(diff):
        return {"status": "ok", "msg": f"only comments or blank lines changed since {base[:8]}", "bullets": bullets}
    changed = sum(1 for ln in diff.splitlines() if ln[:1] in ("+", "-") and not ln.startswith(("+++", "---")))
    return {"status": "stale", "msg": f"{changed} changed line(s) since {base[:8]}", "base": base, "diff": diff,
            "bullets": bullets, "changed": changed, "too_big": len(diff) > DIFF_CHAR_LIMIT}

def run_check(scripts, state: dict, strict: bool) -> int:
    """--check: report header health without touching the model. Returns the process exit code."""
    counts = Counter()
    for p in sorted(scripts):
        try: content = p.read_text(encoding="utf-8", errors="ignore")
        except Exception: continue
        if not (content.startswith("#!/bin") or content.startswith("#!/usr")):
            continue
        block = find_block(content.splitlines())
        if block is None:
            status, msg = "missing", "no @CAPABILITIES header"
        else:
            d = check_drift(p, content, block, state)
            status, msg = d["status"], d["msg"]
            if status == "stale" and d.get("too_big"):
                msg += " (too large for update mode; use --force or edit by hand)"
        counts[status] += 1
        if status != "ok":
            icon = {"stale": "✗", "missing": "✗", "unverified": "?", "unknown": "?"}[status]
            print(f"  {icon} {display_name(p)}: {status}: {msg}")
    summary = ", ".join(f"{counts[k]} {k}" for k in ("ok", "stale", "missing", "unverified", "unknown") if counts[k])
    print(f"check: {summary or 'no scripts found'}")
    bad = counts["stale"] + counts["missing"]
    if strict:
        bad += counts["unverified"] + counts["unknown"]
    return 1 if bad else 0

def commit_header(p: Path):
    """Commit only this file. It was clean before the header edit, so the commit holds nothing but the header.
    Hooks are deliberately NOT skipped: a pre-commit scanner still gets its say. Returns (ok, error)."""
    try:
        r = _git(["commit", "--only", "-m", f"chore(docs): refresh @CAPABILITIES for {p.name}", "--", p.name], p.parent)
    except Exception as e:
        return False, type(e).__name__
    if r.returncode != 0:
        msg = (r.stderr.strip() or r.stdout.strip()).splitlines()
        return False, (msg[-1] if msg else "git commit failed")
    return True, None

def update_script(p: Path, content: str, block, model_id: str, dry_run: bool, assume_yes: bool, state: dict, auto: bool = False) -> bool:
    """Update mode for a script that already has a header. Returns True if the header was written."""
    name = display_name(p)
    print(f"  → Checking for drift: {name}")
    d = check_drift(p, content, block, state)
    if auto and d["status"] != "ok" and clean_head(p) is None:
        print("    ⏸ Uncommitted or untracked changes; skipped until the file is committed.")
        return False
    if d["status"] == "unknown":
        print(f"    ⚠ {d['msg']}", file=sys.stderr)
        PROBLEMS.append(f"{name}: {d['msg']}")
        return False
    if d["status"] == "unverified":
        print(f"    ? Unverified: {d['msg']}.", file=sys.stderr)
        return False
    if d["status"] == "ok":
        print(f"    ✓ Header up to date ({d['msg']})")
        if not dry_run:
            mark_verified(p, content, state)
        return False
    bullets, base, diff = d["bullets"], d["base"], d["diff"]
    if d["too_big"]:
        print(f"    ⚠ {len(diff)} chars of changes since {base[:8]}: too large for update mode. Edit the header by hand, or use --force.")
        PROBLEMS.append(f"{name}: {len(diff)} chars of drift, too large for update mode")
        return False
    print(f"    ↻ {d['msg']}; asking the model what the header is missing...")
    ops = query_header_updates(p.name, bullets, diff, model_id)
    if ops is None:
        if not _quota_exhausted:
            print("    ⚠ Model reply unusable; header left as is.", file=sys.stderr)
            PROBLEMS.append(f"{name}: model reply unusable")
        else:
            PROBLEMS.append(f"{name}: not checked (rate limit)")
        return False
    new_bullets, applied, dropped = apply_ops(bullets, ops, diff_code_squashed(diff))
    for op in dropped:
        print(f"    ✗ Dropped (unverified or malformed): {json.dumps(op, ensure_ascii=False)[:260]}")
    if not applied:
        print("    ✓ Header still looks accurate.")
        if not dry_run:
            mark_verified(p, content, state)
        return False
    if len(new_bullets) < MIN_VERIFIED_BULLETS:
        print("    ⚠ Result would leave fewer than 2 bullets; not applying.", file=sys.stderr)
        return False
    for a in applied:
        print(f"    • {a}")
    inject_capabilities(p, new_bullets, dry_run=True)
    if dry_run:
        return False
    if not assume_yes:
        if not sys.stdin.isatty():
            print("    (non-interactive run: not written. Re-run with --yes to apply.)")
            return False
        if input("    Apply this change? [y/N] ").strip().lower() != "y":
            print("    Skipped.")
            return False
    if inject_capabilities(p, new_bullets):
        print("    ✓ Header updated")
        mark_verified(p, p.read_text(encoding="utf-8", errors="ignore"), state)
        if auto:
            committed, err = commit_header(p)
            if committed:
                print("    ✓ Committed the header refresh")
                mark_verified(p, p.read_text(encoding="utf-8", errors="ignore"), state)  # file is clean now: pins the new commit
            else:
                print(f"    ⚠ Header written but not committed: {err}", file=sys.stderr)
                PROBLEMS.append(f"{name}: header written but commit failed ({err})")
        return True
    return False

HEADER_ANCHOR = re.compile(r"# @(?:CRON|USES_ENV|FREQUENCY|DESCRIPTION):")

def build_injected(content: str, bullets: list[str]) -> str | None:
    """Splice a fresh @CAPABILITIES block into the script. An existing block is replaced exactly as find_block
    sees it, so neighbouring comments are never touched. A new block goes after the last metadata tag in the
    first 40 lines, or right after the shebang when the script has no tags."""
    if not bullets:
        return None
    lines = content.splitlines(keepends=True)
    new_block = ["# @CAPABILITIES:\n"] + [f"#   • {b}\n" for b in bullets]
    block = find_block(lines)
    if block:
        lines[block[0]:block[1]] = new_block
    else:
        tags = [i for i, ln in enumerate(lines[:40]) if HEADER_ANCHOR.match(ln)]
        at = tags[-1] + 1 if tags else (1 if lines and lines[0].startswith("#!") else 0)
        if at > 0 and not lines[at - 1].endswith("\n"):
            lines[at - 1] += "\n"
        lines[at:at] = new_block
    return "".join(lines)

def inject_capabilities(path: Path, bullets: list[str], dry_run: bool = False) -> bool:
    old = path.read_text(encoding="utf-8")
    new = build_injected(old, bullets)
    if new is None:
        return False
    if dry_run:
        diff = difflib.unified_diff(old.splitlines(), new.splitlines(), "current", "proposed", lineterm="", n=0)
        print("\n".join("    " + d for d in diff) or "    (no change)")
        return True
    path.write_text(new, encoding="utf-8")
    return True

def main():
    if "-h" in sys.argv[1:] or "--help" in sys.argv[1:]:
        print_help()
        sys.exit(0)
    unknown = [a for a in sys.argv[1:] if a.startswith("-") and a not in KNOWN_FLAGS]
    if unknown:
        print(f"Unknown option(s): {' '.join(unknown)}. Try --help.", file=sys.stderr)
        sys.exit(2)

    force = "--force" in sys.argv
    dry_run = "--dry-run" in sys.argv
    review = "--no-review" not in sys.argv
    allow_partial = "--partial" in sys.argv
    auto = "--auto" in sys.argv
    assume_yes = "--yes" in sys.argv or auto
    if auto and force:
        print("--auto and --force can't be combined: --force rewrites whole headers and needs a human to read the result.", file=sys.stderr)
        sys.exit(2)

    if "--print-prompt" in sys.argv:
        paths = [a for a in sys.argv[1:] if not a.startswith("--")]
        if len(paths) != 1 or not Path(paths[0]).is_file():
            print("Usage: doc-injector.py --print-prompt <script>", file=sys.stderr)
            sys.exit(2)
        target = Path(paths[0]).resolve()
        text = target.read_text(encoding="utf-8", errors="ignore")
        body = strip_capabilities(text)
        lead = leading_comment_block(body)
        code = code_only("\n".join(body.splitlines()[len(lead.splitlines()):]))
        blk = find_block(text.splitlines())
        existing = parse_bullets(text.splitlines(), *blk) if blk else None
        prompt = build_generation_prompt(target.name, f"{lead}\n{code}" if lead else code, None, paste=True, existing=existing)
        print(prompt)
        print(f"# prompt: {len(prompt)} chars (~{len(prompt) // 4} tokens), nothing truncated", file=sys.stderr)
        sys.exit(0)

    scripts_to_scan = []
    targets = [SCRIPT_DIR]
    if len([a for a in sys.argv[1:] if not a.startswith("--")]) > 0:
        targets = [Path(a).resolve() for a in sys.argv[1:] if not a.startswith("--")]

    for target in targets:
        if target.is_file():
            scripts_to_scan.append(target)
        else:
            for root, dirs, files in os.walk(target):
                dirs[:] = [d for d in dirs if d not in IGNORE_DIRS]
                for file in files:
                    p = Path(root) / file
                    if p.name in IGNORE_FILES: continue
                    if p.suffix in {".sh", ".py"}:
                        scripts_to_scan.append(p)

    state = load_state()
    atexit.register(save_state, state)  # also persists on Ctrl-C or early exit
    if "--check" in sys.argv:
        sys.exit(run_check(scripts_to_scan, state, strict="--strict" in sys.argv))

    if not GROQ_KEY:
        print("⏭️  GROQ_API_KEY missing in .env. Skipping capability generation.")
        sys.exit(1 if auto else 0)

    active_model = discover_best_model(GROQ_KEY)
    print(f"🤖 Connected to Groq using live model: {active_model}")

    updated_count = 0
    print(f"🔍 Checking capabilities for {len(scripts_to_scan)} script(s)...")

    for p in sorted(scripts_to_scan):
        if _quota_exhausted:
            print("⏹ Stopped early: Groq rate/quota limit. The remaining scripts are picked up on the next run.")
            break
        try: content = p.read_text(encoding="utf-8", errors="ignore")
        except Exception: continue

        if not (content.startswith("#!/bin") or content.startswith("#!/usr")):
            continue

        block = find_block(content.splitlines())
        has_block = block is not None

        if auto and not has_block:
            print(f"  ✗ {display_name(p)}: no @CAPABILITIES header (auto mode only maintains existing ones; draft it by hand)")
            PROBLEMS.append(f"{display_name(p)}: missing @CAPABILITIES header")
            continue

        if has_block and not force:
            if update_script(p, content, block, active_model, dry_run, assume_yes, state, auto):
                updated_count += 1
            continue

        name = display_name(p)
        print(f"  → Analyzing: {name}")
        body = strip_capabilities(content)
        lead = leading_comment_block(body)
        rest = "\n".join(body.splitlines()[len(lead.splitlines()):])
        code = code_only(rest)
        prompt_src = f"{lead}\n{code}" if lead else code
        partial = len(prompt_src) > PROMPT_CHAR_LIMIT
        if partial:
            pct = PROMPT_CHAR_LIMIT * 100 // len(prompt_src)
            print(f"    ⚠ Large script: the model sees about {pct}% of it. Review is skipped, and nothing is written without --partial.")
        items = query_groq_capabilities(p.name, prompt_src, active_model)
        if _quota_exhausted:
            continue  # the loop top prints the stop message
        # Evidence must come from real code. With a partial view the model can only know the unseen part
        # from the top comment block, so that block counts as evidence too.
        evidence_src = _squash(f"{lead}\n{code}" if partial else code)
        bullets, dropped = verify_bullets(items, evidence_src)
        for claim, ev in dropped:
            print(f"    ✗ Dropped: {claim}")
            print(f"        evidence given: {json.dumps(ev, ensure_ascii=False)[:300]}")
        if dropped and len(dropped) >= len(bullets):
            print(f"    ⚠ Low confidence: {len(dropped)} dropped vs {len(bullets)} kept; review the diff carefully", file=sys.stderr)
        if review and bullets and not partial:
            rejected = review_claims(p.name, code, bullets, active_model)
            if rejected is None:
                print("    ⚠ Review pass failed; header left as is (re-run, or use --no-review).", file=sys.stderr)
                continue
            for claim, reason in rejected:
                print(f"    ✗ Rejected by review: {claim}")
                print(f"        reason: {reason}")
            bullets = [b for b in bullets if b not in {c for c, _ in rejected}]
        if len(bullets) < MIN_VERIFIED_BULLETS:
            print(f"    ⚠ Only {len(bullets)} verified bullet(s); keeping existing header for {name}", file=sys.stderr)
            continue
        if partial and not allow_partial and not dry_run:
            inject_capabilities(p, bullets, dry_run=True)
            print("    ⚠ Partial view: NOT written. Re-run with --partial to write it anyway.")
            continue
        if inject_capabilities(p, bullets, dry_run=dry_run):
            if dry_run:
                if partial:
                    print("    ⚠ Partial view: this proposal would not be written without --partial.")
                continue
            updated_count += 1
            print(f"    ✓ Injected @CAPABILITIES ({len(bullets)} verified items)")
            mark_verified(p, p.read_text(encoding="utf-8", errors="ignore"), state)
            time.sleep(2)
        else:
            print(f"    ⚠ Could not place the header in {name}.", file=sys.stderr)

    save_state(state)
    if auto and PROBLEMS:
        print(f"⚠ Done ({updated_count} updated), but {len(PROBLEMS)} item(s) need a human:")
        for msg in PROBLEMS:
            print(f"   - {msg}")
        sys.exit(1)
    print(f"✅ Capabilities check complete. ({updated_count} file(s) updated)")

if __name__ == "__main__":
    main()
