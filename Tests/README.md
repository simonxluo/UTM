# Tests

UTM's automated tests. Each tier runs on its own; none of them touches the VMs or
settings of an installed UTM.

| Folder | Target | What it holds |
|---|---|---|
| `Shared/` | `UTMTests` | XCTest unit tests hosted by the macOS app (`@testable import UTM`), compiled into every app-hosted test bundle |
| `Fixtures/` | `UTMTests` | Resource files the tests load, such as legacy `config.plist` files |
| `macOS/` | `UTMTests` | Tests of macOS-only code such as scripting, compiled only into the macOS-hosted bundle |
| `Shared/` | `UTMTests`, `UTMTests-iOS` | XCTest unit tests hosted by the macOS app, and by the iOS app on a simulator (`@testable import UTM`); every file here is compiled into both bundles |
| `Fixtures/` | `UTMTests`, `UTMTests-iOS` | Resource files the tests load, such as legacy `config.plist` files |
| `UITests/macOS/` | `UTMUITests` | XCUITest flows that launch the macOS app and drive its windows |
| `UITests/iOS/` | `UTMUITests-iOS` | XCUITest flows that launch the iOS app on a simulator and drive its screens |
| `macOS/` | `UTMTests` | Tests only the macOS host can run: the scripting records, unit tests of macOS-only code such as the Apple Virtualization registry, and the VM lifecycle tests that start real QEMU virtual machines in a signed host |
| `Static/` | none | Scripts that check the tree without building it (`sh Tests/Static/run_all.sh`) |

