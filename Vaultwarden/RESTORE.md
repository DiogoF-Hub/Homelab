# Restoring a Vaultwarden backup bundle

The trusted runbook for opening a nightly backup bundle: verify, decrypt, extract. Keep a copy of this file **with the keys** (VeraCrypt container), next to the copy in the repo.

**Why the instructions aren't in the bundle:** the bundle travels to TrueNAS and the Storage Box, so anyone who can change the bundle could also change instructions inside it, and you'd run them before the signature check has proven anything. So since 2026-12-11 bundles carry no instructions at all; bundles up to 2026-12-10 still have a `DECRYPT.txt`: don't run commands from it. Run commands only from this file.

**The rule:** put the bundle and the two keys in one folder, and open the terminal **in that folder**. Step 0 lists the files there with numbers and asks which one is which; nothing is guessed. Every later command builds on those answers, so from then on it's copy, paste, check, next. The commands never contain a hash or a file name taken from the bundle.

**The one thing read from the bundle: the two versions.** The manifest says which age and minisign versions made the bundle, and Step 1 downloads exactly those from GitHub to compare the bundled binaries. The manifest is treated as untrusted (it travels with the bundle like everything else), so a poisoned manifest can't do anything:

* Only a line that is exactly `age_version=v<digits>.<digits>.<digits>` or `minisign_version=<digits>.<digits>[.<digits>]` counts, checked with plain ASCII digits (`[0-9]`, not `\d`, which in PowerShell also accepts other scripts' digits). Anything else (an extra character, a space, a command tacked on) is ignored as if the line wasn't there.
* So the only thing that can reach a command is a short string of digits, dots and one `v`. It is only ever used inside a fixed GitHub address (`github.com/FiloSottile/age/...`, `github.com/jedisct1/minisign/...`); the manifest is never run, dot-sourced or passed to a shell.
* Step 0 shows the version and waits for Enter, or for one you type instead (same check).
* The worst a poisoned manifest can do is name a **different official** version. The bundled binary must then still match that official release byte for byte, so a swapped binary still gives MISMATCH. If the version shown isn't what the VM runs (it's in the nightly report and in `lib.sh`), type the right one.

Nothing else from the manifest (checksums, key id) is used.

---

## What you need

One folder (the "starting folder") with:

| File | What it is |
|---|---|
| the bundle | `vaultwarden-backup-bundle-YYYY-MM-DD-HHMMSS.tar.gz` from TrueNAS or the Storage Box (`...-YYYY-MM-DD.tar.gz` on the VM) |
| `identity-pq-2026-12.txt` | age identity (private key, `AGE-SECRET-KEY-PQ-1...`) for bundles from 2026-12-10 on, from the VeraCrypt container |
| `minisign-slhdsa-2026-12.pub` | minisign public key (SLH-DSA) the VM signs with since 2026-12-10, from the VeraCrypt container |

Nothing else goes in that folder, so the numbered list in Step 0 stays short and clear.

**Every step only runs if the one before it passed.** Step 1 always tests the bundle's own binaries against the official release; a MISMATCH leaves them unset, so Steps 2 and 3 refuse to run. Step 3 only decrypts after Step 2 has verified the signature. A STOP line anywhere means: stop there, the bundle may have been changed.

The restore happens in a new sub-folder, `restore-YYYY-MM-DD`; Step 5 deletes it. If the keys were copied out of VeraCrypt into the starting folder, Step 5 also has a line to delete those copies.

