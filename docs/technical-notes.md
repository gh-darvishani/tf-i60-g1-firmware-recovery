# Technical notes — reference TF-i60 G1 profile

The information here describes the one repaired device and the exact fingerprints enforced by the scripts. It is not a vendor specification. Do not use it as a generic GDM7243 flashing recipe.

## Observed partition and boot layout

The reference device reported `mtdparts=gdm7243` with 128 KiB NAND erase blocks. The relevant partition pairs were:

| Component | Bank 1 (inactive initially) | Bank 2 (active initially) | Length |
|---|---|---|---:|
| Kernel | mtd8 `linux` | mtd9 `linux2` | 4 MiB |
| UBI root filesystem | mtd10 `rootfs` | mtd11 `rootfs2` | 30 MiB |
| TK | mtd12 `tk` | mtd13 `tk2` | 5 MiB |

Shared common NVRAM partition: `mtd5` (`cmnnv`, 1 MiB). **Neither a donor NVRAM dump nor the entire shared partition is flashed.** The activation stage nonetheless writes shared metadata through the installed vendor API, which is inherently consequential. Bootloader, environment and other modem calibration/identity partitions are not flash targets in these scripts.

Initially, `/proc/cmdline` contained `ubi.mtd=11,2048`, `active=linux2,rootfs2,tk2`, `bl_ver=0.60`, `checksum=disable`. After activation the script verified Bank 1 from the actual boot arguments; it did not infer success solely from a reboot or an HTTP response.

## Compatibility profile

The exact fingerprints below are compatibility gates. The [reference component package](https://github.com/gh-darvishani/tf-i60-g1-firmware-recovery/releases/download/firmware-components-v1/tf-i60-g1-firmware-components.zip) includes only the kernel and TK images. Supply your own matching authorized rootfs, which is not distributed because it embeds factory security credentials. The collection is not a vendor release or an additional license grant. Raw NAND data may differ by device and wear history even with the same model name.

| Required image file (local, for staging) | Size (bytes) | SHA256 |
|---|---:|---|
| `mtd9` | 4194304 | `c6d4f3a26666db2b422d0fa87060730a32a35fecdfda1c281bb4126ca3d1ab0f` |
| `mtd11` (candidate raw UBI image, not the original active partition) | 31457280 | `22a16bf94b75681e0091154e142c09925cb0aac1465aa4fb216da4cd39998831` |
| `mtd13` | 5242880 | `807fc4eb0f3b8111654baf9cec5a76167d6654b8972dad94e3e674ee74cb52b5` |

Other validated fingerprints:

| Component | SHA256 |
|---|---|
| Reference original active `mtd11` (staging only) | `b4a1bf8821d2807536adfdf439418ccde00dfc76ca14db7c2753613583da6d98` |
| Reconstructed 216-LEB logical rootfs | `31f8e580423c21d1b7ffcb683197787f5510e03fa7fac9e31001069fda01cf14` |
| On-device `/usr/bin/nvutil` | `dc65d8ddb860318a0b9ddb495a40f86134eb97aa2ea783d33a89836a4744fca5` |
| On-device `/lib/libnvm.so` | `e83508ca748e36a89a77b3ef917864142dd105764aa9b7dc15e563cc85025f31` |
| Temporary constructed helper | `5013ca729926882b6cc5d84fd33cbc8f3f26cab64117e2301f631e022dde2893` |

The candidate raw UBI image contains 189 mapped data blocks in the expected volume. Logical geometry: 216 logical eraseblocks × 126976 bytes = 27426816 bytes. The exact logical hash is verified after UBI reconstruction and after writing. Do not copy raw NVRAM or a donor identity partition.

## Why the first attempts failed

1. Two ordinary web-upgrade packages were rejected. A staged rootfs was not equivalent to a bootable bank.
2. A previous vendor rollback request rebooted the device but did not make Bank 1 active. The shared Bank 1 image records were missing magic, length, checksum and size fields.
3. A custom activation tool used the installed native NVRAM API to read the relevant metadata, prepare three new records, and validate both the old and new states. The temporary helper initially failed to build because the code relied on an unsupported/unsuccessful `dd conv=notrunc` path on the old BusyBox system. The successful V2 rebuild used read-only slices of the installed executable plus the original helper code, concatenated into a temporary file, with an exact final SHA256 check. The original executable and library on flash are not replaced.
4. The final activation verified all proposed record bytes by reading them back, performed a controlled reboot, then independently read the active bank on the same MAC-locked modem.

## Safety gates and flow

The Windows scripts bind to the explicitly selected Ethernet IPv4, confirm the expected MAC via ARP and via the authorized root shell, verify the current bank and exact flash geometry, and validate the known hashes. A failed gate stops the run. The staging script uses the UBI volume rather than raw NAND writes for rootfs and verifies the logical image. Kernel/TK are identical to the validated source components in Bank 2. Staging and activation both require separate explicit user confirmation before writes.

The activation script calls the installed native `nv_read`/`nv_write` functions for the firmware-image metadata record group. It first checks all six existing headers, preserves Bank 2 and unrelated record bytes in the proposed update, and recomputes the relevant checksums for the staged Bank 1 image. The temporary helper uses fixed, verified-build-specific ARM PLT offsets and must **never** be reused on a different native library/executable. It runs only after matching the two installed binary fingerprints. The assembly source is included for review; the proprietary installed binaries are not.

Successful boot is verified via the returned shell, not guessed from a temporarily refused connection. The reference modem needed roughly a minute to return. The activation script may fail closed on different hardware or slightly different firmware, even when the candidate image appears similar. There is no guaranteed rollback after an unsuccessful shared-metadata write.

## Evidence from the reference run (redacted)

```text
Temporary executable verified: exact expected SHA256.
Native metadata read confirms three missing image headers; original Bank 2 headers valid.
Bank 1 boot records written and verified through native API.
Rebooting only the identified target modem. Waiting up to 5 minutes for Telnet.
SUCCESS: Bank 1 is active. Verify modem service in the UI.
Exit code: 0
```

Web UI following reboot: `LTE Status: Connected`, operator `MobinNet`, band `3`, WAN IP assigned, and nonzero DL/UL traffic. The reference run’s private MAC, IP assignment, Wi-Fi password, SIM identity and common-NVRAM dump are not published. The two release images match the required reference profile; the required local rootfs contains legacy factory-shared security defaults, so it must not be trusted for internet-exposed management. This evidence concerns the original tested device, not a second-unit validation of the repackaged scripts.