The `Shared/Views/` tests inspect SwiftUI views with
[ViewInspector](https://github.com/nalexn/ViewInspector), a test-only package
pinned to an exact version because its minor releases change the API. Only
`UTMTests` links it, but Xcode resolves packages per project, so every scheme
fetches it once; the committed `Package.resolved` pin keeps that a cached fetch.

## Running the unit tests

The tests are hosted by `UTM.app`, so they need the prebuilt `sysroot-*`
dependencies like any other build:

```sh
./scripts/test_utm.sh                                      # everything
./scripts/test_utm.sh -only-testing:UTMTests/QEMUArgumentFragmentTests
./scripts/test_utm.sh -d "$SCRATCH/dd-tests" -r "$SCRATCH/tests.xcresult"
```

The script builds the host as `com.utmapp.test.UTM` with ad-hoc signing, so it
is a different app from any installed UTM, with its own sandbox container and
defaults, and it uses a separate derived-data path so those overrides never land
in a normal Debug build. Under XCTest the app skips its normal startup
(`Main.runAsTestHost`): no window opens and no VM list is read. Running the
tests from Xcode with the plain macOS scheme does not get this isolation.

The script also builds the host with a dSYM and passes a per-test execution-time
allowance. Without a dSYM, the first failing test after the host is rebuilt takes
minutes to report, because XCTest symbolicates the failure by reading the debug
map of the large `-Onone` host; with a dSYM it reports in seconds. A test that
still stalls is reported as exceeding its allowance instead of blocking the run.

### Optional macOS renderer and native pointer

Use a dedicated, absolute SwiftPM directory for the patched CocoaSpice build.
Start with an empty directory and keep it separate from your normal Xcode
checkout. The scripts verify the pinned revision and stop on local source
changes. If the patch changes, select a fresh directory.

```sh
export UTM_MACOS_SPICE_PACKAGES="$PWD/build/SpicePackages"
./scripts/test_utm.sh -d "$PWD/build/tests-spice" -jobs 2
sh scripts/performance/test-metal-renderer.sh "$UTM_MACOS_SPICE_PACKAGES/checkouts/CocoaSpice"
```

The probe extracts clean sources with Git, then compares them with the
patched renderer using a controlled command queue. An optional second argument
selects a previous patch as the baseline. Snapshot times measure CPU work
and exclude GPU execution and guest frame times.

Keep the variable set for `./scripts/build_utm.sh -k macosx` with your normal
archive options. To try the native pointer, enable it in the VM's display
settings. Captured input continues to use the guest cursor. Unset the variable
to build with the stock dependency and use a separate derived data directory.

## Running the tests on the iOS simulator

The same test files are compiled into `UTMTests-iOS`, hosted by the iOS app on
a simulator, so a rule that differs between platforms (`#if os(macOS)`) is
tested where it applies. The simulator needs `sysroot-iOS_Simulator-arm64`:

```sh
./scripts/test_utm.sh -s                  # the newest runtime's first iPhone simulator
./scripts/test_utm.sh -s "iPhone 17"      # a simulator by name prefix
./scripts/test_utm.sh -s -only-testing:UTMTests-iOS/QEMUArgumentFragmentTests
```

`Tests/Static/check_test_targets.py` fails when a file under `Shared/` or
`Fixtures/` is missing from either bundle, so a test cannot quietly run on one
platform only.

CI runs this bundle on every push and pull request (`Test UTM (iOS Simulator)` in
`.github/workflows/build.yml`), next to the macOS bundle. A release does not run
the tests: the commits it ships were tested by their pull requests and pushes to
`main`, and the version bump it is cut from changes nothing they cover.

The host is built with the test bundle prefix and no code signing; the simulator
keeps its data per app, so nothing of an installed UTM is touched. The script keeps
the simulator build out of Documents, Desktop and Downloads: a simulator app that
opens a file there is held on macOS's privacy prompt, and dyld opens the derived
data paths before XCTest can connect, so the host would hang silently. It also
turns off the simulator diagnostics that xcodebuild collects when a test reports a
runtime issue: on the iOS 27.1 simulator that collection never finishes, and the
run waited ten minutes for it after the tests had passed. Pass
`-collect-test-diagnostics on-failure` to collect them anyway.

## Running the UI tests

The UI tests launch the same test build of the app and click through it, so
they need a logged-in desktop session on the machine that runs them. The
script runs them only when selected (a scheme cannot both skip a bundle and
let `-only-testing` pick it, so in Xcode deselect `UTMUITests` in the test
action before pressing Cmd-U against a Debug app that is not a test build):

```sh
./scripts/test_utm.sh -only-testing:UTMUITests
./scripts/test_utm.sh -s iPad -only-testing:UTMUITests-iOS   # the iOS flows, on an iPad simulator
```

CI does not run them: the macOS flows need a desktop session the runners do not
reliably have, and the flows are slow and timing-sensitive on a shared runner. Run
both suites yourself before opening a pull request that touches UI code
(`/utm-submit` requires it).

Each test starts the app with `-UTMTestReset`, which empties the test build's
defaults and documents, and `-UTMTestMode`, which keeps the release notes, the
server and screenshots out of the way (`Platform/UTMTestSupport.swift`; only a
bundle identifier with the test prefix honours them). Tests find controls by the
identifiers in `Platform/Shared/UTMAccessibilityID.swift`, which is compiled
into the bundle, and only by a visible label where there is no identifier yet.
No test starts a VM.

## Checking the macOS graphics dependencies

The source build in `scripts/build_dependencies.sh` applies the Neptune and
DXMT patches before building the macOS sysroot. A prebuilt sysroot keeps
its original binaries. Rebuild the dependencies, including the render server
that embeds Neptune, to test these changes in UTM. Use dedicated dependency
checkouts at the revisions in `patches/sources`. The preparation step accepts
pristine or already patched trees and refuses conflicting tracked changes.

On a Mac with Xcode and Python 3, run the following from the UTM checkout.
Use a clean virglrenderer tree for the first test, with the directx-native
revision from its `subprojects/directx-native.wrap`.

```sh
python3 -IB scripts/performance/neptune-events.py "$VIRGL_SOURCE" "$DIRECTX_SOURCE"
sh scripts/prepare_macos_graphics.sh "$VIRGL_SOURCE" "$DXMT_SOURCE"
```

For the DXMT comparison, initialize the `include/native/directx` submodule
and keep the unmodified and patched release builds of `libdxmt-native.dylib`
in separate directories. Build the baseline before preparing the sources.

```sh
python3 -IB scripts/performance/test-dxmt-draw.py "$DXMT_SOURCE" "$BASELINE_DIR" "$PATCHED_DIR" --benchmark
python3 -IB scripts/performance/test-dxmt-texture.py "$DXMT_SOURCE" "$BASELINE_DIR" "$PATCHED_DIR"
```

Omit `--benchmark` for just the binding, depth and draw image checks.
The timed run alternates the libraries and reports submission, completion
and caller CPU time separately. The texture test checks pixel readback and
Metal layout flags for initial data and uploads supplied after creation.
On Apple family 9 hardware, noisy single-level RGBA8 inputs can use a
different private texture layout. The first full upload of an unused texture
may allocate a replacement before the initial allocation retires. This
path is limited to dimensions between 512 and 2048 and skips partial updates.
The draw suite also switches between shaders with no arguments, constant
buffers, and sampled textures. Color bands verify that rebinding and clearing
slots changes the resulting pixels.

The Neptune test uses synthetic COM calls to exercise the command decoder
and event references. On Apple Silicon it also checks feedback publication
with a controlled clock, including forced reads, multiple pending entries,
concurrent rings, and fence updates. An idle single ring can probe one
pending four-byte query halfway between regular polls for its first 500 µs.
A failed probe leaves the original polling deadline in place.
The notification test checks that a ring skips waking itself without
clearing an earlier notification. It also verifies peer and worker wakes.
The benchmark reports median thread CPU time in nanoseconds per context
notification for a worker (mode 0), one dispatching ring (mode 1) and a
dispatching ring with a peer (mode 2). These tests run without a VM and
do not measure game FPS.

## Running the VM lifecycle tests

`VMLifecycleTests` creates a disposable aarch64 VM with no drives and no network
(it boots the bundled firmware to its shell in seconds under the hypervisor) and drives
it through the same `UTMQemuVirtualMachine` calls the app makes: start, screenshot,
pause, restart, a forced stop and a kill, a start after the display was removed, the
firmware console on a TCP serial port, a saved state that the next start resumes
(that VM gets a small disk image to keep the state in), and a remote session of the kind
UTM Server starts, which a SPICE client connects to over TLS. Each test deletes its VM.
The host must be signed with a development identity so
that its app group and the helpers' hypervisor entitlement are valid, and it uses a
bundle prefix of its own (`com.utmapp.test.vm`) so that it never shares a container
with the unsigned unit-test host; start it from a desktop session:

```sh
./scripts/test_utm.sh -v        # needs DEVELOPMENT_TEAM in CodeSigning.xcconfig
```

The script builds the tests first, then signs `QEMULauncher` and `QEMURenderServer`
again without the two sandbox exceptions Xcode adds to every sandboxed product of a
test build (they inherit the helper's sandbox, and a process that inherits a sandbox
is trapped at launch if it carries any other sandbox exception), re-seals the helper
and the host, and runs the tests without building.
In any other host, every test of the class skips. An installed UTM and its VMs are
not touched, and a test that fails kills and deletes its own VM. These tests are not
part of the CI workflow on pull requests.

## Writing tests

- Name a test after the bug it would have caught, with the fix's commit hash as a
  suffix (`testSingleUrlArgumentIsNotEscaped_a2552606`), when you have shown that
  the test fails with that commit reverted. Cite the commit in a comment otherwise.
- Keep tests free of host state: writes go only to the test host's own container
  and to `FileManager.default.temporaryDirectory`, and a test resets what it
  touched (`TestStorage` does this for the VM list and registry). No running VMs.
- Put fixtures under `Fixtures/` and load them from `Bundle(for: Self.self)`.
- `Fixtures/expected/*.argv` are whole macOS QEMU command lines of a few canonical
  configurations, one argument per line, compared by `QemuArgumentGoldenTests`
  with the resources path and per-drive identifiers masked. When a change to
  the generator is intended, record them again with
  `TEST_RUNNER_UTM_RECORD_GOLDENS=1 ./scripts/test_utm.sh -only-testing:UTMTests/QemuArgumentGoldenTests`,
  copy the files the skipped tests name into `Fixtures/expected/`, and review the diff.
- Name a regression test after the bug it would have caught, with the fix's commit
  hash as a suffix (`testSingleUrlArgumentIsNotEscaped_a2552606`), when you have
  shown that the test fails with that commit reverted. Cite the commit in a comment
  otherwise. A test of current behaviour that no fix motivated is named after the
  behaviour.
- Keep tests free of host state: no `UserDefaults.standard` writes, no files
  outside `FileManager.default.temporaryDirectory`, no running VMs.
- Put fixtures under `Fixtures/` and load them from `Bundle(for: Self.self)`.

## SwiftUI views

ViewInspector reads a view's `body` without hosting it. Three things it can do
in this project, each shown by a test under `Shared/Views/`:

- A view driven by `@Binding` or `@ObservedObject` is inspected synchronously
  from a binding the test owns (`VMConfigDriveCreateViewTests`). `tap()` on a
  toggle changes the binding but does not run `onChange`; call
  `callOnChange(newValue:)` on the view the modifier is attached to.
- A view that reads an `@EnvironmentObject` is inspected synchronously after
  `.environmentObject(object)`; no hosting and no hook in the view is needed
  (`BusyOverlayTests`).
- A legacy `.alert(item:content:)` that returns an `Alert` cannot be opened by
  ViewInspector. Use `.utmAlert(item:content:)` from `Platform/Shared/UTMAlert.swift`
  instead; it is the same modifier wrapped so that the test target can open the
  alert and read its title and buttons.

Use `find(...)` queries rather than positional chains, because SwiftUI wraps
some children in an implicit `AnyView`, and pass `containing:` when a view has
more than one control of a type.
