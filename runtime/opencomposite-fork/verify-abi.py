#!/usr/bin/env python3
"""Compare generated public slots and native virtual calls against Clang's Microsoft ABI."""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source", type=Path, required=True, help="the patched OpenComposite tree")
parser.add_argument("--build", type=Path, required=True, help="its CMake build folder")
parser.add_argument("--llvm-mingw-bin", type=Path, required=True, help="the bin folder of LLVM-MinGW")
arguments = parser.parse_args()
source = arguments.source.resolve()
build = arguments.build.resolve()
bin_dir = arguments.llvm_mingw_bin.resolve()
output = build / "abi"
output.mkdir(exist_ok=True)
(build / "tmp").mkdir(exist_ok=True)
os.environ["TMPDIR"] = str(build / "tmp")
sys.dont_write_bytecode = True
sys.path.insert(0, str(source / "scripts"))
include = source / "OpenVRHeaders"
generated = build / "generated"

from stubs.interface_spec import InterfaceSpec

stub_source = (generated / "stubs.gen.cpp").read_text()
families = re.findall(r'^#include "GVR(\w+)\.gen.h"', stub_source, re.M)
caller = output / "virtual-calls.cpp"
methods = []
with caller.open("w") as f:
    f.write('#include "custom_types.h"\n')
    for family in families:
        spec = InterfaceSpec(source / "OpenOVR/Reimpl", include, generated, family)
        for ver in spec.versions:
            f.write(f'#include "{ver.header_filename()}"\n')
            proxy = ver.proxy_class_name()
            table = re.search(
                rf"void {proxy}::InitPublicInterface\(\) \{{.*?slots\[\] = \{{(.*?)\}};",
                stub_source, re.S,
            )[1]
            entries = re.findall(r">\(&\w+::(\w+)\)>::Call", table)
            assert len(entries) == len(ver.functions), proxy
            for func_index, func in enumerate(ver.functions):
                args = ", " + func.args_str() if func.args else ""
                f.write(
                    f'extern "C" {func.return_type} call_{len(methods)}'
                    f'({ver.namespace()}::{ver.interface()}* self{args}) {{ '
                    f'return self->{func.name}({func.args_names()}); }}\n'
                )
                method = f"{ver.interface_v()}::{func.name}({func.args_str()})"
                # This also checks distinct overload signatures in any generated table.
                member = (
                    f"static_cast<{func.return_type} ({proxy}::*)"
                    f"({', '.join(a.type for a in func.args)})>(&{proxy}::{func.name})"
                )
                slot = next(i for i, line in enumerate(table.strip().splitlines()) if member in line)
                fntable = f"fntable_{ver.varname()}_{ver.version}_impl_{func.name}_{func_index}"
                methods.append((method, proxy, func.name, slot, fntable))


def compile_calls(compiler, flags, stem):
    ir = output / f"{stem}.ll"
    if stem == "msvc":
        # Old Settings headers have nonvirtual inline helpers that mention std::string.
        # Their bodies are never emitted. The interface itself only takes C strings.
        shim = output / "msvc-includes"
        shim.mkdir(exist_ok=True)
        (shim / "string").write_text(
            "#pragma once\nnamespace std { class string { public: string(const char*); "
            "const char* c_str() const; }; }\n"
        )
        flags = [*flags, "-I", str(shim)]

    subprocess.run(
        [str(bin_dir / compiler), *flags, "-std=c++20", "-O1", "-S", "-emit-llvm",
         "-I", str(generated), "-I", str(build), "-I", str(include),
         "-I", str(source / "OpenOVR"), str(caller), "-o", str(ir)],
        check=True,
    )
    calls = {}
    for block in ir.read_text().split("\n}"):
        match = re.search(r"^define [^\n]*? (\w+) @call_(\d+)\(([^\n]*)\)[^\n]* \{\n", block, re.M)
        if match:
            result, index, args = match.groups()
            calls[int(index)] = (result, signature(args), block[match.end():])
    return calls


def signature(args):
    return tuple((arg.split()[0], "sret(" in arg) for arg in args.split(", ") if arg)



