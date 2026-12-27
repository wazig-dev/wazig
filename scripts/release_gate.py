#!/usr/bin/env python3
"""
Decide whether a release candidate can be staged. From cataggar/ghr#277.

Every job in the gate's ``needs`` must have succeeded, except that designated
macOS smoke tests may instead have been cancelled because GitHub never found
runners for them, which happens often. Each affected archive then has to be
tested on another Mac before it is published (see doc/releasing.md). Every
designated job is judged separately; a job that got a runner and failed still
fails the gate.

When GitHub gives up on finding a runner, ``needs.<job>.result`` is
``abandoned``, which GitHub does not document. The jobs API calls the same job
``cancelled``. A job that is cancelled while it waits, is cancelled while it
runs, or times out is ``cancelled`` in both. So for either result this script
asks the jobs API what happened, and the gate fails unless the API clearly shows
that the job never got a runner.

A rerun must not hide an earlier result for the same commit. If the job got a
runner in an earlier attempt of this run, the latest such attempt decides: the
gate passes if the job succeeded there, and fails otherwise.

Usage: release_gate.py <job-id> <job-name> [<job-id> <job-name> ...]

The environment supplies ``NEEDS`` (``toJSON(needs)``), ``GITHUB_TOKEN`` with
``actions: read``, and the default ``GITHUB_*`` variables.
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.request

LOOKUP_TRIES = 5
RETRY_SECONDS = 5
NO_RUNNER = "no runner"
STOPPED = ("abandoned", "cancelled")


def fetch_json(url: str):
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def list_jobs(attempt: int, fetch) -> list[dict]:
    """Return every job of an attempt. After a partial rerun, that includes the
    jobs carried over from earlier attempts."""
    env = os.environ
    url = (
        f"{env['GITHUB_API_URL']}/repos/{env['GITHUB_REPOSITORY']}/actions/runs/"
        f"{env['GITHUB_RUN_ID']}/attempts/{attempt}/jobs"
    )
    jobs: list[dict] = []
    page = 1
    while True:
        body = fetch(f"{url}?per_page=100&page={page}")
        jobs += body["jobs"]
        if len(jobs) >= body["total_count"]:
            return jobs
        if not body["jobs"]:
            raise ValueError(f"listed only {len(jobs)} of {body['total_count']} jobs")
        page += 1


def job_outcome(jobs: list[dict], name: str) -> str:
    """Return the conclusion of the job ``name``, or ``NO_RUNNER`` if it was
    cancelled before it got a runner. Raise if the jobs do not settle it."""
    matches = [job for job in jobs if job["name"] == name]
    if len(matches) != 1:
        raise ValueError(f"found {len(matches)} jobs named {name!r}")
    job = matches[0]
    if job["status"] != "completed":
        raise ValueError(f"job is {job['status']}")
    # Empty steps are not enough: a job that ran can also be listed without
    # its steps, for example after a timeout.
    if job["runner_id"] or job["runner_name"] or job["steps"] != []:
        return job["conclusion"]
    if job["conclusion"] != "cancelled":
        raise ValueError(f"job is {job['conclusion']} without a runner")
    return NO_RUNNER


def look_up(name: str, attempt: int, fetch, sleep) -> str | None:
    """``job_outcome``, or None if the API gives no usable answer."""
    for tries in range(LOOKUP_TRIES):
        if tries:
            sleep(RETRY_SECONDS)
        try:
            return job_outcome(list_jobs(attempt, fetch), name)
        except Exception as error:
            print(f"Looking up {name!r} in attempt {attempt}: {type(error).__name__}: {error}")
    return None


def judge_stopped(name: str, fetch, sleep) -> tuple[bool, str]:
    """Decide whether the gate can pass although the job ``name`` was stopped in
    this attempt, and say why."""
    current = int(os.environ["GITHUB_RUN_ATTEMPT"])
    for attempt in range(current, 0, -1):
        outcome = look_up(name, attempt, fetch, sleep)
        if outcome is None:
            return False, f"could not tell whether it got a runner in attempt {attempt}"
        if outcome == NO_RUNNER:
            continue
        if outcome == "success" and attempt < current:
            return True, f"it got no runner in this attempt, but succeeded in attempt {attempt}"
        return False, f"it got a runner in attempt {attempt}, and ended as {outcome}"
    return True, "it was cancelled before it got a runner"


def main(argv: list[str], fetch=fetch_json, sleep=time.sleep) -> int:
    if len(argv) < 3 or (len(argv) - 1) % 2:
        print(
            "usage: release_gate.py <job-id> <job-name> [<job-id> <job-name> ...]",
            file=sys.stderr,
        )
        return 2
    excusable = dict(zip(argv[1::2], argv[2::2]))
    if len(excusable) != (len(argv) - 1) // 2:
        print("release_gate.py: job IDs must be unique", file=sys.stderr)
        return 2
    needs = json.loads(os.environ["NEEDS"])

    errors = []
    for job_id in excusable:
        if job_id not in needs:
            errors.append(f"{job_id} is not in the gate's needs")
    for job_id, need in needs.items():
        result = need["result"]
        print(f"{job_id}: {result}")
        if result == "success":
            continue
        if job_id not in excusable or result not in STOPPED:
            errors.append(f"{job_id}: {result}")
            continue
        job_name = excusable[job_id]
        excused, reason = judge_stopped(job_name, fetch, sleep)
        if excused:
            archives = job_name.removeprefix("Smoke ")
            print(f"::warning title=Test {archives} before publishing::{job_name} did not run: {reason}")
        else:
            errors.append(f"{job_id}: {result}, and {reason}")

    for error in errors:
        print(f"::error title=Release candidate::{error}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
