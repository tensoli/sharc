# SHARC

SHARC is an experimental toolchain for the Analog Devices ADSP-21065L DSP.
It was created to help develop and test Surveyor MSQ firmware.

| Component | Purpose |
|---|---|
| [`sharc-zig`](#compiler) | Compile freestanding Zig to 48-bit instructions or relocatable ELF32 objects. |
| [`sharc-ld`](#sharc-elf-linker) | Link one or more objects into an ELF executable or raw image. |
| [`sharc-dis`](#disassembler) | Disassemble SHARC ELF executables. |
| [`sharc-sim`](#simulation) | Execute SHARC ELF or PROM programs. |
| [`sharc-ldr`](#simulation) | Decode PROM loader text into boot memory bytes. |
| [`sharc`](#library) | Encode and decode instructions, link objects and emulate programs from Zig. |

The compiler lowers Zig's analyzed intermediate representation (AIR) directly
to SHARC instructions. The examples and tests run on the host using the files
in this repository. They require no DSP hardware or proprietary development tools.

## Build and install

Use [Zig 0.17.1](https://ziglang.org/download/) and a POSIX shell with `curl`, `tar` with XZ support, `patch`,
and `sha256sum` or `shasum`. The first compiler build downloads the Zig 0.17.1
source archive, checks its SHA-256 and applies the [integration patch](patches/zig-0.17.1.patch)
and [backend](compiler/src/codegen/sharc/) in the build cache. LLVM is disabled.

Run from the repository root:

```sh
zig build
zig build test
```

The default prefix is `zig-out`. The commands are `bin/sharc-zig`,
`bin/sharc-ld`, `bin/sharc-dis`, `bin/sharc-sim` and `bin/sharc-ldr`. The compiler uses its own standard library under `lib/sharc`.
To install all commands in `~/.local/bin`, run `zig build install --prefix "$HOME/.local"`.
Include that directory in `PATH` to use the commands from other directories.

`sharc-zig build` runs `zig build` using standard Zig 0.17.1 on `PATH`.
It forwards all build arguments and returns the host build's exit status.
Use `sharc-zig build-obj` to compile DSP objects directly.

Run `sharc-dis` or `sharc-ld` without arguments, with `-h` or with `--help`
to print usage to stdout and exit with status 0. Invalid arguments and file
errors print a diagnostic to stderr and exit with status 1.

## Simulation

```sh
sharc-ldr bootcode.ldr --output bootcode.bin
sharc-sim bootcode.bin --processor 1 --cycles 1000000
sharc-sim app.elf --break main --trace --profile
```

`sharc-ldr` creates a new file from Intel HEX or hexadecimal halfwords.
`sharc-sim` accepts either loader encoding, a decoded `.bin`, or an ELF
executable. It runs one processor (default: first in the loader) from
PM `0x8005` or the ELF entry. It stops on idle, a word address or ELF
function breakpoint, or the cycle limit (default 1,000,000). Trace prints
instructions and profile prints elapsed cycles by word address.

`sharc.simulation` provides arena-backed `loadElf` and `loadProm`, a cycle
clock, shared memory, processor selection and a PDIUSBD12 controller.
Attach a `Bus` to `cpu.extended.?.bus`; its callback receives a word address
and an optional store value. Return null to use local data memory.

`try clock.skipWait(cpu, max_cycles)` advances a counted NOP loop or
complete iterations of a local DM load, PASS and conditional jump loop.
It returns the cycles advanced, at most `max_cycles`, or zero when the
caller should single-step. For example, with 1,000 NOP iterations left,
`try clock.skipWait(cpu, 600)` returns 600 and leaves 400. Bound the
budget by the next external event. Polling requires stable local RAM and
no bus callback. `skipLoop()` retains its whole-loop behavior.

## Compile and link an example

The [caller](test/firmware/caller.zig) imports `measure` from the
[callee](test/firmware/callee.zig). Compile each file separately, then
resolve the call and place the program and data in memory:

```sh
zig-out/bin/sharc-zig build-obj test/firmware/caller.zig \
  -target sharc-freestanding -ofmt=elf -femit-bin=zig-out/caller.o
zig-out/bin/sharc-zig build-obj test/firmware/callee.zig \
  -target sharc-freestanding -ofmt=elf -femit-bin=zig-out/callee.o
zig-out/bin/sharc-ld zig-out/caller.o zig-out/callee.o \
  --entry _start_dsp1 --pm-base 0x8100 --dm-base 0xc000 --output zig-out/app.elf
```

`zig-out/app.elf` contains the linked program, initialized data and symbols.
To run the example in the emulator, pass the same objects to the
[linker tests](src/linker_test.zig):

```sh
zig test --dep caller.o --dep callee.o -Mroot=src/linker_test.zig \
  -Mcaller.o=zig-out/caller.o -Mcallee.o=zig-out/callee.o
```

The test links the objects in both orders, sets the first sample to `1`,
and checks that the program writes `42` to the third sample and restores the stack.

### Address units

| Interface | Program memory (PM) | Data memory (DM) |
|---|---|---|
| `sharc-ld` base addresses and emulator array indices | 48-bit words | 32-bit words |
| ELF addresses | Bytes, six per instruction | Bytes, four per word |
| Raw compiler output | Export offsets in PM words | `--global-base` in bytes |

For example, `--dm-base 0xc000` places data at the same address as
`--global-base=0x30000` in a raw compiler build.

## Disassembler

`sharc-dis FILE [--processor ID] [--start START] [--end END]` lists code
in ascending PM address order. It reads little-endian SHARC ELF32 executables
and ADSP-21065L PROM loaders with a 256-word kernel and seven directory entries.
Loader input can be Intel HEX or ASCII hexadecimal halfwords, low halfword first.
Use `--processor` to select one populated directory ID (0–6) in a loader.
By default all populated processors are listed.
The optional bounds are decimal or hexadecimal word addresses. `END` is exclusive.

```sh
zig-out/bin/sharc-dis zig-out/app.elf
zig build sharc-dis -- zig-out/app.elf --start 0x8100 --end 0x8104
zig-out/bin/sharc-dis app.ldr --processor 2 --start 0x8100 --end 0x8110
```

Each line shows the PM address, the 48-bit word and the instruction.
`||` separates parallel operations, `(DB)` marks delayed branches and
`.word` preserves instructions the decoder cannot identify.
Labels use ELF symbols, recognized VisualDSP++ runtime names in loaders,
or `loc_` and the target address. Runtime recognition compares complete
section fingerprints without requiring the manufacturer libraries. Unbounded listings
include direct callers (`PM`) and data references (`DM`): reads (`R`), writes
(`W`) and immediate references to named data (`I`). For loaders they also
show memory ranges and initialized DM values matching PM addresses (`PM?`).

## Tests

| Command | Coverage |
|---|---|
| `zig build test-library` | Library tests and linker and disassembler builds, without downloading Zig sources |
| `zig build test-sharc-standalone` | Instruction encoding, compiler output and diagnostics |
| `zig build test-sharc` | Standalone checks plus execution of compiled functions in the emulator |
| `zig build test` | All of the above plus multi-object linker tests |

Fixed-seed tests compare return values and memory against the same functions
compiled for the host. The dot product and array accumulation tests also check
instruction counts and the number of distinct data registers.

## Compiler

`sharc-freestanding` defaults to `adsp21065l`. In raw mode, `build-obj` emits exported
functions followed by their reachable private functions, as consecutive
48-bit instructions, six little-endian bytes each. Calls use PC-relative word
offsets. Each function body appears once.
Use `-fno-emit-bin` for semantic analysis alone.

### Relocatable ELF objects

```sh
zig-out/bin/sharc-zig build-obj test/sharc/shared.zig -target sharc-freestanding -ofmt=elf -femit-bin=zig-out/shared.o
```

If installed, `llvm-readelf -h -S -s -r zig-out/shared.o` displays the ELF
header, sections, symbols and relocations.

`-ofmt=elf` emits one little-endian ELF32 `ET_REL` object with
`EM_SHARC` (133). The default remains `-ofmt=raw`. ELF uses `.text` for
six-byte instructions, `.rodata` for constants, `.data` for initialized
variables, `.bss` for zero-initialized variables and `.noinit` for mutable
globals initialized with `undefined`. Exported functions
are global symbols, private functions and data are local, and direct calls
to external functions reference undefined global symbols. Placement is
deferred to the linker; no `--global-base`, `.dm` or `.map.yaml` is needed.
When a function is exported under its own name and an alias, both ELF
symbols point to the same code. The original name determines placement
unless `-fentry` selects the alias.

`linksection(".internal")` marks functions for preferred internal placement.
Exported interrupt handlers can use `linksection(".vectors.sport1")` or
`linksection(".vectors.irq2")` before `callconv(.sharc_interrupt)`.
Each code section has its own `.rela` section. Symbol values, sizes and
relocation offsets count bytes. Type 12 writes
the symbol's logical DM byte address plus the signed byte addend into the
low 32 bits of the instruction. Type 15 writes the signed 24-bit difference
between the target and calling instruction in PM words, plus the addend in
words. For functions in the same section this is `(S - P) / 6 + A`.

### Raw images

With multiple exports, `sharc-zig` writes `<program>.map.yaml` alongside the
program. It sorts exports by name. `-fentry=<name>` places that export first
and fails if the name is absent. For example:

```sh
zig-out/bin/sharc-zig build-obj test/sharc/api.zig -target sharc-freestanding -fentry=reset -femit-bin=zig-out/api.bin
```

`zig-out/api.bin.map.yaml` maps exported names to decimal program-memory
word offsets from the start of `api.bin`:

```yaml
"reset": 0
"add": 1
```

Add the offset to the PM load address to call a function. Multiply the offset
by six to locate its first instruction in the file. A single export starts at
offset zero and produces no map.

### Arithmetic and control flow

The backend accepts `i32` and `u32` expressions with `+%`, `-%`, `*%`,
`@abs`, `&`, `|`, `^`, `~`, `<<` and `>>`. Integer comparisons can directly
control `if` and `while`, including nested loops, `break` and `continue`.
`@truncate` and widening integer casts support intermediate register values
from 1 to 32 bits. See [shifts](test/sharc/shifts.zig) and
[integer extension](test/sharc/extend.zig).
The backend uses `FEXT` for narrow casts, `ASHIFT` for signed right
shifts and the subtraction carry flag for unsigned ordering. Single-bit
constant masks select `BSET`, `BCLR` or `BTGL` where applicable.
Wrapping increments and decrements use `INC` and `DEC`. Integer equality
tests against zero use `PASS`. The scheduler pairs independent arithmetic
with register moves or short-offset DM transfers within a basic block,
leaving hardware loop bodies to the loop scheduler.

`f32` supports `+`, `-`, `*`, negation, `@abs`, comparisons feeding branches
and `@floatFromInt` from `i32` and `u32`. With runtime safety disabled,
`@intFromFloat` converts in-range `f32` values to `i32` or `u32`.
Unchecked [signed](test/sharc/divide.zig) and [unsigned](test/sharc/ratio.zig)
integer division and remainder use a hardware loop of up to 32 iterations.
Constant unsigned dividends skip leading zero bits.
Each iteration uses four instructions: shift the quotient, shift its outgoing
bit into the remainder with carry, subtract the divisor, then conditionally
update the quotient and remainder in parallel.

With `@setFloatMode(.optimized)` and runtime safety disabled,
[f32 division](test/sharc/quotient.zig)
uses `RECIPS` and three refinement steps. The backend pairs multiplication
and subtraction when the available registers permit it. Strict floating-point
division is unsupported.

### Calling convention and stack

Arguments use `R4`, `R8` and `R12` in order. Non-void results use `R0`.
Floating-point values use the same registers as `F4`, `F8`, `F12` and `F0`.

Before entering code that uses calls, spills or addressable locals, set `I7`
to the highest free DM word of a downward-growing stack. Each function that
needs a frame subtracts its size in words from `I7` on entry, uses `DM[I7+1]`
through `DM[I7+size]`, and restores `I7` on every return. Pointers to locals
use logical byte addresses. Frame objects support up to four-byte alignment.

Size the stack for the sum of all active frames plus up to 16 additional DM
words per active call for saved registers. Calls save only values still
needed after the call. [Argument permutations](test/sharc/permute.zig)
use register moves, including cycles and repeated arguments. New constant
arguments load directly into their argument registers when available.
`CALL` and `RTS` also use the
hardware return stack. See [register pressure](test/sharc/pressure.zig),
[recursive locals](test/sharc/frame.zig) and [stack arrays](test/sharc/scratch.zig).

### Interrupts and intrinsics

Declare a non-nesting interrupt handler as
`export fn received() callconv(.sharc_interrupt) void`. It takes no arguments,
cannot be called as an ordinary function and returns with `RTI`. Reserve 24
additional DM words on `I7` for `R0`–`R15`, `I0`–`I4`, `M0`, `STKY` and
`ASTAT`, plus space for the handler's own frame and calls. Keep interrupt
nesting disabled. The program supplies the vector jump to the handler.

`std.sharc.adsp21065l` provides [IOP word addresses and register fields](compiler/lib/std/sharc/adsp21065l.zig).
For example, `sharc.setBits(.mode1, sharc.adsp21065l.Mode1.interrupt_enable)`
enables global interrupts with `const sharc = @import("std").sharc;`.

The [SHARC intrinsics](compiler/lib/std/sharc.zig) emit one instruction each in
raw and ELF output. `setBits` and `clearBits` take a compile-time
`sharc.Register` and `u32` mask. Registers are `.imask`, `.mode1`, `.mode2`,
`.stky`, `.irptl` and `.astat`. Only the FLAG0 mask `0x80000` is valid for
`.astat`. For example:

```zig
const sharc = @import("std").sharc;

export fn enableReceive() void {
    sharc.setBits(.imask, 0x800);
    sharc.setBits(.mode1, 0x1000);
    sharc.nop();
}
```

Operand-free `asm volatile` still accepts one `NOP`, `BIT SET` or `BIT CLEAR`
per statement with the same register and mask restrictions.

The [SPORT1 example](test/sharc/transfer.zig) configures the paired single-word
DMA descriptors with volatile stores. In `sharc.Cpu`, `try cpu.sport1Transfer(input)`
returns the transmitted word, writes the received word and follows the chain
pointers at DM words `0x6B` and `0x7B`. The receive descriptor's interrupt bit
latches `irptl` bit 11. With `mode1` bit 12 and `imask` bit 11 set,
`try cpu.serviceInterrupt(0x8000)` enters `0x802C` and returns `true`.
Masked requests remain pending. The emulator advances transfers explicitly.

### Pointers and data memory

Aligned `*T` and `[*]T` pointers to `i32`, `u32`, `usize` and `f32` carry 32-bit
byte addresses. Indexing advances by four bytes per element. Fixed addresses
use direct DM loads and stores, including volatile accesses. For example,
`@ptrFromInt(12)` addresses `DM[3]`. Runtime pointers use `I0` for the DM
word address (`byte_address >> 2`). A constant field or element offset can
be encoded in the load or store.

[`@memcpy` and `@memset`](test/sharc/bulk.zig) support aligned pointers to
fixed-size arrays of these word types. Copies use a two-instruction hardware
loop and fills use a single-instruction loop. A single element needs no loop.
Use non-overlapping arrays and disable runtime safety for `@memcpy`.

Pointers to caller-owned arrays and unpacked structures use Zig's element
sizes and field offsets. Constant indices become byte offsets at compile
time. Dynamic indices use a shift for power-of-two element sizes and a
multiply for other strides. The [records example](test/sharc/records.zig)
indexes an array of structures and updates individual words in a nested array.

For raw output with addressable globals and constants, specify a nonzero, four-byte aligned
logical byte address:

```sh
zig-out/bin/sharc-zig build-obj test/sharc/globals.zig -target sharc-freestanding --global-base=4096 -femit-bin=zig-out/next.bin
```

Load `zig-out/next.bin` into program memory and `zig-out/next.bin.dm` once
into DM starting at word `4096 / 4 = 1024`. The data file contains headerless
little-endian words in first-reference order. This example initializes the
counter with `07 00 00 00`; the first two calls return `8` and `9`.
The [table example](test/sharc/table.zig) uses an `extern struct` and a
constant array. Programs without addressable data produce no `.dm` file.

### Hardware loops

A `u32` loop `while (i < count) : (i +%= 1)` with a `count` argument and
only `sharc.nop();` or `asm volatile ("NOP");` in its body can use a single-instruction
hardware loop.

Simple forward loops over up to four word streams can use a register-counted
hardware loop with a constant power-of-two stride from 1 to 65,536 words.
The backend uses `I1`–`I4` and `M0` for linear post-increment addressing
(`L1`–`L4` zero). It rounds partial strides up and preserves the final
counter. See [range](test/sharc/range.zig) and [decimate](test/sharc/decimate.zig).

The [f32 dot product](test/sharc/dot.zig) loads the first pair before
the hardware loop. Each three-instruction iteration multiplies the current
pair, loads the next first operand, then adds the product while loading the
next second operand. A separate final multiply and add avoid reading past
the input and preserve the original accumulation order.

## Library

The [module root](src/root.zig) exports `Instruction`, `Cpu`, `Object`, `linker`,
`placement` and `executable`. If your Zig package declares a dependency named
`sharc`, use `const dep = b.dependency("sharc", .{});` in `build.zig`.
Call `module.addImport("sharc", dep.module("sharc"));` on the consuming module.
Use `dep.namedLazyPath("sharc-zig")` to obtain the compiler for a build step.

### Instruction encoding

`Instruction.decode(word: u48)` returns typed operands. Use `instruction.encode()`
to recover the 48-bit word. For `0x39732D802000`, `instruction.dual_transfer`
contains `dm`, `pm` and `compute`. Both transfers use index 4 and modifier 5
within their respective banks (I4/M5 and I12/M13). They store R9 and R11
while the compute operation subtracts R0 from R0.

`bit_test`, `shift_immediate`, `compute_modify`, `branch_compute`,
`conditional_loop`, `dual_transfer`, `displaced`, `shift_transfer` and
`store_immediate` take [operand structures](src/isa/instruction.zig).
`Compute.extended` takes `op`, `dst`, `x`, `y` and optional `secondary`
and `difference` (both default to zero). For `fadd_sub`, `dst` receives
the sum and `secondary` the difference. For `mul_add_sub`, `dst` receives
the sum, `secondary` the product and `difference` the difference.
`0x013e007fe545` multiplies F1 by F4 into F14 and adds and subtracts
F9 and F13 into F5 and F15. Parallel operations read all operands first.
Register-controlled `ashift`, `fext`, `bset`, `bclr`, `btgl` and `btst`
read the control operand from `y`. Use `dst = 0` for `btst`, which only
updates flags. `exp` and `lefto` take `y = 0`.

`register_loop.reg` takes an eight-bit universal register number.
`0x0ddc00000003` loads the count from `PX1` and ends the loop three
words after the `DO`. A zero count represents 2³² iterations.
`branch.loop_abort` and `ComputeBranch.loop_abort` default to `false`.
A taken `JUMP (LA)` exits one loop and preserves any enclosing loop.

`system_bit.toggle = true` selects `BIT TGL` with `clear = false`.
`ret.loop_reentry` and `ComputeBranch.loop_reentry` select `RTS (LR)`
for nondelayed calls in the last three instructions of a hardware loop.
These modifiers default to `false`.

`ComputeBranch.else_dm` defaults to `null`. A `Transfer` here requires a
conditional relative or indirect jump with `otherwise = true` and no
other modifiers. On fallthrough, the compute and postmodified DM transfer
read the original operands in parallel. For example, `0xf98001021220`
branches on `EQ`; otherwise it executes `R2 = PASS R2, DM(I4,M6) = R2`.

### Emulation

`Cpu.mode2` starts at zero. Timer tests supply cycle and elapsed counts
through `Cpu.dm[0x2A]` and `Cpu.dm[0x2D]`; the emulator does not advance them.

`Cpu.run(program, budget)` counts instructions against `budget`. `Cpu.cycles`
accumulates one cycle per instruction by default. `Cpu{ .external_memory = .{} }`
enables estimated SDRAM timing at word addresses `0x20000`–`0xFFFFFF`.
An external fetch takes two cycles plus `cas_latency` (default 2) on
the first fetch, a nonsequential fetch or a new 256-slot page. Four
sequential instructions starting at `0x40000` take ten cycles. An external
data transfer ends the fetch burst and adds one cycle for DM or two for
PM, plus CAS latency for reads. The model assumes equal core and SDRAM
clocks and excludes cache hits, refresh, DMA and interprocessor contention.

`Cpu{ .mode1_precision = true }` enables MODE1 rounding after one delay
slot. `RND32` selects 32-bit results when set and 40-bit results when clear.
`TRUNC` selects rounding toward zero for floating-point arithmetic.
`regs[0..16]` hold the upper 32 bits and `reg_low` holds the low bytes.
Register moves preserve all 40 bits; PM uses bits 47–8 and `dm` stores
the upper 32 bits. The default uses single precision.

`Cpu.recips` and `Cpu.rsqrts` independently select `.native` (default)
or `.candidate` for the ADSP-21062 lookup model.

`Cpu.serviceInterrupt(vector_base)` delivers enabled IRQ2 (`0x40`, vector
offset `0x18`) before SPORT1 receive (`0x800`, offset `0x2C`). It clears
only the delivered latch bit and defers nested interrupts until `RTI`.

For writable program memory, initialize `var ext: Cpu.Extended = .{ .pm = pm };`
and `var cpu: Cpu = .{ .extended = &ext, .dm = dm, .pc = entry_word };`,
where `entry_word` is the starting PM word address.
Pass the same writable instruction storage to `cpu.run(pm, budget)`.
Extended state holds the alternate register banks, PX, multiplier registers,
status and nested loops. Unit-stride DMA writes with control `0x205` complete
synchronously. `ext.allow_cache_sequence = true` permits `0x050000000000`
as a no-op in the cache-disable / delayed RTS / cache-enable sequence and
increments `ext.cache_approximations` on each occurrence.

## SHARC ELF linker

`sharc-ld <objects...> --entry <symbol> --pm-base <word> --dm-base <word> --output <file.elf|file.bin>`
links one or more little-endian ELF32 `EM_SHARC` (133) relocatable objects
from [sharc-zig](#relocatable-elf-objects). All four
options are required. Addresses are decimal or hexadecimal SHARC words.
The entry must be an exported function. Object order determines code order.

From the repository root, `zig build sharc-ld --` accepts the same arguments
as the installed command. See the [two-object example](#compile-and-link-an-example).

`.elf` writes an ELF32 executable with a loadable code segment, a data
segment when needed and a symbol table. ELF addresses are bytes: divide
the entry and function addresses by six for PM words and data addresses
by four for DM words. Type 15 relocations resolve PC-relative calls in
instruction words. Type 12 relocations resolve logical data byte addresses.
The linker combines `.data`, `.rodata` and zero-filled `.bss` in the
compiler's data symbol order.

`.bin` writes six-byte instructions in the same order, `<file>.bin.dm`
when data is present and `<file>.bin.map.yaml` for multiple exports.
Raw output has no entry field. Look up the selected function in the map
by name; offsets are PM words from `--pm-base`. A single export starts at zero.
