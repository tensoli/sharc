# Working on SHARC

Read [README.md](README.md) for the build requirements, supported Zig subset,
calling convention, file formats and command examples. Run commands from the
repository root with Zig 0.17.1.

## Repository boundaries

Keep the toolchain usable from a single checkout. Use small Zig fixtures for
tests. Keep device-specific firmware, board layouts, download protocols and
hardware access in consuming projects.

| Path | Responsibility |
|---|---|
| [build.zig](build.zig) | Package exports, tool installation and test steps |
| [compiler/build.sh](compiler/build.sh) | Fetch and verify the pinned Zig release, apply the patch and build the compiler |
| [patches/](patches/) | Changes to existing upstream Zig files |
| [compiler/lib/std/](compiler/lib/std/) | SHARC target definition and `std.sharc` intrinsics |
| [compiler/src/codegen/sharc/](compiler/src/codegen/sharc/) | AIR lowering, register and frame handling, instruction selection and scheduling |
| [compiler/src/link/](compiler/src/link/) | Compiler output for raw images and relocatable ELF objects |
| [src/isa/](src/isa/) | Typed instructions, encoding, decoding and assembly formatting |
| [src/loader/](src/loader/) | PROM streams, processor directories and runtime recognition |
| [src/listing.zig](src/listing.zig) | Program segments, symbols and cross-references |
| [src/emulator/](src/emulator/) | CPU state, instruction execution, peripherals and timing |
| [src/elf/](src/elf/) | Shared format definitions, object parsing, executable reading and emission |
| [src/linker.zig](src/linker.zig), [src/placement.zig](src/placement.zig) | Symbol resolution, relocation and function placement |
| [src/sharc_ld.zig](src/sharc_ld.zig) | `sharc-ld` argument parsing and file I/O |
| [src/sharc_dis.zig](src/sharc_dis.zig) | `sharc-dis` arguments and listing output |
| [src/root.zig](src/root.zig) | Public Zig module exports |

## Implementation rules

- Edit the compiler overlay and integration patch in this repository. Leave
  `.zig-cache/`, `zig-out/` and installed compiler files out of source changes.
- Keep [instruction.zig](src/isa/instruction.zig) and
  [format.zig](src/elf/format.zig) authoritative. The build copies them into
  the compiler source tree. Make shared changes in these files once.
- Keep the native backend independent of LLVM. When updating Zig, update the
  archive version and SHA-256, patch filename, build inputs and documented
  requirements together. Verify the patch against a fresh source archive.
- Follow the [address units](README.md#address-units) at every boundary.
  Check alignment and range before narrowing addresses or displacements.
  Preserve the [calling convention](README.md#calling-convention-and-stack)
  across code generation, interrupt handling and emulator tests.
- Keep instruction budgets separate from elapsed cycles. For parallel
  instructions, read all source operands before writing any destinations.
- Keep linker logic independent of the command line. Update the README and
  affected examples and tests when a public interface changes.

## Verification

Format changed Zig files with `zig fmt`. Run the smallest relevant test step
while developing, then `zig build test --summary all` before handing off changes.

| Change | Focused checks |
|---|---|
| ISA or emulator | `zig build test-library`; cover instruction round trips and observable CPU state. |
| Code generation or compiler diagnostics | `zig build test-sharc-standalone`; register fixtures in [test/sharc/build.zig](test/sharc/build.zig) for Debug and ReleaseSmall. |
| Generated program behavior | `zig build test-sharc`; compare host and emulated results in [compiler_test.zig](src/compiler_test.zig). |
| ELF or linker | `zig build test`; extend [linker_test.zig](src/linker_test.zig) for placement, relocation and invalid inputs. |
| Build or installation | `zig build`; run the [compile and link example](README.md#compile-and-link-an-example) using the built commands. |

For installation changes, also install into a temporary prefix and run the
compiler and linker from outside the checkout to verify standard library discovery.
Disassemble the linked example with the installed `sharc-dis`.
Report which checks ran and any failures or skipped checks.
