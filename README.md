# fxc-zig

Compile D3D11 shaders with Microsoft's fxc in your Zig build, on Windows, Linux or macOS.

```
zig fetch --save git+https://github.com/marler8997/fxc-zig
```

Pick a name/location to store the Windows SDK URLs for fxc (e.g. `fxc.lock`) and create it as an
empty file. Then see [example/build.zig](example/build.zig) for how to compile a shader and embed it
in your program.

## Choosing a Windows SDK

Run `msvcup list --channel vs18-stable` to list the SDK versions in a channel
([msvcup](https://github.com/marler8997/msvcup) downloads the SDK). These are tested:

- `vs17-release`: `10.0.19041.4`, `10.0.22621.7`, `10.0.26100.15`
- `vs18-stable`: `10.0.26100.18`, `10.0.28000.6`

Commit the lock file. It records the URL and hash of every payload, so every machine gets the same
compiler. The build updates it when `sdk_version` changes.

## Command-line options

`-T` (the target profile), `-Fo` (the output file) and a source file are required. Run `fxc` with no
arguments to list all the options.

They work the same as `fxc.exe`'s, with these differences:

- Options must start with `-`. `fxc.exe` also accepts `/`, but it's ambiguous with an absolute path,
  leading to confusing errors.
- `-MF` is a custom addition. It writes a depfile, which tells `zig build` which files the shader
  includes.
- Only the listed options are supported. For example, there are no assembly listings (`-Fc`), C
  headers (`-Fh`) or stripping (`-Qstrip_debug`).
- Errors, warnings and debug information (`-Zi`) show an included file's path as written in the
  `#include`. `fxc.exe` shows the full path.

## How it works

`fxc.exe` is a command-line wrapper around a DLL, `d3dcompiler_47.dll`, which contains the actual
compiler. This project has its own wrapper, `src/fxc.zig`, that calls the same DLL. The build:

1. Downloads the part of the Windows SDK that contains the DLL.
2. Compiles the wrapper, which is a Windows program.
3. On Linux and macOS, compiles [wibo](https://github.com/marler8997/wibo-zig-build), which can run
   simple Windows programs, and uses it to run the wrapper.

The SDK has a DLL for each architecture, but wibo can only load the 32-bit x86 one. Windows uses
that one too, so that every platform runs the same compiler.

## Limitations

- Linux on ARM isn't supported, and a Mac with Apple silicon needs Rosetta. wibo only runs 32-bit
  x86 programs, and it runs their code directly on the CPU instead of emulating it. The SDK also has
  an ARM64 version of the DLL, but wibo can't load it.
- The `fxc` executable only works on the machine that built it, because it contains absolute paths
  into the Zig cache.
- Shader model 6 and up isn't supported. It requires a different compiler,
  [DXC](https://github.com/microsoft/DirectXShaderCompiler), whose output D3D11 can't load.
