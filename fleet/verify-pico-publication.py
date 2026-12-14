#!/usr/bin/env python3
"""Verify the staged Pico image before attaching it to a public release."""
import gzip
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

IMAGE_NAME = "debian13-systemd-native-zsh-pico-template"
SIGNER_SHA = "3e42ca690f6b58aa059c8a02b0567a1982f6105ed299677865308ef3155d5d79"
ROTATED_TAG = "fleet-debian13-amd64-2026-12-14-pico-template"
ROTATED_BUILD = ("49369753704", "1")
ROTATED_SIGNER_SHA = "2e5e803a7634234fb29be796ca4a6a4651cf28b60de253a3da0ad9f91a3b5be9"
RAW_BYTES = 5 * 1024**3
HASHED_ASSETS = (
    "root.ext4.gz", "Image", "kernel-builtin-metadata.tar.gz", "packages.tsv",
    "build-inputs.tsv", "filesystem-evidence.txt", "SHA256SUMS",
)
KERNEL_PINS = (
    "58fc113e5c4d70cc7297a0c216de15d4442519722759d905e770bdd03aeb5c6b  Image\n"
    "51d5385569ae2e74d12da736dcb4dbc1ae14764eb9fb975fba8c4f604ed5bf4c  kernel-builtin-metadata.tar.gz\n"
).encode()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def checksum_entries(data):
    entries = {}
    for line in data.decode().splitlines():
        entry = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9_.-]+)", line)
        require(entry and entry[2] not in entries, "Invalid or duplicate checksum entry")
        entries[entry[2]] = entry[1]
    return entries


def file_hash(path):
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def check_raw_disk(path, expected):
    digest = hashlib.sha256()
    size = 0
    with gzip.open(path, "rb") as disk:
        header = disk.read(1082)
        require(header[1080:1082] == b"\x53\xef", "Expected an ext4 root disk")
        digest.update(header)
        size += len(header)
        while chunk := disk.read(1024 * 1024):
            size += len(chunk)
            require(size <= RAW_BYTES, "Root disk exceeds 5 GiB")
            digest.update(chunk)
    require(size == RAW_BYTES and digest.hexdigest() == expected,
            "Raw root disk does not match the builder checksum")


def verify(build, signed, record, public_key, tag):
    public_der = subprocess.check_output(
        ["openssl", "pkey", "-pubin", "-in", str(public_key), "-outform", "DER"]
    )
    signer_sha = SIGNER_SHA
    if tag == ROTATED_TAG:
        require((record["build_run"], record["build_attempt"]) == ROTATED_BUILD,
                "Rotated Pico signer is scoped to the verified build")
        signer_sha = ROTATED_SIGNER_SHA
    require(hashlib.sha256(public_der).hexdigest() == signer_sha, "Unexpected Pico signer")
    manifest = signed / f"{IMAGE_NAME}.manifest"
    provenance = signed / f"{IMAGE_NAME}.provenance.json"
    for path in (manifest, provenance):
        subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(public_key),
             "-in", str(path), "-sigfile", f"{path}.sig"],
            check=True, stdout=sys.stderr,
        )

    assets = {asset["name"]: asset for asset in record["assets"]}
    names = {*HASHED_ASSETS, "RELEASE-SHA256SUMS"}
    require(len(assets) == len(record["assets"]) and assets.keys() == names and
            {path.name for path in build.iterdir()} == names, "Unexpected staged assets")
    sums = checksum_entries((build / "RELEASE-SHA256SUMS").read_bytes())
    require(sums.keys() == set(HASHED_ASSETS), "Release checksums must cover all build files")
    require(0 < assets["root.ext4.gz"]["size"] <= RAW_BYTES, "Compressed root disk exceeds 5 GiB")
    verified = {}
    for name, asset in assets.items():
        digest = file_hash(build / name)
        size = (build / name).stat().st_size
        require(asset["state"] == "uploaded" and asset["size"] == size and
                asset["digest"] == f"sha256:{digest}" and sums.get(name, digest) == digest,
                f"Staged asset differs from its checksums: {name}")
        verified[name] = {"sha256": digest, "bytes": size}

    builder_sums = checksum_entries((build / "SHA256SUMS").read_bytes())
    for name, digest in checksum_entries(KERNEL_PINS).items():
        require(builder_sums.get(name) == verified[name]["sha256"] == digest,
                f"Unexpected pinned {name}")
    with (build / "Image").open("rb") as kernel:
        header = kernel.read(0x237)
    require(len(header) == 0x237 and header[0x202:0x206] == b"HdrS" and header[0x236] & 1,
            "Expected an AMD64 bzImage")
    require(builder_sums.get("packages.tsv") == verified["packages.tsv"]["sha256"],
            "Package list differs from the builder checksum")

    lines = (build / "build-inputs.tsv").read_text().splitlines()
    inputs = dict(line.split("\t", 1) for line in lines)
    require(len(inputs) == len(lines), "Duplicate build input")
    recipe = inputs["source_commit"]
    source = inputs["guest_source_commit"]
    require(re.fullmatch(r"[0-9a-f]{40}", recipe) and re.fullmatch(r"[0-9a-f]{40}", source) and
            inputs["architecture"] == "x86_64" and inputs["guest_network"] == "static" and
            inputs["guest_init"] == "systemd" and inputs["guest_pico_template"] == "v1" and
            re.fullmatch(r"[0-9a-f]{64}", inputs["guest_agent_sha256"]) and
            inputs["guest_agent_sha256"] == builder_sums.get("abrun-guest"), "Unexpected Pico build identity")

    base = f"https://github.com/abruncloud/compute-images/releases/download/{tag}"
    disk = {"sha256": builder_sums["root.ext4"], "bytes": RAW_BYTES, "url": f"{base}/root.ext4.gz"}
    kernel = {**verified["Image"], "url": f"{base}/Image"}
    expected_manifest = (
        f"abrun-image-v1\nx86_64\n2\n{disk['sha256']}\t{RAW_BYTES}\t{disk['url']}\n"
        f"{kernel['sha256']}\t{kernel['bytes']}\t{kernel['url']}\n"
    ).encode()
    require(manifest.read_bytes() == expected_manifest, "Signed manifest does not describe this release")
    expected_provenance = {
        "version": 1, "sourceCommit": recipe,
        "revision": {"name": IMAGE_NAME, "manifestUrl": f"{base}/{manifest.name}",
                     "manifestSha256": file_hash(manifest), "architecture": "x86_64"},
        "manifest": {"architecture": "x86_64", "guestAgentProtocol": 2, "disk": disk, "kernel": kernel},
        "signerSpkiSha256": signer_sha,
        "builderChecksumsSha256": verified["SHA256SUMS"]["sha256"],
        "pinnedKernelChecksumsSha256": hashlib.sha256(KERNEL_PINS).hexdigest(),
        "artifacts": {
            "root.ext4.gz": verified["root.ext4.gz"], "packages.tsv": verified["packages.tsv"],
            "kernel-builtin-metadata.tar.gz": verified["kernel-builtin-metadata.tar.gz"],
            "build-inputs.tsv": {**verified["build-inputs.tsv"], "inputs": inputs},
        },
    }
    require(json.loads(provenance.read_bytes()) == expected_provenance,
            "Signed provenance does not describe the staged build")
    check_raw_disk(build / "root.ext4.gz", disk["sha256"])
    print(f"{source} {recipe}")


if __name__ == "__main__":
    build_path, signed_path, record_path, key_path, release_tag = sys.argv[1:]
    verify(Path(build_path), Path(signed_path), json.loads(Path(record_path).read_bytes()),
           Path(key_path), release_tag)
