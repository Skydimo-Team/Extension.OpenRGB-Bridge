# Managed OpenRGB build

The Windows bridge bundles OpenRGB 1.0rc3.1 from upstream commit
`5e81e26fcc65d3dacfb76b0a30ec0142ec7bb131` with
`device-probe-policy.patch` applied. Use a clean checkout of that
commit, apply the patch with `git apply`, then build `OpenRGB.pro`
with Qt 5.15 and MSVC x64. The release executable and matching
runtime dependencies go in `resources/OpenRGB`.

The patch is active only when the OpenRGB configuration directory
contains `SkydimoProbePolicy.json`. It records the probe responsible
for each controller in `SkydimoProbes.json` and consults the exclusion
policy before running hardware probes. USB HID probes are keyed by
device interface path. Other probes use the detector and, where
available, the bus name. The Lua bridge restarts its own process when
it changes a hardware exclusion.

When a probe creates several controllers, the bridge excludes the
whole probe once every known member is disabled. While any member
remains enabled, individual disabled members receive no bridge writes
and the bridge warns that OpenRGB cannot release them independently.
