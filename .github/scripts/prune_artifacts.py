"""Keep the latest managed CI artifacts and prune superseded completed runs."""
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import time
from collections import Counter, defaultdict
from pathlib import Path
import urllib.parse

REPOSITORY = os.environ["GITHUB_REPOSITORY"]
PATTERN = re.compile(r"kelpie-windows-x64|(?:linux|windows|android|macos)-(?:native-)?release(?:-.+)?|(?:chromium-(?:linux|windows)-candidate|linux-native-candidate-.+)")
HOUR = datetime.timedelta(hours=1)
NOW = datetime.datetime.now(datetime.timezone.utc)

def date(value):
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))

def api(path, *, pages=False, delete=False, missing=False):
    cmd = ["gh", "api", path]
    if pages:
        cmd.extend(("--paginate", "--slurp"))
    if delete:
        cmd.extend(("-X", "DELETE"))
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    if result.returncode:
        if missing and "HTTP 404" in result.stderr:
            return None
        raise RuntimeError(result.stderr.strip() or f"GitHub API failed for {path}")
    return json.loads(result.stdout) if result.stdout else None

def plan():
    path = f"repos/{REPOSITORY}"
    metadata = api(path)
    if metadata["archived"] or metadata["full_name"].lower() != REPOSITORY.lower():
        return path, [], Counter(archived_or_renamed=1)
    artifacts = [
        a for page in api(f"{path}/actions/artifacts?per_page=100", pages=True)
        for a in page["artifacts"] if not a["expired"] and date(a["expires_at"]) > NOW
    ]
    if len({a["id"] for a in artifacts}) != len(artifacts):
        raise RuntimeError(f"{REPOSITORY}: artifact index changed during pagination")
    managed = [a for a in artifacts if PATTERN.fullmatch(a["name"]) and a.get("workflow_run")]
    counts = Counter(unmanaged=len(artifacts) - len(managed))
    if not managed:
        return path, [], counts
    open_heads = {
        (pr["head"]["repo"]["id"], pr["head"]["ref"], pr["head"]["sha"])
        for page in api(f"{path}/pulls?state=open&per_page=100", pages=True)
        for pr in page if pr["head"]["repo"]
    }
    run_ids = sorted({a["workflow_run"]["id"] for a in managed})

    def load_run(run_id):
        return api(f"{path}/actions/runs/{run_id}", missing=True)

    with concurrent.futures.ThreadPoolExecutor(max_workers=10) as pool:
        runs = dict(zip(run_ids, pool.map(load_run, run_ids)))

    releases = {}
    groups = defaultdict(list)
    for artifact in managed:
        name = artifact["name"]
        identity = artifact["workflow_run"]
        run = runs[identity["id"]]
        if not run or run["status"] != "completed" or not run["conclusion"]:
            counts["active_or_unknown_run"] += 1
            continue
        if run["repository"]["id"] != metadata["id"] or run["head_sha"] != identity["head_sha"]:
            counts["unknown_provenance"] += 1
            continue
        head = (identity["head_repository_id"], identity["head_branch"], identity["head_sha"])
        branch = identity["head_branch"]
        if run["event"] == "release" or run["path"].split("@")[0] in (".github/workflows/release.yml", ".github/workflows/recover-release.yml"):
            if run["event"] != "release" or run["conclusion"] != "success" or not branch:
                counts["release_recovery"] += 1
                continue
            if branch not in releases:
                tag = urllib.parse.quote(branch, safe="")
                release = api(f"{path}/releases/tags/{tag}", missing=True)
                commit = api(f"{path}/commits/{tag}", missing=True) if release else None
                releases[branch] = (release, commit["sha"] if commit else None)
            release, released_sha = releases[branch]
            checksum = f"checksums-{name}.txt"
            if (not release or released_sha != run["head_sha"] or release["draft"] or not release["published_at"]
                or not any(a["name"] == checksum and a["state"] == "uploaded" and a["size"] for a in release["assets"])):
                counts["release_recovery"] += 1
                continue
            branch = "published prerelease" if release["prerelease"] else "published stable"
        if run["event"] in {"workflow_call", "workflow_run", "repository_dispatch"}:
            counts["cross_workflow"] += 1
            continue
        if run["event"] == "pull_request" and head not in open_heads:
            branch = "superseded pull request revisions"
        key = (run["workflow_id"], run["event"], head[0], branch, name)
        can_remove = head not in open_heads and date(run["updated_at"]) <= NOW - 24 * HOUR
        groups[key].append((artifact, can_remove))

    targets = []
    for artifacts_in_family in groups.values():
        newest, *older = sorted(artifacts_in_family, key=lambda pair: (pair[0]["created_at"], pair[0]["id"]), reverse=True)
        counts["latest"] += 1
        for artifact, can_remove in older:
            if can_remove and artifact["workflow_run"]["id"] != newest[0]["workflow_run"]["id"]:
                targets.append((artifact, newest[0]["id"]))
            else:
                counts["open_pr_recent_or_same_run"] += 1
    return path, targets, counts

def main():
    path, targets, kept = plan()
    dry_run = os.environ.get("DRY_RUN", "true") != "false"
    retained = {}
    completed = {}
    count = 0
    size = 0
    for artifact, keep_id in targets:
        if keep_id not in retained:
            replacement = api(f"{path}/actions/artifacts/{keep_id}", missing=True)
            retained[keep_id] = bool(replacement and not replacement["expired"]
                                     and date(replacement["expires_at"]) > datetime.datetime.now(datetime.timezone.utc) + HOUR)
        if not retained[keep_id]:
            continue
        run_id = artifact["workflow_run"]["id"]
        if run_id not in completed:
            run = api(f"{path}/actions/runs/{run_id}", missing=True)
            completed[run_id] = bool(run and run["status"] == "completed" and date(run["updated_at"]) <= NOW - 24 * HOUR)
        if not completed[run_id]:
            continue
        if not dry_run:
            api(f'{path}/actions/artifacts/{artifact["id"]}', delete=True, missing=True)
            time.sleep(0.5)
        count += 1
        size += artifact["size_in_bytes"]
    verb = "Would remove" if dry_run else "Removed"
    summary = f"{verb} {count} superseded artifacts ({size / 2**30:.2f} GiB)."
    print(summary, dict(kept))
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as report:
        print(summary, file=report)

if __name__ == "__main__":
    main()
