#!/usr/bin/env python3
"""Prepare one private staging transfer using the operator's existing gh login."""
import datetime as dt
import json
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

STAGING = "abruncloud/compute-images-staging"
PUBLISHER = "abruncloud/compute-images"
ASSETS = {
    "root.ext4.gz", "Image", "kernel-builtin-metadata.tar.gz", "packages.tsv",
    "build-inputs.tsv", "filesystem-evidence.txt", "SHA256SUMS", "RELEASE-SHA256SUMS",
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{STAGING}{path}"]))


def asset_link(opener, token, asset):
    request = urllib.request.Request(
        f"https://api.github.com/repos/{STAGING}/releases/assets/{int(asset['id'])}",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/octet-stream",
                 "X-GitHub-Api-Version": "2022-11-28"},
    )
    try:
        with opener.open(request, timeout=15):
            raise SystemExit(f"No temporary link issued for {asset['name']}")
    except urllib.error.HTTPError as error:
        if error.code != 302:
            raise SystemExit(f"GitHub refused temporary access to {asset['name']} ({error.code})") from None
        link = error.headers.get("Location", "")
    url = urllib.parse.urlsplit(link)
    if url.scheme != "https" or url.netloc != "release-assets.githubusercontent.com":
        raise SystemExit("Unexpected GitHub asset download host")
    expiry = urllib.parse.parse_qs(url.query).get("se", [""])[0]
    try:
        remaining = dt.datetime.fromisoformat(expiry.replace("Z", "+00:00")) - dt.datetime.now(dt.timezone.utc)
    except ValueError:
        raise SystemExit("GitHub asset link has no valid expiry") from None
    if remaining < dt.timedelta(minutes=10):
        raise SystemExit("GitHub asset link expires too soon")
    return link


def main(build_run, attempt, release_tag):
    if (not all(re.fullmatch(r"[1-9][0-9]*", value) for value in (build_run, attempt)) or
            not re.fullmatch(r"fleet-debian13-amd64-\d{4}-\d{2}-\d{2}-pico-template(?:-r[1-9]\d*)?", release_tag)):
        raise SystemExit("Expected a build run ID, attempt and Pico release tag")
    run = api(f"/actions/runs/{build_run}/attempts/{attempt}")
    if (api("")["visibility"] != "private" or run["repository"]["full_name"] != STAGING or
            run["head_repository"]["full_name"] != STAGING or run["head_branch"] != "main" or
            run["event"] != "workflow_dispatch" or run["conclusion"] != "success" or
            run["path"] != ".github/workflows/fleet-pico-image.yml" or
            not re.fullmatch(r"[0-9a-f]{40}", run["head_sha"])):
        raise SystemExit("Expected a successful native Pico staging build from main")
    record = api(f"/releases/tags/pico-build-{build_run}-{attempt}")
    assets = record["assets"]
    if (record["draft"] or not record["prerelease"] or len(assets) != len(ASSETS) or
            {asset["name"] for asset in assets} != ASSETS or
            any(asset["state"] != "uploaded" or not 0 < asset["size"] <= 5 * 1024**3 or
                not re.fullmatch(r"sha256:[0-9a-f]{64}", asset["digest"] or "") for asset in assets)):
        raise SystemExit("Unexpected staged release assets")
    token = subprocess.check_output(["gh", "auth", "token", "--hostname", "github.com"], text=True).strip()
    opener = urllib.request.build_opener(NoRedirect())
    handoff = {
        "build_run": build_run, "build_attempt": attempt, "release_tag": release_tag,
        "stage_sha": run["head_sha"], "body": record["body"],
        "assets": [{**{field: asset[field] for field in ("name", "state", "size", "digest")},
                    "url": asset_link(opener, token, asset)} for asset in assets],
    }
    subprocess.run(["gh", "secret", "set", "PICO_STAGING_HANDOFF", "--repo", PUBLISHER],
                   input=json.dumps(handoff), text=True, check=True)
    print(f"Prepared temporary staging access for build {build_run}, attempt {attempt}.")


if __name__ == "__main__":
    main(*sys.argv[1:])
