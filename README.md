# TF-i60 G1 firmware recovery (dual bank)

[راهنمای کامل فارسی](README.fa.md) · [Technical notes](docs/technical-notes.md)

A device-specific Windows/Telnet recovery procedure for an MTN Irancell **TF-i60 G1** using its existing dual-bank GCT GDM7243 firmware layout. On the reference device, a firmware image had been staged on Bank 1, but normal web upgrades or rollback did not activate it. The working procedure registered the missing image headers through the installed vendor library, rebooted into Bank 1, and the modem subsequently connected to MobinNet on LTE Band 3.

> **Not a universal unlock or official firmware.** This is an experimental recovery tool for the exact reference image/build and a modem you own or are authorized to service. A wrong firmware, failed shared-metadata write, or loss of power can render the modem unbootable. Have an independently verified backup and a recovery plan (including UART/qualified service) before proceeding. No automatic backup is taken by these scripts. Do not remove the identity, hash, or partition checks to force compatibility.

## Download the reference firmware components

[Download the reference kernel and TK image package](https://github.com/gh-darvishani/tf-i60-g1-firmware-recovery/releases/download/firmware-components-v1/tf-i60-g1-firmware-components.zip) from GitHub Releases. Extract it alongside the BAT files. It contains `firmware/mtd9`, `firmware/mtd13`, and their SHA256 checksums. **The root filesystem image `mtd11` is required but not publicly distributed** because it contains embedded factory-shared security credentials. Supply your lawfully obtained matching local `mtd11`; its exact fingerprint is in [the compatibility profile](docs/technical-notes.md#compatibility-profile). The offline tool checks all three files.

**Do not install or share donor `mtd5` (common NVRAM).** It can contain device identifiers and credentials. It is not needed for this recovery procedure. Preserve your own device-specific partitions; the activation script updates only the validated image records using the existing native API. The legacy firmware contains shared factory security defaults; use unique local passwords and isolated management access.

## Files

| File | Purpose |
|---|---|
| [`G1_Telnet_Install.bat`](G1_Telnet_Install.bat) | Stage and verify the known firmware on inactive Bank 1; does **not** activate or reboot. |
| [`G1_Bank1_Activate.bat`](G1_Bank1_Activate.bat) | Verify the staged image, register the three missing Bank 1 boot records, and verify the actual bank after reboot. |
| [`config.example.json`](config.example.json) | Explicit target configuration; MAC and source IPv4 intentionally blank. |
| [`tools/check_firmware.py`](tools/check_firmware.py) | Optional offline, read-only check of the required local images and reconstructed UBI logical volume. |
| [`tools/metadata_helper.s`](tools/metadata_helper.s) | Source of the small device-specific ARM helper; no proprietary vendor binary is included. |
| [`docs/technical-notes.md`](docs/technical-notes.md) | Layout, compatibility fingerprints, recovery decisions and observed results. |

## Requirements

- Windows with Windows PowerShell 5.1 and administrator privileges (an isolated wired Ethernet adapter is recommended).
- A TF-i60 G1 with the exact reference firmware/MTD layout, currently booted into Bank 2, and an **already authorized** root maintenance shell on TCP port 23. These scripts do not enable Telnet, exploit a web endpoint, or bypass authentication.
- Stable power; physically isolate the target from other routers, especially any sharing `192.168.1.1`. Telnet is plaintext: use it only on an isolated local link.
- For a fresh staging operation, the exact matching `mtd9` and `mtd13` are available in the component release; supply your own authorized matching `mtd11`. Personal device dumps and shared-NVRAM images are excluded. An already staged and verified image does not require these files for the activation script.

## Quick start

1. Download or clone this repository, then extract the reference component package’s `firmware/` folder beside the BAT files. Read the warnings and [compatibility profile](docs/technical-notes.md) before any writes.
2. Copy `config.example.json` to `config.json` beside the BAT files. Enter the actual router management IPv4, the specific IPv4 assigned to your Windows Ethernet adapter (from `ipconfig`), and the independently verified LAN MAC of the target modem. Do not use a MAC from a different router. The scripts validate the MAC over the selected adapter and again inside the authorized shell.
3. For staging only, add your exact matching local `mtd11` to the `firmware/` directory beside the BAT files (or specify `firmware_dir`). Optional check: `python tools/check_firmware.py firmware`.
4. If Bank 1 was not already staged, run `G1_Telnet_Install.bat` as administrator. Read the checks, enter `STAGE` to explicitly authorize writes to inactive Bank 1, and enter `UPLOAD` only if a fresh transfer is requested and desired. Wait for `STAGE SUCCESS` and exit code 0. Transfer duration varies; the reference Telnet transfer took tens of minutes. Do not interrupt power or launch other flash writers. If you already have the exact staged image, skip this command.
5. Run `G1_Bank1_Activate.bat` as administrator. Only after every validation and warning, type `ACTIVATE` if accepting the shared boot metadata write and reboot. Wait for `SUCCESS: Bank 1 is active` and exit code 0; temporary Telnet refusal during reboot is expected. If checks fail, stop rather than forcing the write.
6. Open the modem panel and verify operator, LTE registration, IP assignment, network traffic, and sustained internet service. The read-only command `cat /proc/cmdline` in the authorized shell should report `ubi.mtd=10,2048` and the Bank 1 active components.

Logs stay in `logs/install/` and `logs/activation/` next to the scripts. They can contain identifying MAC/IP values; redact them before sharing. Local `config.json`, firmware images and logs are ignored by Git.

## What was confirmed, and what was not

- One reference TF-i60 G1 transitioned from Bank 2 to Bank 1 after the native metadata update and verified reboot. MobinNet registration, Band 3, WAN address and nonzero traffic were observed in the web UI.
- The original activation V2 and installer sequence were exercised on that one device. The public packaging adds configurable targeting, a deliberate staging confirmation, an already-staged check, and removes the unsuccessful HTTP rollback attempt. These packaging changes and the offline checks have been reviewed locally; the repackaged scripts have **not** been run against a second modem or different firmware build.
- No guarantee of other operator support, speed, hardware compatibility, stability, or recoverability. Raw partition checksums can vary across nominally identical units; a refusal is intentional. See the [technical notes](docs/technical-notes.md).

This is an independent repair record, not an official Irancell, MobinNet or GCT release. The release contains the reference kernel and TK images with redistribution permission confirmed by the repository owner. The rootfs and shared NVRAM are intentionally not published. No additional license grant is implied for third-party firmware, and a separate open-source license has not been selected for the scripts.
