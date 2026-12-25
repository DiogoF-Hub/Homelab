# Backups and redundancy

[← Vaultwarden overview](../README.md)

Backups are encrypted using [age](https://github.com/FiloSottile/age) (modern public-key encryption) and signed using [minisign](https://jedisct1.github.io/minisign/). Both are post-quantum since 2026-12-10: age with a hybrid ML-KEM-768 recipient (`age1pq1...`, age v1.4.0) and minisign with an SLH-DSA key (minisign 2.0.1, signatures in `.minisig2`), after the December 2026 NSA post-quantum advisory and age's own warning that the old X25519 keys are no longer adequate ("harvest now, decrypt later": a backup copied today could be decrypted by a future quantum computer). See **Key rotation 2026-12-10** below for the older bundles. The pair was chosen because:

* age replaces the previous OpenSSL-based hybrid encryption, system updates can silently change OpenSSL behavior and defaults, making old backups difficult to decrypt
* minisign was added so a stolen / corrupted backup at the storage layer (TrueNAS / Hetzner) is detectable at restore time, encryption alone proves "an attacker can't read it", not "an attacker hasn't replaced it"

The backup system is designed to be **reproducible**, **self-contained**, **future-proof**, and **tamper-evident**.

## **Design Principles**

* **Self-contained bundles**: Every bundle includes the exact age + minisign binaries (Linux + Windows) used for encryption / signing, and a manifest with checksums. You only need the private key to decrypt and the public minisign key to verify. **No instructions inside** (since 2026-12-11): whoever can change a bundle could change its instructions too, so restores follow [`RESTORE.md`](../RESTORE.md), kept in the repo and with the keys.
* **Public key NOT bundled**: The minisign public key is **deliberately excluded** from each bundle, verifying a signature against a pubkey extracted from the same bundle proves nothing. Verifiers must use an externally-stored, trusted copy. The manifest records the pubkey *string* as a lookup hint for key-rotation scenarios.
* **Pinned binaries**: age and minisign are not installed via `apt`. Specific versions are downloaded from GitHub releases and stored at `/srv/tools/{age,minisign}/<version>/`. System updates cannot silently change the encryption / signing tools.
* **Version control**: Old binaries are never removed. `lib.sh` references specific `AGE_VERSION` and `MINISIGN_VERSION` constants that you update manually after running the corresponding `setup-*.sh`.
* **Public-key only on the server**: The VM only has the recipient public age key (`age1...`) and the minisign **private** key (for signing only, its corresponding public key for verification is stored on every external verifier instead). The age private key is generated on a separate machine and kept offline (three USB sticks, see [Failure modes](#failure-modes-and-recovery)), never on the backup server.
* **Update awareness**: Each backup run checks GitHub for newer age + minisign releases and logs a warning, but never auto-updates.

## **Backup Bundle Structure**

Each daily backup produces a self-contained bundle (on the VM as below; TrueNAS and the Storage Box keep it as `vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz`, the time being the bundle's own, so a second bundle of the same day never replaces the first):

```
vaultwarden-backup-bundle-YYYY-MM-DD.tar.gz
├── vw-data-backup-YYYY-MM-DD.tar.gz.age            # age-encrypted backup archive
├── vw-data-backup-YYYY-MM-DD.tar.gz.age.minisig2   # minisign SLH-DSA signature (.minisig = Ed25519, before 2026-12-10)
├── age                                              # age binary (Linux amd64)
├── age.exe                                          # age binary (Windows amd64)
├── minisign                                         # minisign binary (Linux amd64)
├── minisign.exe                                     # minisign binary (Windows amd64)
└── manifest-YYYY-MM-DD.txt                          # checksums + metadata (information only)
```

The manifest records:
* `timestamp`, backup creation time (UTC)
* `age_version`, pinned age version used (e.g., `v1.4.0`)
* `archive_sha256`, SHA-256 of the encrypted archive
* `age_binary_sha256` / `age_binary_win_sha256`, SHA-256 of the included age binaries
* `recipient_public_key`, the full recipient pubkey (`age1pq1...` since 2026-12-10, `age1...` before)
* `minisign_version`, pinned minisign version used
* `signature_sha256`, SHA-256 of the signature file (`.minisig2`, `.minisig` before 2026-12-10)
* `minisign_binary_sha256` / `minisign_binary_win_sha256`, SHA-256 of the included minisign binaries
* `minisign_pubkey`, the minisign pubkey (RW...) for cross-reference (NOT for verification, see "Design Principles")

## **Replication**

* Daily replication to **TrueNAS (local)** and **Hetzner Storage Box (cloud)** via `truenas-script.sh`, with weekly read-only snapshots of the Storage Box that TrueNAS can't delete ([`../../truenas/README.md`](../../truenas/README.md))
* Restricted SSH user for backup access, limiting exposure
* 90-day retention on TrueNAS and Hetzner; 30-day retention on the source VM

## **Failure modes and recovery**

* **Source VM dies entirely** → restore from any TrueNAS or Hetzner bundle. Need: age private key + minisign pubkey.
* **TrueNAS bundle is corrupt** → use the Hetzner copy (or vice versa). Verify via minisign before trusting.
* **TrueNAS bundle was tampered with** → minisign verification fails at restore, you don't decrypt with a poisoned bundle.
* **age private key lost** → no recovery. The backups are unrecoverable. (This is the core of the threat model: the private key MUST live somewhere off-site and survive the loss of the VM, TrueNAS, AND Hetzner simultaneously. A USB stick in a drawer is the standard answer.) Here the keys live in a VeraCrypt container on **three USB sticks**: one stays with me, and two other people who also use the vault each keep one. Losing a stick, or even two, still leaves a copy.
* **minisign private key (on the VM) lost** → existing backups still verify with the pubkey. New backups can't be signed until you generate a new keypair and update the verifier copy. Old backups remain trustworthy.

## **Key rotation 2026-12-10 (post-quantum)**

* **What changed**: age v1.3.2 → v1.4.0 with a new post-quantum key pair (identity `AGE-SECRET-KEY-PQ-1...`, made on a separate machine, recipient `age1pq1...` in `age-recipient.txt`), minisign 0.12 → 2.0.1 with a new SLH-DSA key pair in `minisign.key` / `minisign.pub` (same file names on the VM, so nothing else had to change; signatures now `.minisig2`).
* **Older bundles** (before 2026-12-10) still need the old X25519 identity and the old Ed25519 public key. Keep both offline until the last old bundle is gone (90 days on TrueNAS and the Storage Box). The manifest's `recipient_public_key=` / `minisign_pubkey=` lines say which keys a bundle needs.
* **Check**: `lib.sh` warns in the backup log when `age-recipient.txt` isn't post-quantum (`age1pq1...`).

---

## 🔑 **Age Key Pair Generation**

The age key pair must be generated on a **separate machine** (not the Vaultwarden VM). The private key should **never** be on the backup server. Use age **v1.4.0 or newer**: from that version `age-keygen` makes a post-quantum key pair by default (identity `AGE-SECRET-KEY-PQ-1...`, recipient `age1pq1...`; on v1.3.x add `-pq`).

1. Download age for your OS from [GitHub releases](https://github.com/FiloSottile/age/releases):
   * **Windows**: `age-v1.4.0-windows-amd64.zip`
   * **macOS**: `age-v1.4.0-darwin-amd64.tar.gz` (or `darwin-arm64` for Apple Silicon)
   * **Linux**: `age-v1.4.0-linux-amd64.tar.gz`

2. Extract and open a terminal in the extracted directory

3. Generate a key pair:

   **Windows**:
   ```
   .\age-keygen.exe -o identity.txt
   ```

   **Linux / macOS**:
   ```bash
   ./age-keygen -o identity.txt
   ```

   This prints the public key (starting with `age1pq1...`, a long line) and saves the full key pair to `identity.txt`. `age-keygen -y identity.txt` prints the public key again later.

4. Copy **only the public key line** (`age1pq1...`) into a file called `age-recipient.txt`

5. Transfer `age-recipient.txt` to the Vaultwarden VM, into `${ROOT_VAULT_DIR}` (which is `/root/vault/`):
   ```
   scp -P <ssh_port> age-recipient.txt user@vm-host:/tmp/
   # then on the VM:
   sudo install -m 600 -o root -g root /tmp/age-recipient.txt /root/vault/age-recipient.txt
   ```

6. Store `identity.txt` securely **offline** (USB drive, encrypted storage, or a separate secure machine). This is the **only** file that can decrypt your backups.

---

## 🔑 **Minisign Key Pair Generation**

Unlike the age key pair, the minisign **private** key must live ON the Vaultwarden VM (so `backup.sh` can sign each bundle unattended). The **public** key should be distributed to every verifier host (workstation, TrueNAS, restore-test machine).

**Since 2026-12-10 (SLH-DSA, minisign 2.0.1)** the key pair is made on the VM itself with the pinned binary, so the private key never travels; losing it only means a new key pair (see the failure modes above). minisign 2.x makes an SLH-DSA pair by default (`-E` would make an Ed25519 one):

```bash
sudo /srv/tools/minisign/2.0.1/minisign -G -W -p /root/vault/minisign.pub -s /root/vault/minisign.key
sudo chmod 600 /root/vault/minisign.key
sudo cat /root/vault/minisign.pub
```

Copy the printed public key to every verifier as the trusted copy (it's not secret). The original procedure below (made on a separate machine, Ed25519, minisign 0.12) still works for an Ed25519 pair:

1. On a clean machine (Windows / macOS / Linux), download minisign for your OS from [GitHub releases](https://github.com/jedisct1/minisign/releases) and extract to a folder NOT in any cloud-synced directory (USB stick is best).

2. Generate a passwordless keypair:

   ```bash
   ./minisign -G -W -p vw-backup.pub -s vw-backup.key
   ```

   The `-W` flag is **load-bearing**, it generates a keypair without a passphrase, required for unattended signing in `backup.sh`. Without `-W`, minisign 0.12+ will prompt for a passphrase and reject empty input.

3. Back up `vw-backup.key` offline (USB stick, paper printout in a safe). Losing it means you can't sign new bundles until you rotate keys; existing signed bundles remain verifiable as long as their pubkey is preserved.

4. Transfer to the VM at `/root/vault/minisign.key` and `/root/vault/minisign.pub`, mode `600 root:root`:

   ```bash
   scp vw-backup.{key,pub} user@vm-host:/tmp/
   # then on the VM:
   sudo mv /tmp/vw-backup.key /root/vault/minisign.key
   sudo mv /tmp/vw-backup.pub /root/vault/minisign.pub
   sudo chown root:root /root/vault/minisign.{key,pub}
   sudo chmod 600 /root/vault/minisign.{key,pub}
   ```

5. Distribute `vw-backup.pub` to every verifier (Windows workstation, TrueNAS, etc). The pubkey is not sensitive; the manifest in each backup bundle records its `RW...` string for cross-reference.

6. Wipe the temporary working directory once both keys are safely placed.

---

## 📦 **`setup-age.sh` Usage**

This script downloads and pins age binaries (Linux + Windows) from GitHub releases into versioned directories. It is used for the initial setup and for downloading newer versions when you choose to update. Old versions are **never** removed.

### **Commands**

```bash
# Download the latest release from GitHub
sudo /root/vault/setups_scripts/setup-age.sh

# Download a specific version
sudo /root/vault/setups_scripts/setup-age.sh v1.4.0
```

If no version is specified, the script queries the [GitHub API](https://api.github.com/repos/FiloSottile/age/releases/latest) to determine the latest release automatically.

### **What It Does**

1. Resolves the target version (from argument or GitHub API)
2. Checks if that version is already downloaded, skips if so
3. Downloads `age-{version}-linux-amd64.tar.gz` and `age-{version}-windows-amd64.zip` from GitHub releases
4. Uses `find` to locate the binaries inside the extracted archives (resilient to upstream changing the internal directory layout)
5. Installs `age`, `age-keygen`, `age.exe`, and `age-keygen.exe` into `/srv/tools/age/{version}/`
6. Computes and stores SHA-256 checksums for all binaries
7. Prints a summary with checksums and a reminder to update `AGE_VERSION` in `lib.sh`

### **Directory Layout**

After running `./setup-age.sh v1.4.0`:

```
/srv/tools/age/
└── v1.4.0/
    ├── age                        # Linux amd64 binary
    ├── age.sha256
    ├── age-keygen
    ├── age-keygen.sha256
    ├── age.exe                    # Windows amd64 binary
    ├── age.exe.sha256
    ├── age-keygen.exe
    └── age-keygen.exe.sha256
```

Multiple versions can coexist side by side, old versions are kept in place so previous backups (which include their exact binary) remain verifiable / decryptable.

### **After Downloading a New Version**

The script only downloads, it does **not** activate the new version automatically. To start using it for backups, manually update the version constant in `lib.sh`:

```bash
AGE_VERSION="v1.4.0"
```

This deliberate step ensures you are always in control of which version encrypts your backups.

---

## 📦 **`setup-minisign.sh` Usage**

Mirror of `setup-age.sh` for minisign. Same flow, same versioned directory layout, same "manually update the constant" finishing step.

```bash
# Download the latest release from GitHub
sudo /root/vault/setups_scripts/setup-minisign.sh

# Download a specific version
sudo /root/vault/setups_scripts/setup-minisign.sh 2.0.1
```

After running, update `MINISIGN_VERSION` in `lib.sh`:

```bash
MINISIGN_VERSION="2.0.1"
```

> **Note**: neither `age` nor `minisign` is added to `PATH`. Callers must use the full `${AGE_BINARY}` / `${MINISIGN_BINARY}` paths (which `lib.sh` builds from `AGE_VERSION` / `MINISIGN_VERSION`). All scripts in `root_scripts/` already do this; humans running either tool by hand need to remember (e.g., `/srv/tools/age/v1.4.0/age -d ...`, `/srv/tools/minisign/2.0.1/minisign -V ...`).

> **Upstream signature verification**: `setup-age.sh` and `setup-minisign.sh` currently trust GitHub's HTTPS only, they do not verify upstream signatures of the downloaded binaries. This is tracked as `ideas.md` #8, the planned approach is `gh attestation verify` (one unified verifier for any GitHub-released artifact, including future tooling we add).

---

## 🔓 **Decrypting a Backup**

**Follow [`RESTORE.md`](../RESTORE.md)**, the trusted runbook (a copy lives with the keys in the VeraCrypt container). Bundles up to 2026-12-10 still carry a `DECRYPT.txt`: don't run commands from it, it came with the bundle. High-level flow:

1. **Extract the outer bundle**, `tar xzf vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz` (the copy from TrueNAS or the Storage Box; on the VM itself it has no `-HHMMSS`)
2. **Check the bundled age and minisign against the official release**: `RESTORE.md` has commands (PowerShell and Linux) that download the exact same versions from GitHub and compare them byte for byte with the bundled binaries, printing `OK` or `MISMATCH`. The checksums inside the bundle can't do this (a swapped binary comes with swapped checksums). `MISMATCH`, or no internet: use your own trusted copies.
3. **Verify the signature** (CRITICAL, do not skip):
   ```bash
   ./minisign -V -p /path/to/your-trusted-minisign.pub -m vw-data-backup-YYYY-MM-DD.tar.gz.age -x vw-data-backup-YYYY-MM-DD.tar.gz.age.minisig2
   ```
   The bundled minisign once step 2 said `OK`, or your own trusted one (SLH-DSA needs 2.0+). Bundles from before 2026-12-10: the old Ed25519 public key and `.minisig`. Expected output: `Signature and comment signature verified`. **Anything else → STOP**, the bundle is compromised or corrupt at the backup destination. Don't decrypt.
4. **(Optional) Verify checksums**, compare against `manifest-YYYY-MM-DD.txt`. Redundant if step 3 passed (the signature covers the encrypted archive cryptographically); useful for older unsigned bundles only.
5. **Decrypt** (the bundled age once step 2 said `OK`, or your own):
   ```bash
   ./age -d -i /path/to/identity.txt -o vw-data-backup-YYYY-MM-DD.tar.gz vw-data-backup-YYYY-MM-DD.tar.gz.age
   ```
6. **Extract the decrypted archive into a fresh sub-directory** so it doesn't dump 60+ files into wherever you're sitting:
   ```bash
   mkdir vw-data-restore-YYYY-MM-DD
   tar xzf vw-data-backup-YYYY-MM-DD.tar.gz -C vw-data-restore-YYYY-MM-DD
   ```

The restored directory contents are what should be placed at `/srv/vw-data/` on a fresh VM (with `vaultwarden:vaultwarden` ownership, mode `750`). Restart the stack with `podman-compose up -d`.

---

## 🔄 **Updating age / minisign**

To update either tool:

1. On the Vaultwarden VM, run the corresponding setup script with no args (downloads latest) or a specific version:
   ```bash
   sudo /root/vault/setups_scripts/setup-age.sh
   sudo /root/vault/setups_scripts/setup-minisign.sh
   ```

2. Update `AGE_VERSION` or `MINISIGN_VERSION` in `lib.sh`.

3. The next nightly `main.sh` run picks up the new version automatically.

The old version remains at `/srv/tools/{age,minisign}/{old-version}/` and is never deleted. Previous backups still include the exact binaries they were encrypted/signed with, so they remain verifiable and decryptable indefinitely.
