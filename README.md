# F7005MV3 FerroOS build

GitHub Actions build of FerroOS firmware for the **ZTE ZXHN F7005MV3** only
(ZX279133, 512 MiB RAM, 256 MiB SPI NAND). Not for G100/G100P or F7005MV.

The workflow clones `Heroicus/ZWRT-G100S-17N3` at a pinned commit, applies
`patch/f7005mv3.patch` (F7005MV3 adaptation: no local Wi-Fi, no FTTR,
wired-Mesh controller via zmeshd with AP signal settings for child nodes),
installs `files/f7005mv3-istoreos-25.12.defconfig` and
`files/95-f7005mv3-defaults`, then builds a sysupgrade image and an
initramfs rescue image and publishes them as a release. The board profile
filters the shared Wi-Fi and FTTR runtimes, and the build fails if the final
package manifest contains a local radio driver or FTTR controller package.

Untested on hardware. Flashing does not repair a U-Boot `bootcmd` that was
overwritten with the bootweb `serve` value; fix that over TTL first.
