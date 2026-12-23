# mac-scratch-volume

Coding agents and test runners create and delete temp files all day. On a Mac, that churn breaks Time Machine's fast path, and a backup that should take minutes runs for hours. This repo puts those temp files on their own APFS volume. One script sets it up for Claude Code and Codex.

## Install

```bash
curl -fsSLO https://raw.githubusercontent.com/chsbusch-dot/mac-scratch-volume/main/setup.sh && bash setup.sh
```

The script is one file of plain bash. To read it first (see [Trust and risks](#trust-and-risks)), run the curl part alone, then `bash setup.sh`. It asks for your password once, for the two root-only steps, and a second run changes only what is missing.

Then restart your Claude Code and Codex sessions. Running sessions keep their old temp folder.

## What setup.sh changes

1. Creates an APFS volume named `Scratch` in the startup disk's container, mounted at `/Volumes/Scratch`. It shares free space with your Data volume and mounts by itself at login. It has no password, so FileVault does not cover it. Keep that in mind if your agents write secrets to temp files.
2. Creates `/Volumes/Scratch/tmp` and `/Volumes/Scratch/claude`, each with a Time Machine exclusion.
3. With sudo, excludes the whole volume from Time Machine (`tmutil addexclusion -v`) and turns off Spotlight indexing on it.
4. Adds `CLAUDE_CODE_TMPDIR` and `TMPDIR` to the `env` block of `~/.claude/settings.json`, after saving a dated backup next to it.
5. Appends a `[shell_environment_policy]` table to `~/.codex/config.toml`, setting `TMPDIR` for the commands Codex runs. If your file already has that table, the script leaves the file alone and prints the line to add.
6. Installs the launchd job `local.mac-scratch-clean`. Every day at 04:30, or at the next wake if the Mac slept through it, it deletes Scratch files nobody changed in 7 days. It refuses to delete anything unless `/Volumes/Scratch` is its own mounted volume. The job runs `~/.local/libexec/mac-scratch-clean.sh` and logs to `~/Library/Logs/mac-scratch-clean.log`.

### Volume root permissions

Some tools check every parent of the private temp folder. On a new volume that you own, setup removes group and other write access from the volume root with `chmod go-w`. For example, `0775` becomes `0755` and `0700` stays unchanged.

Setup accepts only a real mount in the startup APFS container owned by you or root. If an existing or remounted volume allows group or other writes, setup stops and leaves the permissions unchanged. Check who needs access before changing a shared volume.

## Trust and risks

Use it at your own risk. The script comes with no warranty, as the MIT license says. Before you run it, make sure your last Time Machine backup finished.

It asks for your password and edits your agent config, so read it first. Each of these limits is in the code for you to check:

- No network access. The `curl` in the install line is the only download.
- sudo runs two commands, `tmutil addexclusion -v` and `mdutil -i off`, both on the Scratch volume. The script refuses to run as root.
- `~/.claude/settings.json` and `~/.codex/config.toml` get a dated backup copy before each edit.
- Setup deletes none of your files. The daily job deletes only under `/Volumes/Scratch/tmp` and `/Volumes/Scratch/claude`, never crosses into another volume, and stops if Scratch is not a mounted volume. Uninstall leaves the volume in place.
- `--check` reports and changes nothing.

Reasons for caution:

- Claude Code, an AI coding agent, wrote the script and its tests for my Mac (an M1 Max on macOS 27.2). The config edits and the cleanup job have automated tests under the system bash 3.2. The full install has run on one more Mac, where `--check` then showed every step in place. Intel Macs and older macOS versions are untested.
- Apple does not document how backupd uses FSEvents. The explanation below comes from Time Machine's logs and the probe, not from Apple.
- A long-running tool that relies on a temp file it has not changed in 7 days loses that file to the cleanup job. Raise `KEEP_DAYS` if your tools work that way.
- Later commits to `main` change what the install line downloads. To run the exact version you reviewed, download from a commit instead: `https://raw.githubusercontent.com/chsbusch-dot/mac-scratch-volume/<commit>/setup.sh`.

## Why a separate volume fixes it

Each Time Machine backup starts by replaying the Data volume's FSEvents history since the previous backup. Excluding `/private/tmp` or `/private/var/folders` from the backup does not shrink that history, because the events are recorded for the whole volume.

When backupd reads the history too slowly, fseventsd drops the stream (`UserDropped` with `MustScanSubDirs` on `/`). The Time Machine log then shows `com.apple.backupd.ErrorDomain Code=306`, and backupd falls back to a snapshot diff of the entire volume. On an M1 Max MacBook Pro with 1.6 TB in use, one such backup ran for 8 hours.

FSEvents keeps a separate history for each volume, so files created on Scratch never enter the Data volume's history. `fsevents-probe.swift` tests this on your own Mac. It creates and deletes 200 files on each volume and counts what each volume's stream reports. On the machine above, the Data stream reported about 400 events from its own files and none from Scratch. The Scratch stream showed the reverse.

## Check it

```bash
bash setup.sh --check
```

Shows each step as `ok` or `todo` and changes nothing. It exits 0 when everything is in place.

```bash
curl -fsSLO https://raw.githubusercontent.com/chsbusch-dot/mac-scratch-volume/main/fsevents-probe.swift && swift fsevents-probe.swift
```

Prints PASS when churn on Scratch stays out of the Data volume's history. It needs the Xcode command line tools.

After a day of backups, compare two counts from the Time Machine log. The first is the number of finished backups, the second the number of dropped history replays, which should stay at 0:

```bash
log show --last 24h --info --predicate 'subsystem == "com.apple.TimeMachine"' > /Volumes/Scratch/tmp/tm.log
grep -c 'Finished backing up' /Volumes/Scratch/tmp/tm.log
grep -c 'Code=306' /Volumes/Scratch/tmp/tm.log
```

## Options

| Command | Effect |
|---|---|
| `bash setup.sh --check` | Report only, also accepted as `--dry-run` |
| `bash setup.sh --uninstall` | Stop the cleanup job and remove the config lines the script added. The volume stays. |
| `bash setup.sh --no-claude` | Leave `~/.claude/settings.json` alone |
| `bash setup.sh --no-codex` | Leave `~/.codex/config.toml` alone |
| `VOLUME_NAME=Temp bash setup.sh` | Use another volume name (default `Scratch`) |
| `KEEP_DAYS=3 bash setup.sh` | Delete temp files after 3 days instead of 7 |

## If the volume goes missing

Claude Code, Codex and their child processes expect the temp folders to exist. If Scratch is not mounted, run `diskutil mount Scratch`. To go back to the system temp folder, run `bash setup.sh --uninstall` and restart the agents.

## Uninstall

`bash setup.sh --uninstall` removes the cleanup job and the lines it added to the Claude Code and Codex config files, with a backup of each file. The volume and its contents stay until you delete them:

```bash
diskutil apfs deleteVolume Scratch
```

## Tested on

macOS 27.2 on Apple silicon, with the macOS system bash 3.2.

## License

MIT
