#!/usr/bin/env python3
"""Build the C ABI distributions (static archives, plus optional shared core)."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CORE = ["antfarm/package.d", "antfarm/allocation.d", "cabi/source/antfarm/c/core.d",
        "antfarm/actors/actor.d", "antfarm/actors/wave.d", "cabi/source/antfarm/actors/cabi.d",
        "antfarm/actors/private_actor.d", "cabi/source/antfarm/actors/private_cabi.d",
        "cabi/source/antfarm/c/api.d"]
CORE_HEADERS = ("antfarm.h", "antfarm_actors.h", "antfarm_private.h", "antfarm_api.h")


def run(command, **kwargs):
    command = [str(x) for x in command]
    print("==>", subprocess.list2cmdline(command), flush=True)
    return subprocess.run(command, cwd=ROOT, check=True, timeout=180, **kwargs)


def msvc(command, build, **kwargs):
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Microsoft Visual Studio/Installer/vswhere.exe"
    install = subprocess.check_output([str(vswhere), "-latest", "-products", "*",
                                      "-property", "installationPath"], text=True).strip()
    vcvars = Path(install) / "VC/Auxiliary/Build/vcvars64.bat"
    batch = build / "msvc.cmd"
    batch.write_text('@echo off\ncall "' + str(vcvars) + '" >nul\nif errorlevel 1 exit /b 1\n'
                     + subprocess.list2cmdline([str(x) for x in command]) + '\n', encoding="utf-8")
    return run(["cmd.exe", "/d", "/c", batch], **kwargs)


def library(build, name):
    return build / (name + ".lib" if os.name == "nt" else "lib" + name + ".a")


def shared_library(build, name):
    return build / "shared" / (name + ".dll" if os.name == "nt" else "lib" + name + ".so")


def core_exports():
    text = "\n".join((ROOT / "include" / h).read_text(encoding="utf-8") for h in CORE_HEADERS)
    return sorted(set(re.findall(r"^[A-Za-z_][\w\s*]*\b(af_\w+)\(", text, re.M)))


def build_core(compiler, build, audit=False, sanitize=False, debug=False, pic=False):
    build.mkdir(parents=True, exist_ok=True)
    sources = list(CORE)
    flags = ["-g", "-fsanitize=thread", "-d-version=TSan"] if sanitize else []
    if pic and os.name != "nt":
        flags.append("-fPIC" if compiler == "dmd" else "-relocation-model=pic")
    if audit:
        flags.append(("-version=" if compiler == "dmd" else "-d-version=") + "AntfarmWriteAuditHooks")
        flags.append(("-version=" if compiler == "dmd" else "-d-version=") + "AntfarmCActorTestHooks")
        sources.append("tests/cabi/audit.d")
    result = library(build, "antfarm_core")
    # LDC updates an existing archive in place, retaining removed source members.
    result.unlink(missing_ok=True)
    run([compiler, "-betterC", *(["-g"] if debug else ["-O", "-release"]), "-I.", "-Icabi/source", "-lib",
         *flags, *sources, "-of=" + str(result)])
    return result


def build_core_shared(compiler, build, core_archive=None):
    """Build the runtime-free shared core (antfarm_core.dll / libantfarm_core.so).

    Exports only the af_* functions declared in the core headers. No druntime.
    """
    shared_dir = build / "shared"
    shared_dir.mkdir(parents=True, exist_ok=True)
    exports = core_exports()
    target = shared_library(build, "antfarm_core")
    if os.name == "nt":
        archive = core_archive if core_archive is not None else build_core(compiler, build)
        def_file = shared_dir / "antfarm_core.def"
        def_file.write_text("LIBRARY antfarm_core\nEXPORTS\n" +
                            "".join(f"    {sym}\n" for sym in exports), encoding="utf-8")
        implib = shared_dir / "antfarm_core.lib"
        target.unlink(missing_ok=True)
        implib.unlink(missing_ok=True)
        msvc(["link", "/nologo", "/DLL", "/WX", f"/DEF:{def_file}",
              f"/WHOLEARCHIVE:{archive}", f"/OUT:{target}", f"/IMPLIB:{implib}",
              "msvcrt.lib", "legacy_stdio_definitions.lib", "kernel32.lib", "advapi32.lib"],
             shared_dir)
    else:
        pic_dir = shared_dir / "pic"
        archive = build_core(compiler, pic_dir, pic=True)
        ver_file = shared_dir / "antfarm_core.ver"
        ver_file.write_text("{\n  global:\n" + "".join(f"    {sym};\n" for sym in exports) +
                            "  local:\n    *;\n};\n", encoding="utf-8")
        target.unlink(missing_ok=True)
        run([os.environ.get("CC", "cc"), "-shared",
             "-Wl,--whole-archive", archive, "-Wl,--no-whole-archive",
             f"-Wl,--version-script={ver_file}", "-pthread", "-o", target])
    return target


def build_runtime(compiler, build):
    sources = ["cabi/source/antfarm/c/runtime.d", "cabi/source/antfarm/c/forkjoin.d", "cabi/source/antfarm/c/groups.d",
               "cabi/source/antfarm/c/api_runtime.d", "antfarm/templates.d", "antfarm/parallel.d",
               "antfarm/actors/package.d"]
    sources += [str(p.relative_to(ROOT)) for p in sorted((ROOT / "threadpool/source").rglob("*.d"))]
    sources += [str(p.relative_to(ROOT)) for p in sorted((ROOT / "forkjoin/source").rglob("*.d"))]
    result = library(build, "antfarm_runtime")
    result.unlink(missing_ok=True)
    run([compiler, "-O", "-release", "-op", "-I.", "-Icabi/source", "-Ithreadpool/source",
         "-Iforkjoin/source", "-lib", *sources, "-of=" + str(result)])
    return result


def library_version():
    match = re.search(r'AF_LIBRARY_VERSION\s*=\s*"([^"]+)"',
                      (ROOT / "cabi/source/antfarm/c/core.d").read_text(encoding="utf-8"))
    return match.group(1) if match else "0.0.0"


def find_d_runtime_libs(compiler):
    """Locate the D compiler's static runtime/Phobos libraries for native linking."""
    exe = shutil.which(compiler)
    prefix = Path(exe).resolve().parent.parent if exe else None
    candidates = []
    if prefix is not None:
        candidates.extend([prefix / "lib64", prefix / "lib", prefix.parent / "lib64", prefix.parent / "lib"])
    if os.name != "nt":
        candidates.extend([Path("/usr/lib/x86_64-linux-gnu"), Path("/usr/lib64"), Path("/usr/lib")])
    if os.name == "nt":
        names = ("phobos2-ldc.lib", "druntime-ldc.lib") if compiler == "ldc2" else ("phobos64.lib",)
    else:
        names = ("libphobos2-ldc.a", "libdruntime-ldc.a") if compiler == "ldc2" else ("libphobos2.a",)
    for directory in candidates:
        if all((directory / name).is_file() for name in names):
            return directory, [directory / name for name in names]
    return None, []


