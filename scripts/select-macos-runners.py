import json
import os
import subprocess


MACOS_LABELS = ("self-hosted", "macos", "arm64")


def gh_api(path, *options):
    return json.loads(subprocess.check_output(
        ["gh", "api", path, *options], text=True, stderr=subprocess.DEVNULL, timeout=10,
    ))


def allocate(candidates, runners):
    available = {}
    for runner in runners:
        if runner["status"] != "online" or runner["busy"] is not False:
            continue
        name = runner["name"].lower()
        labels = {label["name"].lower() for label in runner["labels"]}
        # Dedicated signing machines must never be assigned ordinary CI jobs.
        if "quietdesk-release-signing" in labels:
            continue
        if name.startswith("quietdesk-mac-") and {*MACOS_LABELS, name} <= labels:
            available[name] = labels

    requirements = {}
    for candidate in candidates:
        job, _, capability = candidate.partition(":")
        requirements[job] = [capability] if capability else []
    assignments = {}

    def assign(job, tried):
        for name, labels in available.items():
            if name in tried or not labels.issuperset(requirements[job]):
                continue
            tried.add(name)
            # A flexible job can move to another idle runner to make room for a specialized job.
            if name not in assignments or assign(assignments[name], tried):
                assignments[name] = job
                return True
        return False

    for job in requirements:
        assign(job, set())
    return {job: [*MACOS_LABELS, name, *requirements[job]] for name, job in assignments.items()}


def select(candidates, repository):
    if not os.environ.get("GH_TOKEN"):
        print("Runner status credential is unset. Using GitHub-hosted runners.")
        return {}
    try:
        approval = gh_api(f"repos/{repository}/actions/permissions/fork-pr-contributor-approval")
        if approval.get("approval_policy") != "all_external_contributors":
            print("Require approval for all external contributors before selecting a local runner.")
            return {}
        pages = gh_api(f"repos/{repository}/actions/runners?per_page=100", "--paginate", "--slurp")
    except (OSError, subprocess.SubprocessError, ValueError):
        print("GitHub runner or approval status is unavailable. Using GitHub-hosted runners.")
        return {}
    return allocate(candidates, (runner for page in pages for runner in page["runners"]))


if __name__ == "__main__":
    candidates = os.environ["CANDIDATE_JOBS"].split()
    routes = select(candidates, os.environ["GITHUB_REPOSITORY"])
    print("Jobs assigned to local runners:", ", ".join(routes) or "none")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        print(f"routes={json.dumps(routes, separators=(',', ':'))}", file=output)