For bundles from **before 2026-12-10**: the old X25519 age identity and the old Ed25519 minisign public key (`.minisig` instead of `.minisig2`), see [Older bundles](#older-bundles-before-2026-12-10).

A bundle contains:

```
vw-data-backup-YYYY-MM-DD.tar.gz.age            # the encrypted backup
vw-data-backup-YYYY-MM-DD.tar.gz.age.minisig2   # its signature
age, age.exe, minisign, minisign.exe            # Linux + Windows binaries
manifest-YYYY-MM-DD.txt                         # information only (versions, checksums, which signing key)
```

---

## Windows (PowerShell)

Open PowerShell in the starting folder (in Explorer: right-click inside the folder, "Open in Terminal"). Paste each block on its own.

**Keep this PowerShell window open until Step 5**: the answers only live in it. If it gets closed, open a new one **in the starting folder** and paste the question block again (it goes back into the restore folder by itself), then the versions block; don't unpack a second time.

### 0. Answer the questions, then unpack

The question block is wrapped in `. { }` so the paste runs as a single command: without that, PowerShell could take the block's own next lines as the answer to a question. `. { }` also keeps the answers as variables in this window.

```powershell
. {
    # 1. The files in this folder, numbered
    $Host.UI.RawUI.FlushInputBuffer()   # extra pasted lines can't become answers
    $start = (Get-Location).Path
    $files = @(Get-ChildItem -LiteralPath $start -File | Sort-Object -Property Name)
    for ($i = 0; $i -lt $files.Count; $i++) {
        Write-Host ('{0,3}  {1}' -f ($i + 1), $files[$i].Name)
    }

    # 2. Ask for a number until it is one from the list
    function Read-FileNumber {
        param([string]$Question, [object[]]$List)
        while ($true) {
            $answer = (Read-Host -Prompt $Question).Trim()
            $number = 0
            if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $List.Count) {
                return $List[$number - 1].FullName
            }
            Write-Host "Type a number from 1 to $($List.Count)"
        }
    }

    # 3. The four questions
    $bundle    = Read-FileNumber -Question '1/4 Which number is the backup bundle' -List $files
    $identity  = Read-FileNumber -Question '2/4 Which number is the age identity (private key)' -List $files
    $publicKey = Read-FileNumber -Question '3/4 Which number is the minisign public key' -List $files
    $date = ''
    while ($date -notmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') {
        $date = (Read-Host -Prompt '4/4 Archive date, YYYY-MM-DD').Trim()
    }

    # 4. Everything else follows from the answers
    $work    = Join-Path -Path $start -ChildPath "restore-$date"
    $archive = "vw-data-backup-$date.tar.gz.age"

    # 5. Check the picks look like what they should be: every line should say OK, otherwise paste this block again
    $allOk = $true
    if (@($bundle, $identity, $publicKey | Sort-Object -Unique).Count -eq 3) { 'OK three different files' } else { 'WRONG the same file was picked twice'; $allOk = $false }
    if ($bundle -like '*.tar.gz') { 'OK bundle is a .tar.gz' } else { "WRONG bundle: $bundle"; $allOk = $false }
    if (Select-String -LiteralPath $identity -Pattern '^AGE-SECRET-KEY-PQ-1' -Quiet) { 'OK identity holds a post-quantum age key' } else { "WRONG identity: $identity"; $allOk = $false }
    if (Select-String -LiteralPath $publicKey -Pattern '^untrusted comment: minisign2? public key' -Quiet) { 'OK public key is a minisign public key' } else { "WRONG public key: $publicKey"; $allOk = $false }

    # 6. Window was closed and the bundle is already unpacked: go back into the restore folder (only when every check said OK)
    if ($allOk -and (Test-Path -LiteralPath $work -PathType Container)) {
        Set-Location -LiteralPath $work
        "Back in $work (already unpacked, skip the unpack block, paste the versions block)"
    }
}
```

Unpack (once; if `restore-<date>` is left over from an earlier test, do Step 5 first):

```powershell
. {
    # 1. New sub-folder, unpack the bundle into it
    New-Item -ItemType Directory -Path $work -ErrorAction Stop | Out-Null
    Set-Location -LiteralPath $work
    tar -xzf $bundle

    # 2. The archive for the date you gave must be there
    if (Test-Path -LiteralPath $archive -PathType Leaf) { "OK $archive is in the bundle" } else { "NOT FOUND $archive (wrong date or wrong bundle)" }
}
```

Read the two versions from the bundle's manifest (untrusted, see the top of this file), confirm them:

```powershell
. {
    # 1. Only an exact "name=version" line with ASCII digits counts
    $Host.UI.RawUI.FlushInputBuffer()   # extra pasted lines can't become answers
    $agePattern      = '^v[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'
    $minisignPattern = '^[0-9]{1,3}\.[0-9]{1,3}(\.[0-9]{1,3})?$'
    $manifest         = "manifest-$date.txt"
    $manifestAge      = ''
    $manifestMinisign = ''
    if (Test-Path -LiteralPath $manifest -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $manifest) {
            if ($line.StartsWith('age_version=')) {
                $value = $line.Substring('age_version='.Length)
                if ($value -cmatch $agePattern) { $manifestAge = $value }
            }
            if ($line.StartsWith('minisign_version=')) {
                $value = $line.Substring('minisign_version='.Length)
                if ($value -cmatch $minisignPattern) { $manifestMinisign = $value }
            }
        }
    }

    # 2. Enter = take the manifest's value, or type one (same check)
    $ageVersion = ''
    while ($ageVersion -cnotmatch $agePattern) {
        if ($manifestAge -ne '') { $answer = Read-Host -Prompt "age version, the manifest says $manifestAge (Enter = use it, or type one like v1.4.0)" }
        else { $answer = Read-Host -Prompt 'age version not found in the manifest, type it (like v1.4.0)' }
        if ($answer.Trim() -eq '') { $ageVersion = $manifestAge } else { $ageVersion = $answer.Trim() }
    }
    $minisignVersion = ''
    while ($minisignVersion -cnotmatch $minisignPattern) {
        if ($manifestMinisign -ne '') { $answer = Read-Host -Prompt "minisign version, the manifest says $manifestMinisign (Enter = use it, or type one like 2.0.1)" }
        else { $answer = Read-Host -Prompt 'minisign version not found in the manifest, type it (like 2.0.1)' }
        if ($answer.Trim() -eq '') { $minisignVersion = $manifestMinisign } else { $minisignVersion = $answer.Trim() }
    }
    "Using age $ageVersion and minisign $minisignVersion"
}
```

### 1. Test the bundled binaries (always)

The bundle's `age.exe` and `minisign.exe` travelled with the bundle, so they're only used once they're proven byte-for-byte identical to the official release of the versions from Step 0. MISMATCH, or a download that fails, leaves `$age` and `$minisign` empty: Steps 2 and 3 then refuse to run.

```powershell
. {
    # 1. Nothing is trusted until this block says so
    $age      = $null
    $minisign = $null

    # 2. Download the official releases into a temp folder
    $ProgressPreference = 'SilentlyContinue'
    $official = Join-Path -Path $env:TEMP -ChildPath 'vw-official-release'
    Remove-Item -Path $official -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $official | Out-Null
    Invoke-WebRequest -Uri "https://github.com/FiloSottile/age/releases/download/$ageVersion/age-$ageVersion-windows-amd64.zip" -OutFile "$official\age.zip"
    Invoke-WebRequest -Uri "https://github.com/jedisct1/minisign/releases/download/$minisignVersion/minisign-$minisignVersion-win64.zip" -OutFile "$official\minisign.zip"
    Expand-Archive -Path "$official\age.zip" -DestinationPath "$official\age"
    Expand-Archive -Path "$official\minisign.zip" -DestinationPath "$official\minisign"

    # 3. Compare (the minisign zip also holds an ARM build: skip it)
    $officialAge      = (Get-ChildItem -Path "$official\age" -Recurse -Filter age.exe | Select-Object -First 1).FullName
    $officialMinisign = (Get-ChildItem -Path "$official\minisign" -Recurse -Filter minisign.exe | Where-Object { $_.FullName -notlike '*aarch64*' } | Select-Object -First 1).FullName
    $ageOk      = $officialAge -and ((Get-FileHash -LiteralPath .\age.exe).Hash -eq (Get-FileHash -LiteralPath $officialAge).Hash)
    $minisignOk = $officialMinisign -and ((Get-FileHash -LiteralPath .\minisign.exe).Hash -eq (Get-FileHash -LiteralPath $officialMinisign).Hash)
    if ($ageOk) { "OK age.exe is the official $ageVersion" } else { 'MISMATCH age.exe' }
    if ($minisignOk) { "OK minisign.exe is the official $minisignVersion" } else { 'MISMATCH minisign.exe' }

    # 4. Both OK: use them. Otherwise STOP, they stay unset
    if ($ageOk -and $minisignOk) {
        $age      = (Resolve-Path -LiteralPath .\age.exe).Path
        $minisign = (Resolve-Path -LiteralPath .\minisign.exe).Path
        'OK both binaries checked, go on with Step 2'
    }
    else {
        'STOP: a bundled binary is not the official release (or the download failed). Do not run it.'
    }
}
```

### 2. Verify the signature

```powershell
. {
    # 1. Only with the minisign Step 1 approved
    $signatureOk = $false
    if (-not $minisign) { 'STOP: Step 1 did not pass, not verifying'; return }

    # 2. Verify, and show minisign's own output
    $output   = & $minisign -V -p $publicKey -m $archive -x "$archive.minisig2" 2>&1
    $exitCode = $LASTEXITCODE
    $output

    # 3. Both must hold: minisign says valid, and the signed trusted comment names this archive
    #    (an older genuine bundle renamed to look newer fails here)
    $namePattern = 'file:(\S*[/\\])?' + [regex]::Escape($archive) + '(\s|$)'
    $nameOk = ($output -join "`n") -cmatch $namePattern
    if ($exitCode -eq 0 -and $nameOk) {
        $signatureOk = $true
        "OK signature valid and made for $archive, go on with Step 3"
    }
    else {
        'STOP: signature not valid, or not made for this archive. Do not decrypt: the bundle is corrupt or was changed.'
    }
}
```

### 3. Decrypt

```powershell
. {
    # 1. Only after Step 2 verified the signature
    if (-not $signatureOk) { 'STOP: Step 2 did not pass, not decrypting'; return }

    # 2. Decrypt with your private key
    & $age -d -i $identity -o "vw-data-backup-$date.tar.gz" $archive
    if ($LASTEXITCODE -eq 0) { "OK decrypted to vw-data-backup-$date.tar.gz" } else { 'STOP: decryption failed (wrong identity for this bundle?)' }
}
```

### 4. Extract and look

```powershell
New-Item -ItemType Directory -Path "vw-data-restore-$date" | Out-Null
tar -xzf "vw-data-backup-$date.tar.gz" -C "vw-data-restore-$date"
Get-ChildItem -Path "vw-data-restore-$date"
```

Expected: `db.sqlite3` (with `-wal` / `-shm`: the containers are stopped while the archive is built, so they're consistent), `rsa_key.pem`, `config.json`, `attachments`, `sends`, `icon_cache`. Putting it back on a VM: [REBUILD.md](REBUILD.md).

### 5. Clean up

The extracted data is your vault in plaintext, `rsa_key.pem` included (it signs Vaultwarden's login tokens). This deletes the restore sub-folder; the bundle and the keys in the starting folder stay:

```powershell
Set-Location -LiteralPath $start
Remove-Item -LiteralPath $work -Recurse -Force
Remove-Item -Path (Join-Path -Path $env:TEMP -ChildPath 'vw-official-release') -Recurse -Force -ErrorAction SilentlyContinue
```

Only if the keys in the starting folder are **copies** (the originals stay in VeraCrypt):

```powershell
Remove-Item -LiteralPath $identity, $publicKey -WhatIf
```

The preview names the two files; run it again without `-WhatIf` to delete them. Then dismount the VeraCrypt container.

---

## Linux

Same rule: open the terminal in the starting folder, paste each block on its own, keep the terminal open. The `{ }` makes bash read the whole question block before asking anything; `select` prints the numbered list.

```bash
{
    # 0a. The files in this folder, numbered (first throw away any extra pasted lines, so they can't become answers)
    while read -r -t 0.2 _; do :; done
    start="$PWD"
    files=()
    for f in *; do
        [[ -f $f ]] && files+=("$f")
    done

    # The four questions (each one shows the list again; type the number)
    PS3='1/4 Which number is the backup bundle? '
    select bundle in "${files[@]}"; do [[ -n $bundle ]] && break; done
    PS3='2/4 Which number is the age identity (private key)? '
    select identity in "${files[@]}"; do [[ -n $identity ]] && break; done
    PS3='3/4 Which number is the minisign public key? '
    select pubkey in "${files[@]}"; do [[ -n $pubkey ]] && break; done
    date=''
    until [[ $date =~ ^[0123456789]{4}-[0123456789]{2}-[0123456789]{2}$ ]]; do
        read -r -p '4/4 Archive date, YYYY-MM-DD: ' date
    done

    # Everything else follows from the answers (full paths, so they work from the restore folder)
    bundle="$start/$bundle"
    identity="$start/$identity"
    pubkey="$start/$pubkey"
    work="$start/restore-$date"
    archive="vw-data-backup-$date.tar.gz.age"

    # Check the picks look like what they should be: every line should say OK, otherwise paste this block again
    all_ok=yes
    [[ $bundle != "$identity" && $bundle != "$pubkey" && $identity != "$pubkey" ]] && echo "OK three different files" || { echo "WRONG the same file was picked twice"; all_ok=no; }
    [[ $bundle == *.tar.gz ]] && echo "OK bundle is a .tar.gz" || { echo "WRONG bundle: $bundle"; all_ok=no; }
    grep -q '^AGE-SECRET-KEY-PQ-1' "$identity" && echo "OK identity holds a post-quantum age key" || { echo "WRONG identity: $identity"; all_ok=no; }
    grep -Eq '^untrusted comment: minisign2? public key' "$pubkey" && echo "OK public key is a minisign public key" || { echo "WRONG public key: $pubkey"; all_ok=no; }

    # Terminal was closed and the bundle is already unpacked: go back into the restore folder (only when every check said OK)
    if [[ $all_ok == yes && -d $work ]]; then
        cd "$work" && echo "Back in $work (already unpacked, skip 0b, paste 0c)"
    fi
}
```

```bash
{
    # 0b. Unpack once, into a new sub-folder
    mkdir "$work" && cd "$work" && tar -xzf "$bundle"
    [[ -f $archive ]] && echo "OK $archive is in the bundle" || echo "NOT FOUND $archive (wrong date or wrong bundle)"
}
```

```bash
{
    # 0c. The two versions from the manifest (untrusted): only an exact "name=version" line with ASCII digits counts
    while read -r -t 0.2 _; do :; done
    age_pattern='^v[0123456789]{1,3}\.[0123456789]{1,3}\.[0123456789]{1,3}$'
    minisign_pattern='^[0123456789]{1,3}\.[0123456789]{1,3}(\.[0123456789]{1,3})?$'
    manifest="manifest-$date.txt"
    manifest_age=''
    manifest_minisign=''
    if [[ -f $manifest ]]; then
        while IFS= read -r line; do
            case $line in
                age_version=*)
                    value=${line#age_version=}
                    [[ $value =~ $age_pattern ]] && manifest_age=$value
                    ;;
                minisign_version=*)
                    value=${line#minisign_version=}
                    [[ $value =~ $minisign_pattern ]] && manifest_minisign=$value
                    ;;
            esac
        done < "$manifest"
    fi

    # Enter = take the manifest's value, or type one (same check)
    age_version=''
    until [[ $age_version =~ $age_pattern ]]; do
        if [[ -n $manifest_age ]]; then
            read -r -p "age version, the manifest says $manifest_age (Enter = use it, or type one like v1.4.0): " answer
        else
            read -r -p 'age version not found in the manifest, type it (like v1.4.0): ' answer
        fi
        if [[ -z $answer ]]; then age_version=$manifest_age; else age_version=$answer; fi
    done
    minisign_version=''
    until [[ $minisign_version =~ $minisign_pattern ]]; do
        if [[ -n $manifest_minisign ]]; then
            read -r -p "minisign version, the manifest says $manifest_minisign (Enter = use it, or type one like 2.0.1): " answer
        else
            read -r -p 'minisign version not found in the manifest, type it (like 2.0.1): ' answer
        fi
        if [[ -z $answer ]]; then minisign_version=$manifest_minisign; else minisign_version=$answer; fi
    done
    echo "Using age $age_version and minisign $minisign_version"
}
```

```bash
{
    # 1. Test the bundled binaries (always): nothing is trusted until this block says so
    age_bin=''
    minisign_bin=''
    rm -rf official-release
    mkdir official-release
    curl -fsSL "https://github.com/FiloSottile/age/releases/download/$age_version/age-$age_version-linux-amd64.tar.gz" | tar xz -C official-release
    curl -fsSL "https://github.com/jedisct1/minisign/releases/download/$minisign_version/minisign-$minisign_version-linux.tar.gz" | tar xz -C official-release
    official_age=$(find official-release -type f -name age | head -1)
    official_minisign=$(find official-release -type f -name minisign -not -path '*aarch64*' | head -1)
    age_ok=no
    minisign_ok=no
    [[ -n $official_age ]] && cmp -s age "$official_age" && age_ok=yes
    [[ -n $official_minisign ]] && cmp -s minisign "$official_minisign" && minisign_ok=yes
    [[ $age_ok == yes ]] && echo "OK age is the official $age_version" || echo "MISMATCH age"
    [[ $minisign_ok == yes ]] && echo "OK minisign is the official $minisign_version" || echo "MISMATCH minisign"

    # Both OK: use them. Otherwise STOP, they stay unset (tar may warn about LIBARCHIVE.xattr: harmless)
    if [[ $age_ok == yes && $minisign_ok == yes ]]; then
        chmod +x age minisign
        age_bin="$PWD/age"
        minisign_bin="$PWD/minisign"
        echo "OK both binaries checked, go on with Step 2"
    else
        echo "STOP: a bundled binary is not the official release (or the download failed). Do not run it."
    fi
}
```

```bash
{
    # 2. Verify the signature, only with the minisign Step 1 approved
    signature_ok=no
    if [[ -z $minisign_bin ]]; then
        echo "STOP: Step 1 did not pass, not verifying"
    else
        output=$("$minisign_bin" -V -p "$pubkey" -m "$archive" -x "$archive.minisig2" 2>&1)
        status=$?
        printf '%s\n' "$output"
        # Both must hold: minisign says valid, and the signed trusted comment names this archive
        name_pattern="file:([^[:space:]]*/)?${archive//./\\.}([[:space:]]|\$)"
        if [[ $status -eq 0 ]] && grep -Eq "$name_pattern" <<<"$output"; then
            signature_ok=yes
            echo "OK signature valid and made for $archive, go on with Step 3"
        else
            echo "STOP: signature not valid, or not made for this archive. Do not decrypt."
        fi
    fi
}
```

```bash
{
    # 3. Decrypt, only after Step 2 verified the signature
    if [[ $signature_ok != yes ]]; then
        echo "STOP: Step 2 did not pass, not decrypting"
    else
        "$age_bin" -d -i "$identity" -o "vw-data-backup-$date.tar.gz" "$archive" \
            && echo "OK decrypted to vw-data-backup-$date.tar.gz" \
            || echo "STOP: decryption failed (wrong identity for this bundle?)"
    fi
}
```

```bash
# 4. Extract
mkdir "vw-data-restore-$date" && tar -xzf "vw-data-backup-$date.tar.gz" -C "vw-data-restore-$date"
ls -la "vw-data-restore-$date"
```

```bash
# 5. Clean up the restore sub-folder (your vault in plaintext); the bundle and the keys stay
cd "$start" && rm -rf "$work"
```

macOS: the bundle has no macOS binaries, so Step 1 can't test them there; use `age` and `minisign` from Homebrew and run Steps 2 to 4 with them by hand.

---

## Older bundles (before 2026-12-10)

Encrypted to the old X25519 recipient and signed with the old Ed25519 minisign key: use the old identity and the old public key, and `.minisig` instead of `.minisig2` (or leave `-x` out, `.minisig` is minisign's default). The Step 0 identity check looks for a post-quantum key, so it says WRONG for the old identity: expected there, and it then doesn't go back into the restore folder by itself (`Set-Location -LiteralPath $work` / `cd "$work"`). Those bundles carry older binaries (minisign 0.12); Step 0 reads the versions from their manifest the same way (`0.12` passes the minisign check). Keep the old keys until the last old bundle is gone (90 days on TrueNAS and the Storage Box, about 2027-03-10).
