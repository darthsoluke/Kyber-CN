# Building KYBER

## KyberCN Win64 installer (RC6)

Use a recursive checkout of the RC6 tag. Apply the two release patches once
to the pinned Maxima checkouts, not to the main repository:

```powershell
git -C ThirdParty/Maxima apply ../../Launcher/installer/launcher-maxima.patch
git -C CLI/ThirdParty/Maxima apply ../../../Launcher/installer/cli-maxima.patch
```

Use Inno Setup 6.7.1. Place 7-Zip's 7za.exe (23.01) and Microsoft's
vc_redist.x64.exe (14.44) in Launcher/installer before building, as in
the Windows build workflow. Use the Windows toolchain described below.
From the repository root:

```powershell
. ./scripts/use-local-toolchain.ps1
./scripts/package-shipping-windows.cmd
if ($LASTEXITCODE) { throw 'Windows build failed' }
$payload = (Resolve-Path Launcher/build/shipping/windows).Path
$language = Join-Path $env:TEMP 'KyberCN-ChineseSimplified.isl'
Invoke-WebRequest 'https://raw.githubusercontent.com/jrsoftware/issrc/dc47b555e51186bc4652ca88bbba6dfc04435b43/Files/Languages/ChineseSimplified.isl' -OutFile $language
if ((Get-FileHash $language).Hash -ne 'E0B0B350E2245F3C5E65586DFE43D574F6E7F06F2261149ABA284954B3FC9A8D') { throw 'Unexpected language file' }
ISCC.exe "/DPayload=$payload" "/DChineseMessages=$language" Launcher/installer/KyberCN.iss
```

The installer is written to `artifacts/`. Never use a live installation
as the payload: the runtime can contain personal settings and game logs.

## Prerequisites

- Clone the repository with `--recurse-submodules` or run `git submodule --init --recursive`
- Download and install [Protoc](https://github.com/protocolbuffers/protobuf/releases) and ensure `protoc` is in your `PATH`

## Local Workspace Toolchain

On Windows, the repository can use a self-contained local toolchain rooted at
`.toolchains/` instead of user-level SDK directories.

Install or refresh the local toolchain:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\setup-local-toolchain.ps1
```

Activate it in a PowerShell session:

```powershell
. .\scripts\use-local-toolchain.ps1
```

Verify command resolution:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\verify-local-toolchain.ps1
```

This local toolchain provides Flutter/Dart, Go, Rust nightly, Cargo tools,
Protoc, CMake, Ninja, Bazelisk, Git, MSYS2, and libclang/clang-format under
the workspace. MSVC itself is still imported from an existing Visual Studio
installation because the Microsoft C++ toolchain is not practically portable;
no new tools are installed to `C:` by these scripts.

Use `kbazel` instead of `bazel` from PowerShell after activating the local
toolchain. It forwards to Bazelisk and keeps Bazel output under
`Module\.bazel_out`.

------

## Dart/Flutter Projects (Launcher, CLI, Packages)

### Prequisites
- [Flutter](https://flutter.dev) (master channel)
- [Rust](https://rustup.rs) (nightly toolchain)
- [Melos](https://melos.invertase.dev): `dart pub global activate melos`

### Bootstrapping (Required for Launcher & CLI)

Bootstrap the workspace from the repository root:

```bash
melos bootstrap
```

This installs dependencies, generates proto bindings, and runs code generation.

## Launcher (Flutter)

### Generating FFI Bindings

First you need to generate the FFI bindings:
```bash
cd Launcher
dart run tool/ffigen.dart
```

### Run in Debug Mode

From the launcher directory, run:
```bash
flutter run
```

### Build Release Binaries

From the launcher directory, run:
```bash
flutter build <platform>
```

### Building the Installer

To build the installer on Windows, you can use [Inno Setup](https://jrsoftware.org/isinfo.php) with the provided `installer.iss` script located in the `installer` folder.

## CLI (Flutter)

### Building the CLI

```bash
cd CLI
flutter pub get
flutter_rust_bridge_codegen generate
dart build cli bin/kyber_cli.dart
```

This will output the binary to `build/cli/<platform>/bundle/bin/`.

### Using the Built CLI

To run the CLI, make sure to copy the rust library from `build/cli/<platform>/bundle/lib/` next to the binary.

**Important:** Make sure to build Maxima first. Then depending on your platform, copy the following files next to the binary from the Maxima build output:

#### Windows
- `maxima-service.exe`
- `maxima-bootstrap.exe`

#### Linux
- `maxima-bootstrap`

------

## Module (C++)

### Building the KYBER Module

The KYBER Module can only be compiled on Windows, with MSVC.

First, install [bazelisk](https://github.com/bazelbuild/bazelisk/releases/download/v1.25.0/bazelisk-windows-amd64.exe) and drop it into your `PATH` as `bazel.exe`.

There is a bug with the gRPC client version we're using in combination with Bazel's long build paths, which makes some build paths extend past the legacy Windows path limit. To work around this, make a folder named `bz` at the root of your drive. We'll be using this folder to store bazel's intermediary files.

Ensure you have [MSYS2](https://www.msys2.org/) installed to `C:\msys64`.

Run `bazel --output_user_root="C:\bz" build --config=release Kyber`. This will take a while. Once it's done, you should have `Module/bazel-bin/Kyber.dll`. You may alternatively run the `build.bat` file in the root by running `.\build.bat` and modifying the path to the correct drive.

**Important:** The module requires the `--config=release` flag. Building without it (i.e., in debug mode) will lead to crashes.

### Using the Built Module

Once built, copy `Module/bazel-bin/Kyber.dll` to `C:/ProgramData/Kyber/Module/Kyber.dll` to test your changes with the Launcher or CLI.

### Code Completion

The KYBER module is primarily developed using Visual Studio Code with the clangd extension. `compile_commands.json` can be generated by running `clangd/refresh.bat` while inside the `Module` folder.

------

## API (Go)

Requires Go 1.24+ and protoc with Go plugins:

```bash
go install google.golang.org/protobuf/cmd/protoc-gen-go@latest
go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@latest
```

Build:

Linux:
```bash
cd API
./scripts/gen-proto.sh
go build -o kyber-api ./cmd/server
```

Windows:
```bash
cd API
scripts\gen-proto.bat
go build -o kyber-api.exe ./cmd/server
```

------

## Proxy (Rust)

Requires Rust nightly and protoc.

```bash
cd Proxy
cargo build --release
```

Output: `target/release/kyber_proxy`
