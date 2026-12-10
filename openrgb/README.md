# OpenRGB device release

The bridge bundles OpenRGB 1.1 from upstream commit
`8e16de27858cf2be6af54a33ce003df74cb9fd3e` with
`controller-policy.patch` applied. Use Qt 6.9.2 and MSVC x64 to build
`OpenRGB.pro`, then run `windeployqt` for the release executable. Package the
matching OpenRGB and Qt dependencies together under `resources/OpenRGB`.

The bridge starts its OpenRGB process with `--skydimo-controller-policy` and a
policy file in the plugin data directory. OpenRGB loads the policy before each
detection pass and destroys excluded controllers before they enter the active
device list. This uses each driver's existing teardown. The bridge retains the
device's row so its switch remains available. The server remains running during
a policy change. Other devices can pause while the detection pass runs.

The policy applies to local controllers registered by OpenRGB's
`DetectionManager`. A detector can still run discovery traffic while scanning.
Devices which share a controller are managed as one unit, and devices without
distinct details reported by OpenRGB cannot be distinguished reliably. The
firmware and driver determine what lighting remains once OpenRGB releases a
controller.

Apply the source patch from the root of a clean checkout of the commit above
with `git apply /path/to/controller-policy.patch`.
