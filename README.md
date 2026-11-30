# Abrun Compute Images

Minimal Debian 13 guest images for Abrun Compute. Both profiles build natively for AMD64 and ARM64.

- `abrun-base` includes systemd, OpenSSH, APT, sudo, and NoCloud provisioning.
- `abrun-full` adds Docker Engine, Docker Compose, Git, curl, jq, Python tooling, Node.js LTS with npm, and Bun. It also includes Vim, tmux, ripgrep, fd, rsync, archive utilities, and tools for diagnosing DNS, network connections, and open files.

Download the compressed ext4 disk and its SHA-256 checksum from [Releases](https://github.com/abruncloud/compute-images/releases). The disk expands to 4 GiB. Boot it with a compatible guest kernel for your architecture and a read-only NoCloud seed containing the instance identity and authorized public keys. The guest generates its own SSH host keys on first boot. An Abrun seed can also supply the assigned static IP. The image supports DHCP for seeds that omit it.

Connect as `abrun` with a provisioned public key. The account uses Bash, and its first interactive login displays a welcome message with the hostname supplied by the seed.

Build on a same-architecture Debian 13 host with `mmdebstrap`, `debian-archive-keyring`, `ca-certificates`, `e2fsprogs`, `systemd`, `zstd`, `curl`, `unzip`, and `xz-utils` installed.

```sh
sudo ./build.sh ./output abrun-full
(cd output && sha256sum -c SHA256SUMS)
```

GitHub Actions builds both profiles for each architecture every week from Debian stable, updates, and security repositories. Boot the candidate, check SSH and Compose, then publish it by supplying a new tag to the manual workflow. Running guests can install security updates through APT when they have repository access.

Node.js and Bun versions and archive checksums are pinned in `build.sh`. Runtime version bumps ship in a new image release. Existing guests can update these runtimes separately from their Debian APT packages.

Abrun Full installs Docker Engine, Compose, and Buildx from Docker’s stable Debian repository at image build time. A build can use a different repository URL with `ABRUN_IMAGE_DOCKER_MIRROR`. APT verifies the repository with Docker’s signing key, which can be supplied as a local file through `ABRUN_IMAGE_DOCKER_KEY_FILE`. Both profiles require public-key SSH for non-root accounts.

## Signed Fleet Pico releases

GitHub Actions owns both the production image build and release publication.
Build the AMD64 Pico from Abrun `main` using the pinned guest source, image
recipe, and signed base. Record the source revisions and the Actions run ID.
Keep the compressed disk and kernel with that run's artifacts through
publication.

Sign the exact run's manifest and provenance with the approved offline key
for the intended release tag. Give the signed metadata to the publication
workflow. It verifies the signature and the candidate's asset digests
before uploading the release and making it public. Use the verified public
manifest digest when staging the revision in Fleet. Host and workstation
builds serve lab and native qualification. Repair the Actions path if a
production build or publication is blocked.