def cmake_path(path):
    return str(path).replace("\\", "/")


def pc_quote(path):
    text = cmake_path(path)
    return f'"{text}"' if " " in text else text


def emit_link_metadata(compiler, build, include_runtime=False, include_shared=False):
    """Emit pkg-config, CMake targets, and native link instructions beside the archives."""
    version = library_version()
    include_dir = ROOT / "include"
    core_lib = library(build, "antfarm_core")
    runtime_lib = library(build, "antfarm_runtime")
    shared_core = shared_library(build, "antfarm_core")
    shared_implib = build / "shared" / "antfarm_core.lib"
    d_lib_dir, d_libs = find_d_runtime_libs(compiler) if include_runtime else (None, [])

    # 1. pkg-config files
    if os.name == "nt":
        core_sys = "legacy_stdio_definitions.lib kernel32.lib advapi32.lib"
    else:
        core_sys = "-lpthread"
    (build / "antfarm-core.pc").write_text(
        f"Name: antfarm-core\n"
        f"Description: Ant Farm runtime-free C ABI core\n"
        f"Version: {version}\n"
        f"Cflags: -I{pc_quote(include_dir)}\n"
        f"Libs: {pc_quote(core_lib)} {core_sys}\n",
        encoding="utf-8",
    )
    if include_runtime:
        if os.name == "nt":
            d_flags = " ".join(pc_quote(p) for p in d_libs)
            rt_sys = "legacy_stdio_definitions.lib kernel32.lib advapi32.lib"
        else:
            d_flags = " ".join(pc_quote(p) for p in d_libs)
            rt_sys = "-lpthread -lrt -latomic -lm -ldl"
        libs_line = " ".join(x for x in (pc_quote(runtime_lib), pc_quote(core_lib), d_flags, rt_sys) if x)
        (build / "antfarm.pc").write_text(
            f"Name: antfarm\n"
            f"Description: Ant Farm C ABI core and optional worker-pool runtime\n"
            f"Version: {version}\n"
            f"Cflags: -I{pc_quote(include_dir)}\n"
            f"Libs: {libs_line}\n",
            encoding="utf-8",
        )

    # 2. CMake config file (imported targets antfarm::core and optional antfarm::runtime)
    cmake_lines = [
        f"# Generated by scripts/build-c-abi.py ({compiler}, {version})",
        "if(NOT TARGET antfarm::core)",
        "  add_library(antfarm::core STATIC IMPORTED)",
        "  set_target_properties(antfarm::core PROPERTIES",
        f'    IMPORTED_LOCATION "{cmake_path(core_lib)}"',
        f'    INTERFACE_INCLUDE_DIRECTORIES "{cmake_path(include_dir)}")',
    ]
    if os.name == "nt":
        cmake_lines.append('  set_property(TARGET antfarm::core APPEND PROPERTY INTERFACE_LINK_LIBRARIES legacy_stdio_definitions kernel32 advapi32)')
    else:
        cmake_lines.append("  find_package(Threads REQUIRED)")
        cmake_lines.append("  set_property(TARGET antfarm::core APPEND PROPERTY INTERFACE_LINK_LIBRARIES Threads::Threads)")
    cmake_lines.append("endif()")
    if include_runtime:
        cmake_lines.extend([
            "if(NOT TARGET antfarm::runtime)",
            "  add_library(antfarm::runtime STATIC IMPORTED)",
            "  set_target_properties(antfarm::runtime PROPERTIES",
            f'    IMPORTED_LOCATION "{cmake_path(runtime_lib)}"',
            f'    INTERFACE_INCLUDE_DIRECTORIES "{cmake_path(include_dir)}")',
        ])
        extra = ['"antfarm::core"'] + [f'"{cmake_path(p)}"' for p in d_libs]
        if os.name != "nt":
            extra.extend(["rt", "atomic", "m", "dl"])
        cmake_lines.append(f"  target_link_libraries(antfarm::runtime INTERFACE {' '.join(extra)})")
        cmake_lines.append("endif()")
    if include_shared:
        cmake_lines.extend([
            "if(NOT TARGET antfarm::core_shared)",
            "  add_library(antfarm::core_shared SHARED IMPORTED)",
            "  set_target_properties(antfarm::core_shared PROPERTIES",
            f'    IMPORTED_LOCATION "{cmake_path(shared_core)}"',
            *( [f'    IMPORTED_IMPLIB "{cmake_path(shared_implib)}"'] if os.name == "nt" else [] ),
            f'    INTERFACE_INCLUDE_DIRECTORIES "{cmake_path(include_dir)}")',
            "endif()",
        ])
    (build / "antfarm-config.cmake").write_text("\n".join(cmake_lines) + "\n", encoding="utf-8")

    # 3. Human- and script-readable native link summary
    summary = [f"Ant Farm C ABI {version} ({compiler}) -> {build}", ""]
    if os.name == "nt":
        summary.extend([
            "Core-only (no D runtime; works with /MD or /MT, C or C++):",
            f'  cl /I"{include_dir}" your_app.c /link "{core_lib}" legacy_stdio_definitions.lib kernel32.lib advapi32.lib',
        ])
        if include_runtime:
            d_list = " ".join(f'"{p}"' for p in d_libs) if d_libs else "<druntime/phobos libs>"
            crt_note = " -mscrtlib=msvcrt" if compiler == "ldc2" else ""
            summary.extend([
                "",
                "Runtime via plain native linker (no D driver needed; matches your /MD or /MT CRT):",
                f'  cl /MD /I"{include_dir}" /c your_app.c /Fo:your_app.obj',
                f'  link your_app.obj "{runtime_lib}" "{core_lib}" {d_list} legacy_stdio_definitions.lib kernel32.lib advapi32.lib /OUT:your_app.exe',
                "",
                f"Runtime via {compiler} driver (use{crt_note or ' matching CRT'} when compiling C/C++ with /MD):",
                f'  {compiler}{crt_note} your_app.obj "{runtime_lib}" "{core_lib}" kernel32.lib advapi32.lib -of=your_app.exe',
            ])
    else:
        summary.extend([
            "Core-only (no D runtime):",
            f'  cc -std=c11 -I"{include_dir}" your_app.c "{core_lib}" -pthread -o your_app',
        ])
        if include_runtime:
            d_list = " ".join(f'"{p}"' for p in d_libs) if d_libs else "<druntime/phobos libs>"
            summary.extend([
                "",
                "Runtime via plain native linker (no D driver needed):",
                f'  cc -std=c11 -I"{include_dir}" your_app.c "{runtime_lib}" "{core_lib}" {d_list} -lpthread -lrt -latomic -lm -ldl -o your_app',
                "",
                f"Runtime via {compiler} driver:",
                f'  cc -std=c11 -I"{include_dir}" -c your_app.c -o your_app.o',
                f'  {compiler} your_app.o "{runtime_lib}" "{core_lib}" -L-lpthread -L-lrt -L-latomic -of=your_app',
            ])
    if include_shared:
        summary.extend([
            "",
            "Shared core (runtime-free; for Python ctypes, Go cgo, dlopen/LoadLibrary):",
            f"  DLL/SO: {shared_core}",
            *( [f"  Import lib: {shared_implib}"] if os.name == "nt" else [] ),
            f'  Python: ctypes.CDLL(r"{shared_core}")' if os.name == "nt" else f'  Python: ctypes.CDLL("{shared_core}")',
            f'  Go cgo: #cgo CFLAGS: -I{cmake_path(include_dir)}',
            f'          #cgo LDFLAGS: -L{cmake_path(shared_core.parent)} -lantfarm_core' +
            ("" if os.name == "nt" else f" -Wl,-rpath,{cmake_path(shared_core.parent)}"),
        ])
    summary.extend([
        "",
        "CMake:",
        f'  list(APPEND CMAKE_PREFIX_PATH "{cmake_path(build)}")',
        "  find_package(antfarm REQUIRED)",
        f'  target_link_libraries(your_app PRIVATE {"antfarm::runtime" if include_runtime else "antfarm::core"})',
    ])
    text = "\n".join(summary) + "\n"
    (build / "antfarm-link.txt").write_text(text, encoding="utf-8")
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", choices=("ldc2", "dmd"), default="ldc2")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--runtime", action="store_true", help="also build the optional non-Fiber runtime archive")
    parser.add_argument("--shared", action="store_true",
                        help="also build the runtime-free shared core (antfarm_core.dll / libantfarm_core.so)")
    args = parser.parse_args()
    if args.shared and args.runtime:
        parser.error("--shared builds the runtime-free core only (omit --runtime)")
    build = (args.output or ROOT / ".build" / ("c-abi-" + args.compiler + "-" + os.name)).resolve()
    core = build_core(args.compiler, build)
    print(core, flush=True)
    if args.runtime:
        print(build_runtime(args.compiler, build), flush=True)
    if args.shared:
        print(build_core_shared(args.compiler, build, core_archive=core), flush=True)
    print(emit_link_metadata(args.compiler, build, include_runtime=args.runtime, include_shared=args.shared),
          end="", flush=True)


if __name__ == "__main__":
    main()