def dispatch(body):
    call = re.search(r"\bcall (?:(?:noundef|zeroext|signext|nonnull) )*(\w+) %\d+\((.*)\)", body)
    assert call, body
    result, args = call.groups()
    # No nested comma appears in the sret type attribute.
    abi = signature(args)
    offset = re.search(r"getelementptr inbounds(?: nuw)? i8, ptr %\d+, i64 (\d+)", body)
    return (int(offset[1]) // 8 if offset else 0), result, abi

def compile_adapters():
    commands = json.loads((build / "compile_commands.json").read_text())
    entry = next(item for item in commands if item["file"].endswith("/stubs.gen.cpp"))
    command = shlex.split(entry["command"])
    ir = output / "thunks.ll"
    command[command.index("-c")] = "-S"
    command[command.index("-o") + 1] = str(ir)
    subprocess.run([*command, "-emit-llvm"], cwd=entry["directory"], check=True)
    contents = ir.read_text()
    tables = {}
    for proxy, slots in re.findall(
        r"^@_ZZN\d+(CVR\w+)19InitPublicInterfaceEvE5slots = [^\n]*?\] \[(.*)\]", contents, re.M
    ):
        tables[proxy] = re.findall(r"ptr @([^, ]+)", slots)
    functions = {}
    for block in contents.split("\n}"):
        match = re.search(r"^define [^\n]*? (\w+) @([^ (]+)\(([^\n]*)\)[^\n]* \{\n", block, re.M)
        if match:
            result, name, args = match.groups()
            functions[name] = (result, signature(args), block[match.end():])
    return tables, functions


ms = compile_calls("clang++", ["-target", "x86_64-pc-windows-msvc", "-ffreestanding"], "msvc")
gnu = compile_calls("x86_64-w64-mingw32-clang++", [], "mingw")
tables, functions = compile_adapters()
fntables = {}
for name, function in functions.items():
    match = re.match(r"_ZL(\d+)(fntable_.*)", name)
    if match:
        fntables[match[2][:int(match[1])]] = function
with (output / "interface-abi.tsv").open("w") as report:
    report.write("interface method\tMSVC slot\tMinGW slot\tnative ABI difference\n")
    for index, (method, proxy, func_name, adapter_slot, fntable) in enumerate(methods):
        ms_slot, ms_ret, ms_args = dispatch(ms[index][2])
        gnu_slot, gnu_ret, gnu_args = dispatch(gnu[index][2])
        assert adapter_slot == ms_slot, (method, adapter_slot, ms_slot)

        symbol = tables[proxy][ms_slot]
        # windows.h expands SendMessage for the legacy mailbox proxy.
        compiled_name = "SendMessageA" if proxy == "CVRMailbox_001" and func_name == "SendMessage" else func_name
        assert f"{len(proxy)}{proxy}{len(compiled_name)}{compiled_name}" in symbol, (method, symbol)
        thunk_ret, thunk_args, thunk_body = functions[symbol]
        # MSVC's LLVM sret call is represented as void even though the machine
        # callee returns the result address in RAX.
        aggregate = len(ms_args) > 1 and ms_args[1][1]
        assert thunk_ret == ("ptr" if aggregate else ms_ret), method
        assert thunk_args == tuple((typ, False) for typ, _ in ms_args), method
        if aggregate:
            assert re.search(r"^  ret ptr %1$", thunk_body, re.M), method

        # A FnTable call is a free function, so remove self from the MSVC
        # caller probe's free-function signature. Preserve a leading C sret.
        ms_free_ret, ms_free_args, _ = ms[index]
        self_index = int(bool(ms_free_args[0][1]))
        fn_ret, fn_args, _ = fntables[fntable]
        assert fn_ret == ms_free_ret, method
        assert fn_args == ms_free_args[:self_index] + ms_free_args[self_index + 1:], method

        differences = []
        if ms_slot != gnu_slot:
            differences.append("virtual slot")
        if ms_ret != gnu_ret or ms_args != gnu_args:
            assert aggregate and ms_ret == "void", method
            differences.append("aggregate via RDX" if gnu_ret == "void" else f"aggregate via RDX vs {gnu_ret} in RAX")
        if differences:
            report.write(f"{method}\t{ms_slot}\t{gnu_slot}\t{', '.join(differences)}\n")
print(f"Verified Microsoft slot order and emitted thunk signatures for {len(methods)} methods "
      f"across {len(tables)} versions and {len(families)} interface families.")


def record_layouts(version, host, flags):
    header = output / f"layout-{version}.cpp"
    header.write_text(f'#include "openvr-{version}.h"\n')
    dump = subprocess.check_output(
        [str(bin_dir / host), *flags, "-std=c++20", "-ffreestanding",
         "-I", str(output / "msvc-includes"), "-I", str(include),
         "-Xclang", "-fdump-record-layouts-complete", "-fsyntax-only", str(header)],
        text=True,
    )
    (output / f"layout-{version}-{host}.txt").write_text(dump)
    return {
        match[1]: match[2] for block in dump.split("*** Dumping AST Record Layout")
        if (match := re.search(r"^\s+0 \| (?:struct|union) vr::(\w+)\n(.*)", block, re.S))
    }


versions = ("2.5.1", "2.12.1", "2.12.14", "2.15.6", "2.18.4")
with (output / "record-layouts.tsv").open("w") as report:
    report.write("SDK\trecord\tsize\talignment\tVREvent_t data offset\n")
    for version in versions:
        layouts = record_layouts(version, "clang++", ["-target", "x86_64-pc-windows-msvc"])
        mingw = record_layouts(version, "x86_64-w64-mingw32-clang++", [])
        for name in ("Texture_t", "VREvent_t", "Compositor_FrameTiming", "TrackedDevicePose_t",
                     "VRControllerState001_t", "VREyeTrackingData_t"):
            if name not in layouts:
                continue

            def layout_signature(layout):
                dimensions = re.search(r"\[sizeof=(\d+), (?:dsize=\d+, )?align=(\d+)", layout).groups()
                fields = re.findall(r"^\s*(\d+) \|   (?! )", layout, re.M)
                return (*dimensions, fields)

            size, align, offsets = layout_signature(layouts[name])
            assert (size, align, offsets) == layout_signature(mingw[name]), (version, name)
            data_offset = re.search(r"^\s*(\d+) \|   vr::VREvent_Data_t data$", layouts[name], re.M)
            report.write(f"{version}\t{name}\t{size}\t{align}\t{data_offset[1] if data_offset else ''}\n")
print("Verified Windows record layouts for all five SDK tags.")
