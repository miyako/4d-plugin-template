---
applyTo: "**"
---

# 4D Plugin Development Guide

A comprehensive reference for building a 4D plugin from scratch in C/C++. This document captures the full workflow, conventions, caveats, and tips needed to create, build, test, and ship a 4D plugin on macOS and Windows.

**Canonical generated pipeline:** follow [Plugin pipeline generation](../../docs/plugin-pipeline.md)
and the tracked `templates/plugin-pipeline` source. Generate and check the pipeline
with `scripts/generate_plugin_pipeline.py`; do not hand-author workflow variants.
Read [SKILL.md](../../SKILL.md) as the canonical agent entrypoint.
The two release-facing actions are **Bump version** and **Build**, with separate
unsigned **Build and Test** checks. These naming/role conventions are shared
with components; plugin `vVERSION` tags and native packaging remain distinct.

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Project Setup](#project-setup)
3. [SDK Integration](#sdk-integration)
4. [Plugin Entry Points](#plugin-entry-points)
5. [manifest.json — Command Definitions](#manifestjson--command-definitions)
6. [constants.xlf — Constant Definitions](#constantsxlf--constant-definitions)
7. [C/C++ Implementation](#cc-implementation)
8. [Xcode Project (macOS)](#xcode-project-macos)
9. [Visual Studio Project (Windows)](#visual-studio-project-windows)
10. [4D Test Project](#4d-test-project)
11. [Automated Testing with tool4d](#automated-testing-with-tool4d)
12. [GitHub Actions CI/CD](#github-actions-cicd)
13. [GitHub Actions — Release Workflow](#github-actions--release-workflow)
14. [README Template](#readme-template)
15. [Common Pitfalls](#common-pitfalls)
16. [Step-by-Step Checklist](#step-by-step-checklist)

---

## Architecture Overview

A 4D plugin is a native dynamic library loaded by the 4D runtime at startup:

| Platform | File Type | Extension | Loader |
|---|---|---|---|
| macOS | Bundle (`.bundle`) | None | `dlopen` |
| Windows | DLL | `.4DX` | `LoadLibrary` |

### Execution Flow

```
4D starts
  → scans Plugins folder
  → loads library (dlopen / LoadLibrary)
  → finds exported symbol `FourDPackex`
  → calls FourDPackex(callback_address)
  → plugin stores callback in global `gCall4D`
  → 4D calls `PluginMain(selector, params)` for each:
      - Plugin command call (selector = command index, 1-based)
      - Plugin area event (eAE_Idle to eAE_DesignInit)
      - Plugin event (kNotifyDemoPlugins to kInitPlugin)
```

### Key Rules

- The plugin may **only** call SDK entry points during a `PluginMain` cycle.
- It may **not** call the runtime from a different thread or unrelated execution cycle.
- Exception: some functions like `PA_FreezeProcess` / `PA_UnfreezeProcess` that do require a language context.
- For system calls that require the main thread, use `PA_RunInMainProcess`.
- 4D data types are **opaque structures** — always convert to/from C types via SDK utilities.

Process/worker ownership, C++ library thread safety, and SDK/scheduler safety are
separate requirements. A guarded handle registry enforces ownership; it does not
prove preemptive safety. With `threadSafe:false`, synchronous native network waits
can block the cooperative scheduler and UI **even in a worker**. Bound connect,
read/write and shutdown waits, declare/document the execution model honestly,
and do not describe a worker as making blocking SDK commands preemptive.
Library background threads must not call the SDK outside a valid invocation.

---

## Project Setup

### Repository Structure

```
project-root/
├── .github/
│   └── workflows/
│       ├── test.yml              # Push / PR / manual / reusable build and test
│       ├── bump-version.yml      # Manual VERSION commit; no tag
│       └── release.yml           # Manual build, verify, sign & publish
├── .gitignore
├── 4D-Plugin-SDK/                # Git submodule
├── VERSION                       # Semantic version file (e.g. "1.0.0")
├── README.md                     # English (primary)
├── README.ja.md                  # Japanese translation
└── {plugin-name}/                # e.g., "example/"
    ├── CMakeLists.txt            # Cross-platform build (CMake)
    ├── Info.plist.in             # macOS bundle Info.plist template (CRITICAL)
    ├── {name}-4dplugin.cpp       # Plugin implementation
    ├── {name}-4dplugin.h         # Plugin header
    ├── manifest.json             # Command definitions
    ├── constants.xlf             # Constant definitions
    └── {name}-test/              # 4D test project
        ├── Plugins/              # Built plugin output (gitignored)
        ├── Project/
        │   ├── {name}.4DProject
        │   └── Sources/
        │       ├── Methods/
        │       │   ├── test_all.4dm
        │       │   └── test_{command}.4dm
        │       └── folders.json
        ├── Resources/
        └── Settings/
```

### VERSION File

Create a `VERSION` file in the project root containing the semantic version:

```
1.0.0
```

This file is the single version source. `bump-version.yml` updates and commits
it; `release.yml` creates `vVERSION` only after package acceptance.

### .gitignore

```
{name}/{name}-test/Data/*
{name}/{name}-test/Project/DerivedData/*
{name}/{name}-test/userPreferences.*
{name}/{name}-test/Plugins/
{name}/cmake-build/
{name}/build/
**/xcuserdata/
*.vcxproj.user
.DS_Store
```

---

## SDK Integration

### Add as Git Submodule

```bash
git submodule add https://github.com/4d/4D-Plugin-SDK.git 4D-Plugin-SDK
```

Using a submodule (not a plain clone) because:
- Pins to a specific SDK commit for reproducible builds
- Keeps the repo lightweight (no duplicated history)
- Easy updates via `git submodule update --remote`
- Anyone cloning gets the SDK with `--recurse-submodules`

### Key SDK Files

Located in `4D-Plugin-SDK/4D Plugin API/`:

| File | Purpose |
|---|---|
| `4DPluginAPI.h` | SDK function declarations |
| `4DPluginAPI.c` | SDK function implementations (must be compiled into plugin) |
| `4DPluginAPI.def` | Windows module definition file (exports `FourDPackex`) |
| `EntryPoints.h` | Runtime callback function declarations |
| `PublicTypes.h` | Public types, area events, plugin events |
| `PrivateTypes.h` | Internal types |
| `Flags.h` | Feature flags |

### Critical: `4DPluginAPI.c` Must Be Compiled

The SDK source file `4DPluginAPI.c` **must** be compiled and linked into the plugin. It contains:
- The `FourDPackex` entry point (the symbol 4D searches for at load time)
- The `gCall4D` global (callback table populated by 4D)
- All SDK wrapper functions

Without it, the plugin will not be recognized by 4D.

---

## Plugin Entry Points

### `FourDPackex` (exported symbol)

- The **sole exported symbol** from the plugin DLL/bundle.
- Called **once** when 4D loads the plugin.
- Receives the callback address to the 4D runtime.
- Defined in `4DPluginAPI.c` and exported via `4DPluginAPI.def` (Windows) or dynamic symbol visibility (macOS).

### `PluginMain(selector, params)`

- The dispatcher function called by 4D for each interaction.
- `selector` is the 1-based command index from `manifest.json`.
- The developer implements a `switch` on `selector` to route to command functions.

```c
void PluginMain(PA_long32 selector, PA_PluginParameters params) {
    switch(selector) {
        case 1:
            my_first_command(params);
            break;
        case 2:
            my_second_command(params);
            break;
    }
}
```

### Historical Note

In earlier versions, `FourdPack` (without `Ex`) was the entry point for ANSI string mode. Modern 4D is fully unicode — always use `FourDPackex`.

---

## manifest.json — Command Definitions

```json
{
    "name": "{plugin-name}",
    "id": 20000,
    "commands": [
        {
            "theme": "{group-name}",
            "syntax": "{command_name}(&T;&L):T",
            "threadSafe": true
        }
    ]
}
```

### Fields

| Field | Description |
|---|---|
| `name` | Plugin identity. Must be unique across all installed plugins. If duplicates exist, none load. |
| `id` | 15001–32767 (below 15000 is reserved by 4D). Legacy field, not functionally important. |
| `theme` | Groups commands in the 4D IDE (design mode). |
| `threadSafe` | Developer's guarantee that the code is thread-safe. Enables use in preemptive 4D processes. A `threadSafe:false` command used in a preemptive process causes a runtime/compiler error. The guarantee covers every library the command calls: see [pitfall 32](#32-wrapped-libraries-with-global-mutable-state). |

### Syntax Tokens

The syntax string describes expected parameter types by position and optionally a return value.

Format: `command_name({params}):{return_type}`
- Arguments separated by semicolons: `&T;&L;&R`
- Return type after closing parenthesis: `):T`
- Maximum 25 arguments

| Token | 4D Type | SDK Getter | SDK Setter |
|---|---|---|---|
| `&T` | Text | `PA_GetStringParameter` | `PA_ReturnString` |
| `&L` | Longint | `PA_GetLongParameter` | `PA_ReturnLong` |
| `&8` | Real | `PA_GetDoubleParameter` | `PA_ReturnDouble` |
| `&D` | Date | `PA_GetDateParameter` | `PA_ReturnDate` |
| `&H` | Time | `PA_GetTimeParameter` | `PA_ReturnTime` |
| `&I` | Integer | `PA_GetShortParameter` | `PA_ReturnShort` |
| `&O` | BLOB | `PA_GetBlobParameter` | `PA_ReturnBlob` |
| `&P` | Picture | `PA_GetPictureParameter` | `PA_ReturnPicture` |
| `&Y` | Array | `PA_GetVariableParameter` | — |
| `&J` | Object | `PA_GetObjectParameter` | `PA_ReturnObject` |
| `&C` | Collection | `PA_GetCollectionParameter` | `PA_ReturnCollection` |
| `&Z` | Pointer | `PA_GetPointerParameter` | — |
| `&R` | Not a Real token: see note below | — | — |
| `&S` | String (deprecated) | — | — |
| `&U` | UTXT (deprecated) | — | — |

**Real parameters use `&8`.** With `&R`, `PA_GetDoubleParameter` read garbage
(`4.17e-317` for a `0.5` passed by the caller) in `4d-plugin-phonon`'s
`Phonon SET VOLUME`; `&8` reads the value correctly, as existing plugins such as
`4d-plugin-dock-tile` already declare it.

**Object parameters use `&J`, not `&O`.** `&O` is a BLOB. An Object passed to an
`&O` parameter raises no error, but `PA_GetObjectParameter` gets nothing usable
(see [pitfall 17](#17-manifestjson-object-type-is-j-not-o-parameters-and-return-values)).

**Return types** use letters after the closing parenthesis: `:T`, `:L`, `:J`
(Object), `:C` (Collection), `:P` (Picture) and `:O`, which is a **BLOB** returned
with `PA_ReturnBlob` (see [pitfall 17](#17-manifestjson-object-type-is-j-not-o-parameters-and-return-values)).
A Real return has not been verified with either letter; check it in a test
method before relying on it.

### Command Order Matters

The order of commands in the `commands` array determines the `selector` number passed to `PluginMain`:
- First command → selector 1
- Second command → selector 2
- etc.

### Naming Rules (shared with constants)

- Up to 31 ANSI characters
- Case insensitive
- Must not start with a number
- May contain spaces between words (but discouraged)
- May not contain operators
- Must not clash with 4D reserved identifiers (command names, built-in constants)

### Command Naming Convention

4D follows a naming convention based on whether a command returns a value:

- **Commands that return a value**: Use title case (capitalize first word only after prefix)
  - Example: `Archive Create`, `Archive List`, `HTML2MD`
- **Commands that do NOT return a value**: Use ALL CAPS (except the prefix)
  - Example: `Archive SET PASSPHRASE`, `SMTP SET OPTION`

The prefix (theme word) always keeps its original casing.

### Omitted Parameters

When a 4D caller omits a trailing parameter, the plugin receives the **default value for that type** (0 for Longint, empty string for Text, etc.). This allows optional parameters without special syntax.

---

## constants.xlf — Constant Definitions

```xml
<?xml version="1.0" encoding="UTF-8" standalone="no" ?>
<xliff version="1.0" xmlns:d4="http://www.4d.com/d4-ns">
<header>
    <note>{plugin-name}</note>
</header>
<group resname="themes">
    <trans-unit id="{theme-id}" resname="{theme-id}" translate="no">
        <source>{Theme Display Name}</source>
    </trans-unit>
</group>
<group restype="x-4DK#" d4:groupName="{theme-id}">
    <trans-unit d4:value="{value}" id="{constant-id}">
        <source>{constant_name}</source>
    </trans-unit>
</group>
</xliff>
```

### Value Types

- Numeric values are inferred if no suffix
- Explicit type suffixes: `:L` (Longint), `:R` (Real), `:S` (Text)
- Example: `"42:S"` is the text string "42", not the number 42

### Order Matters

The order of constants determines their internal token code (similar to commands).

---

## C/C++ Implementation

### Header File Pattern

```c
#ifndef {NAME}_4DPLUGIN_H
#define {NAME}_4DPLUGIN_H

#include "4DPluginAPI.h"
#include <time.h>
#include <string.h>

static void {command_name}(PA_PluginParameters params);

#endif
```

### Implementation Pattern

```c
#include "{name}-4dplugin.h"

void PluginMain(PA_long32 selector, PA_PluginParameters params) {
    switch(selector) {
        case 1:
            {command_name}(params);
            break;
    }
}

static void {command_name}(PA_PluginParameters params) {
    // Get parameters (1-indexed)
    PA_Unistring *textParam = PA_GetStringParameter(params, 1);
    PA_long32 longParam = PA_GetLongParameter(params, 2);

    // Access string data
    PA_Unichar *chars = PA_GetUnistring(textParam);
    PA_long32 len = PA_GetUnistringLength(textParam);
    // Note: textParam is owned by the runtime — do NOT dispose it

    // Build result (PA_Unichar = unsigned short = UTF-16)
    PA_Unichar result[1024];
    // ... populate result ...
    result[resultLen] = 0; // null-terminate

    // Return value
    PA_ReturnString(params, result);
}
```

### String Handling

- `PA_Unichar` is `unsigned short` (16-bit, UTF-16).
- On macOS, `wchar_t` is 32-bit, so you **cannot** use `L"string"` literals for `PA_Unichar`.
- For ASCII prefixes, widen manually: `result[i] = (PA_Unichar)ascii_char;`
- `PA_GetStringParameter` returns a runtime-owned pointer — do **not** call `PA_DisposeUnistring` on it.
- For dynamically created strings, use `PA_CreateUnistring` and `PA_DisposeUnistring`.
- The fixed `PA_Unichar result[1024]` buffer above is for a demo only. For real text, convert
  between UTF-16 and UTF-8 with a function that joins surrogate pairs (characters outside the
  BMP, such as emoji) and replaces invalid sequences with U+FFFD, and keep strings in
  `std::u16string` / `std::string`. `md4c/4d-helpers.h` in `4d-plugin-md4c` is a small,
  tested copy, with typed readers for an options object and a builder for a result object.
- An omitted trailing Object parameter arrives as `NULL` from `PA_GetObjectParameter`;
  make every option reader accept `NULL` and fall back to its default.

### Platform-Specific Code

Use `#ifdef _WIN32` for Windows-specific code:

```c
// Example: localtime_s (Windows) vs localtime (POSIX)
#ifdef _WIN32
    localtime_s(&local, &now);
#else
    local = *localtime(&now);
#endif
```

MSVC treats many standard C functions as deprecated (`localtime`, `strcpy`, etc.). Use the `_s` variants on Windows to avoid build errors.

### Typed BLOB output and staged ownership

For writable raw-byte output, use a real BLOB variable parameter (`&O`), not
Pointer (`&Z`) or an Object (`&J`) property. The SDK adapter cannot return a BLOB
as an Object property through this path, even though the 4D language can contain
one. Return metadata as an Object and bytes through the typed BLOB; no base64
detour is needed. This is distinct from the Text-pointer recipe in pitfall 23.

The pinned [Redis adapter](https://github.com/miyako/4d-plugin-redis/blob/v0.1.2/redis/redis-4dplugin.cpp)
(`BlobOutput` and `dispatch`) is a host-validated reference, not a generic wrapper
to copy blindly. Its [manifest](https://github.com/miyako/4d-plugin-redis/blob/v0.1.2/redis/manifest.json)
declares `REDIS Get blob(&L;&T;&O):J`; the caller passes `$blob`, not `->$blob`.
Its macOS arm64 tool4d **21.0 build 21.100301** run observed
`PA_SetBlobVariable` / `FromUserData` returning `eER_CallNotImplemented` (-1).
That is a scoped host observation, not evidence that every legacy setter fails
on every runtime.

At SDK pin [`ad7944b`](https://github.com/4d/4D-Plugin-SDK/blob/ad7944bc7a13d93db8097c4c8ff55ba2f6e36f86/4D%20Plugin%20API/4DPluginAPI.c#L2462-L2479),
`PA_SetBlobParameter` calls `FromUserData`, whereas
`PA_SetBlobHandleParameter` directly assigns the supplied handle to the
1-based parameter slot. The latter is `void`, performs no allocation/conversion,
does not dispose the old handle, and does not set a fresh SDK error. Do not
interpret an earlier `PA_GetLastError()` value as a transfer failure or manually
dispose the caller's previous value. Use only a validated, present typed BLOB
parameter slot and transfer once.

The staging recipe, entirely within the valid SDK invocation, is:

1. Validate inputs and byte length before narrowing to `PA_long32`. Finish the
   operation without modifying the caller's BLOB.
2. For nonempty bytes, allocate with `PA_NewHandle`, check both the handle and
   immediate SDK error, lock with `PA_LockHandle`, check the buffer, copy the exact
   bytes, and unlock. A noncopyable RAII owner must dispose only uncommitted
   handles, including constructor failure after allocation or lock failure.
3. Finish conversions and construct/validate the result Object before caller
   mutation. If allocation, conversion or result construction fails, report the
   error and leave the original BLOB unchanged; unwind the staged handle.
4. On success only, call `PA_SetBlobHandleParameter` and immediately clear local
   ownership. The runtime now owns the handle; never dispose it after transfer.
   For successful empty output or a miss, transfer a null handle to clear the
   BLOB without allocating a zero-length handle. Never clear on operation failure.

Preserve these observable distinctions, testing the normal and operation-error
paths in the actual host and injecting staging failures where practical:

| Outcome | Metadata | Caller BLOB |
|---|---|---|
| Existing nonempty value | success, `found:true` | Exact raw bytes, including NUL and non-UTF-8 |
| Existing empty value | success, `found:true` | Empty |
| Missing value | success, `found:false` | Empty |
| Operation/allocation/lock/conversion/result-construction failure | Explicit error | Original sentinel bytes unchanged |

Use native fault injection for staged-handle disposal/one-time transfer paths
where practical, but do not call it host ownership acceptance. The reference's
[qualification record](https://github.com/miyako/4d-plugin-redis/blob/7775bbf1441f8ca4a167508f860f5b218fa4a572/docs/validation.md)
records the real `[0,255,65,0,128]` host round trip, miss-clears, empty output,
ordinary failure-preserves and remaining platform gaps. Allocation-failure
safety is structural staging evidence, not a live-host OOM test; no host OOM was
deliberately forced. `main` here owns
guidance/pipeline tests, not that SDK adapter; the greeting scaffold on `example`
has no BLOB command. Do not add a competing unqualified adapter to the generator
or claim scaffold synchronization.

**Disposing the previous handle is a double free.** The SDK documentation says that the
handle in a BLOB parameter "belongs to 4D; never dispose of it"
([`PA_GetBlobHandleParameter`](https://developer.4d.com/4D-Plugin-SDK/CMU84748.HTM)) and
that "the previous BLOB in the parameter is disposed" when you set a new one
([`PA_SetBlobHandleParameter`](https://developer.4d.com/4D-Plugin-SDK/CMU84602.HTM)). The
SDK function only stores the handle, so that disposal is 4D's, not a missing step for you
to add. (`PA_SetPictureParameter` does dispose the old picture itself; do not copy that
pattern to BLOBs.)

`4d-plugin-hidapi` up to 1.0.8 got this wrong in the legacy `C_BLOB.cpp` helper that older
plugins carry: `CBytes::toParamAtIndex()` calls `PA_DisposeHandle` on the old handle. On
Windows, `hid_read` returned correct data several times, then 4D crashed one to two seconds
after the first read. Release 1.0.9 only removed that call
([fix](https://github.com/miyako/4d-plugin-hidapi/commit/18f6864)), and the user who
reported the crash confirmed that it stopped. When you adopt that helper, search it for
`PA_DisposeHandle` and remove the call on the parameter's old handle.

Two lessons from that bug:

- **A delayed crash points to an earlier call.** Heap corruption shows up later, in
  unrelated code. Compare the commands that crash with those that do not: here
  `hid_write` read a BLOB the same way and was fine, which left the BLOB output.
- **A fake host tests your assumption, not 4D's rule.** The 1.0.8 regression test asserted
  that the plugin had freed the old handle, so it passed because of the bug. Take the
  ownership rules of a fake host from the SDK documentation, and let the fake host, not the
  plugin, dispose the previous value.

### Working with 4D Pictures

A 4D `Picture` is a **container** of multiple representations (formats). Each representation has a UTI string (semicolon-delimited identifiers including file extensions and MIME types). To extract pixel data (e.g. PNG), you must iterate representations to find the right format.

**Pattern: Find a picture representation by type**

```c
// Returns the 1-based index of a representation matching the given type identifier.
// type can be a MIME type ("image/png"), file extension (".png"), or UTI ("public.png").
static PA_long32 get_picture_index(PA_Picture p, const char *type) {
    PA_long32 i = 0;
    if (!p) return 0;

    PA_ErrorCode err = eER_NoErr;
    while (err == eER_NoErr) {
        PA_Unistring utype = PA_GetPictureData(p, ++i, NULL);
        err = PA_GetLastError();
        if (err != eER_NoErr) break;

        // Convert UTF-16 UTI string to UTF-8
        uint32_t len = (uint32_t)(utype.fLength * 4) + 1;
        std::vector<uint8_t> buf(len);
        PA_ConvertCharsetToCharset(
            (char *)utype.fString, utype.fLength * sizeof(PA_Unichar), eVTC_UTF_16,
            (char *)&buf[0], len, eVTC_UTF_8);
        std::string uti((const char *)&buf[0]);

        // UTI is semicolon-delimited, e.g. ".png;image/png;public.png;PNG"
        size_t pos = 0, found = 0;
        for (pos = uti.find(';'); pos != std::string::npos; pos = uti.find(';', found)) {
            if (uti.substr(found, pos - found) == type) return i;
            found = pos + 1;
        }
        if (uti.substr(found) == type) return i;
    }
    return 0;
}
```

**Pattern: Extract raw image bytes from a Picture**

```c
PA_long32 idx = get_picture_index(picture, "image/png");
if (idx) {
    PA_Handle h = PA_NewHandle(0);
    PA_GetPictureData(picture, idx, h);
    if (PA_GetLastError() == eER_NoErr) {
        uint8_t *data = (uint8_t *)PA_LockHandle(h);
        size_t size = PA_GetHandleSize(h);
        // ... use PNG data ...
        PA_UnlockHandle(h);
    }
    PA_DisposeHandle(h);
}
```

**Pattern: Return a Picture to 4D from raw bytes**

```c
// Create a picture from raw PNG/JPEG bytes
PA_Picture pic = PA_CreatePicture((void *)png_data, png_size);
PA_ReturnPicture(params, pic);
// Do NOT call PA_DisposePicture here — PA_ReturnPicture takes ownership.
// Disposing after return causes a use-after-free crash in the runtime.
```

**Notes:**
- **`PA_ReturnPicture` takes ownership** of the `PA_Picture` — do NOT call `PA_DisposePicture` after it. The runtime disposes it when done.
- Always try multiple format identifiers as fallback (e.g. `"image/png"` then `".png"`)
- The representation index is 1-based
- `PA_GetPictureData` with `NULL` handle returns only the UTI string (for enumeration)
- `PA_GetPictureData` with a valid handle fills it with the raw bytes
- For output, `PA_CreatePicture` auto-detects format from the data header

---

## Xcode Project (macOS)

### Project Type

- **Product type**: `com.apple.product-type.bundle` (creates a `.bundle`)
- **Wrapper extension**: `bundle`

### Source Files

1. `{name}-4dplugin.cpp` — added to **Sources** build phase
2. `4DPluginAPI.c` from SDK — via **PBXFileSystemSynchronizedRootGroup**
   - Must set `explicitFileTypes` to compile `.c` as C++: `4DPluginAPI.c = sourcecode.cpp.cpp`
   - **Critical**: must add `fileSystemSynchronizedGroups` to the native target, otherwise the SDK source won't compile

### Frameworks

- **CoreGraphics.framework** must be linked (SDK uses `CGContextScaleCTM` and `CGContextTranslateCTM` in QuickDraw/Quartz axis functions)

### Resource Files

- `manifest.json` and `constants.xlf` go in the **Copy Bundle Resources** build phase
- They end up in `{name}.bundle/Contents/Resources/`

### Build Configuration (xcconfig)

Debug xcconfig:
```
CONFIGURATION_BUILD_DIR = $(PROJECT_DIR)/$(PROJECT_NAME)-test/Plugins
```

Release xcconfig (same for testing purposes):
```
CONFIGURATION_BUILD_DIR = $(PROJECT_DIR)/$(PROJECT_NAME)-test/Plugins
```

Set `baseConfigurationReference` on the respective `XCBuildConfiguration` to point to each xcconfig file.

### Code Signing for CI

In CI (GitHub Actions), disable code signing:
```
xcodebuild ... CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
```

### Verifying the Build

Check exported symbols with `nm`:
```bash
nm -g path/to/example.bundle/Contents/MacOS/example
```

Expected symbols:
- `_FourDPackex` — entry point
- `_PluginMain` — command dispatcher
- `_gCall4D` — callback table

If `_gCall4D` and `_FourDPackex` are missing, `4DPluginAPI.c` is not being compiled/linked.

---

## Visual Studio Project (Windows)

### Project Type

- **ConfigurationType**: `DynamicLibrary` (only for x64; Win32 and ARM64 are `Application` placeholders)
- **Target extension**: `.4DX`

### Compiler Settings (x64)

- **Character set**: Unicode
- **Runtime library**: `/MTd` (Debug), `/MT` (Release) — static CRT
- **Include path**: `$(SolutionDir)..\4D-Plugin-SDK\4D Plugin API`
- **Conformance mode**: true

### Linker Settings (x64)

- **Module definition file**: `$(SolutionDir)..\4D-Plugin-SDK\4D Plugin API\4DPluginAPI.def`
  - This exports `FourDPackex` without needing `__declspec(dllexport)` in source code

### Output Path

```xml
<OutDir>$(SolutionDir)$(ProjectName)-test\Plugins\$(ProjectName)\Contents\Windows64</OutDir>
```

Set for both Debug|x64 and Release|x64.

### Post-Build Event (resource copy)

```xml
<PostBuildEvent>
  <Command>xcopy /Y "$(ProjectDir)manifest.json" "$(OutDir)..\Resources\"
xcopy /Y "$(ProjectDir)constants.xlf" "$(OutDir)..\Resources\"</Command>
</PostBuildEvent>
```

### Plugin Folder Structure (Windows)

```
Plugins/
  {plugin-name}/
    Contents/
      Windows64/
        {plugin-name}.4DX
      Resources/
        manifest.json
        constants.xlf
```

---

## 4D Test Project

### Structure

```
{name}-test/
├── Project/
│   ├── {name}.4DProject          # Project anchor file
│   └── Sources/
│       ├── Methods/
│       │   ├── test_all.4dm      # Test runner for CI
│       │   └── test_{cmd}.4dm    # Individual test methods
│       └── folders.json          # Virtual explorer folders
├── Plugins/                      # Built plugin output
├── Resources/
└── Settings/
```

### .4DProject File

```json
{
    "$comment": "The project file serves as an anchor to locate other project files",
    "compatibilityVersion": 2101
}
```

Version encoding:
- `2101` → 4D v21.1
- `2120` → 4D v21 R2
- `21A0` → 4D v21 R10

### Test Methods

#### Individual test (`test_{command}.4dm`)

```4d
//%attributes = {"invisible":true,"preemptive":"capable"}

// Test explicit behavior
ASSERT(my_command("input"; my_constant_a)="expected output")

// Test edge cases
ASSERT(my_command(""; my_constant_a)="expected for empty")
ASSERT(my_command("日本語"; my_constant_a)="expected for unicode")

/*
    Test dynamic/conditional behavior.
    Use block comments for multi-line explanations.
*/
var $var : Type
// ... conditional test logic ...
```

Key points:
- `//%attributes` is a JSON comment for method metadata
- `"preemptive":"capable"` must match `threadSafe: true` in manifest
- `"invisible":true` hides the method from end users
- `ASSERT` prompts a dialog on failure; in headless mode, this aborts the process
- The IDE auto-adds command token suffixes (e.g., `ASSERT:C1129`) — do not add them manually when editing `.4dm` files
- Use `//` for line comments, `/* */` for block comments
- Test every parameter with a **non-default** value and assert its effect, not only
  the return code. A parameter that never reaches the plugin (for example an Object
  declared as `&O`, see [pitfall 17](#17-manifestjson-object-type-is-j-not-o-parameters-and-return-values)) still returns
  success, so `ASSERT($error=0)` passes. For example, after passing
  `{format: "png"}`, check the picture codec with `GET PICTURE FORMATS`
- Compare text results by character codes when kana, width or case matters: `=` on
  Text ignores them (see [pitfall 34](#34-test-methods--on-text-ignores-kana-type-width-and-case))
- 4D time literals: `?03:00:00?`
- 4D conditional: `Case of / : (condition) / Else / End case`

#### Test runner (`test_all.4dm`)

```4d
//%attributes = {"invisible":true}
If (Application info.headless)

    test_{command1}
    test_{command2}

    LOG EVENT(Into system standard outputs; "PASS"+Char(Line feed); Information message)

End if
```

**Note on command token suffixes**: You may see suffixes like `:C1129` after command names (e.g., `ASSERT:C1129`) in `.4dm` files. These are added automatically by the 4D IDE to disambiguate between English and French command names. **You do not need to add them yourself** — tool4d is fixed to English coding and resolves plain command names without suffixes. When generating `.4dm` files programmatically, just use the plain English names (e.g., `ASSERT`, `LOG EVENT`, `Current time`).

- Guards with `Application info.headless` — only runs in CLI mode (tool4d)
- Calls all individual test methods
- Outputs "PASS" to stdout on success, ending the line so that nothing tool4d prints
  afterwards joins it (see [pitfall 35](#35-tool4d-warning-printed-on-the-pass-line))
- If any `ASSERT` fails in headless mode: dialog → auto-abort → "PASS" is never printed. The exit status
  can still be `0` (tool4d 21.2 on macOS exits `0` after a failed `ASSERT`), so the `PASS` line is the
  only reliable signal; the generated tool4d action requires both

#### Virtual Explorer Folders (`folders.json`)

```json
{
    "Tests": {
        "methods": [
            "test_all",
            "test_{command}"
        ]
    },
    "trash": {}
}
```

---

## 4D Test Project Boilerplate

When creating a 4D test project from scratch (without the 4D IDE), the following files are required. Replace `{name}` with the plugin name throughout.

### Directory Structure

```
{name}-test/
├── Project/
│   ├── {name}.4DProject
│   └── Sources/
│       ├── Methods/
│       │   ├── test_all.4dm
│       │   └── test_{command}.4dm
│       ├── catalog.4DCatalog
│       ├── catalog_editor.json
│       ├── folders.json
│       ├── menus.json
│       ├── roles.json
│       └── settings.4DSettings
├── Resources/
└── Settings/
    └── backup.4DSettings
```

### File Templates

#### `{name}.4DProject`

```json
{
    "$comment": "The project file serves as an anchor to locate other project files",
    "compatibilityVersion": 2101
}
```

Set `compatibilityVersion` to match your target 4D version. See [version encoding](#4dproject-file).

#### `catalog.4DCatalog`

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE base SYSTEM "http://www.4d.com/dtd/2007/base.dtd" >
<base name="{name}" uuid="{GENERATE-A-UUID}" collation_locale="en-gb">
    <schema name="DEFAULT_SCHEMA"/>
    <base_extra>
        <journal_file journal_file_enabled="false"/>
    </base_extra>
</base>
```

Generate a unique UUID (32 hex characters, uppercase) for each project.

#### `catalog_editor.json`

```json
{
    "tables": {}
}
```

#### `folders.json`

```json
{
    "Tests": {
        "methods": [
            "test_all",
            "test_{command}"
        ]
    },
    "trash": {}
}
```

#### `menus.json`

```json
{
    "bars": [
        {
            "id": 1,
            "name": "Menu Bar",
            "items": [
                {"link": 32001},
                {"link": 32002}
            ]
        }
    ],
    "menus": [
        {
            "link": 32001,
            "title": ":xliff:CommonMenuFile",
            "items": [
                {
                    "title": ":xliff:CommonMenuItemQuit",
                    "shortcutAccel": true,
                    "shortcutKey": "Q",
                    "action": "quit"
                }
            ]
        },
        {
            "link": 32002,
            "title": ":xliff:CommonMenuEdit",
            "items": [
                {
                    "title": ":xliff:CommonMenuItemUndo",
                    "shortcutAccel": true,
                    "shortcutKey": "Z",
                    "action": "undo"
                },
                {"title": "(-", "isSeparator": true},
                {
                    "title": ":xliff:CommonMenuItemCut",
                    "shortcutAccel": true,
                    "shortcutKey": "X",
                    "action": "cut"
                },
                {
                    "title": ":xliff:CommonMenuItemCopy",
                    "shortcutAccel": true,
                    "shortcutKey": "C",
                    "action": "copy"
                },
                {
                    "title": ":xliff:CommonMenuItemPaste",
                    "shortcutAccel": true,
                    "shortcutKey": "V",
                    "action": "paste"
                },
                {
                    "title": ":xliff:CommonMenuItemSelectAll",
                    "shortcutAccel": true,
                    "shortcutKey": "A",
                    "action": "selectAll"
                }
            ]
        }
    ]
}
```

#### `roles.json`

```json
{
    "forceLogin": false,
    "restrictedByDefault": false,
    "privileges": [],
    "roles": [],
    "permissions": {
        "allowed": [
            {
                "applyTo": "ds",
                "type": "datastore",
                "read": [],
                "create": [],
                "update": [],
                "drop": [],
                "execute": [],
                "promote": []
            }
        ]
    }
}
```

#### `settings.4DSettings`

```xml
<?xml version="1.0" encoding="UTF-8"?>
<preferences stamp="2">
    <com.4d>
        <compiler>
            <options target="all"/>
        </compiler>
    </com.4d>
</preferences>
```

#### `backup.4DSettings`

```xml
<?xml version="1.0" encoding="UTF-8" standalone="no" ?>
<Preferences4D xmlns="http://www.4d.com/namespace/reserved/2004/backup">
  <Backup>
    <Settings>
      <Scheduler>
        <Frequency>Never</Frequency>
      </Scheduler>
    </Settings>
  </Backup>
</Preferences4D>
```

---

## Automated Testing with tool4d

### What is tool4d?

- A CLI version of 4D designed for CI/CD
- **No license activation required**
- Must match the `compatibilityVersion` of the test project

### Running Tests

```bash
/path/to/tool4d --dataless --startup-method=test_all --project=/path/to/{name}.4DProject
```

| Flag | Description |
|---|---|
| `--dataless` | No data file (empty data path). Suitable for tests that don't need records. |
| `--startup-method` | 4D method to execute at startup |
| `--project` | Path to the `.4DProject` file |

### Exit Behavior

- **PASS**: stdout contains "PASS", exit code 0
- **FAIL**: ASSERT triggers a dialog → headless auto-abort → no "PASS" output. The exit code can
  still be `0` (observed with tool4d 21.2 on macOS), so a local script must check for the exact
  `PASS` line, as the generated tool4d action does, not only the exit status

Prove the runner negatively in the actual target host: temporarily insert
`ASSERT(False)` before the success marker and require the harness to fail with
no exact `PASS` line, then restore and rerun. Redis also observed assertion
failure with exit `0` on arm64 tool4d 21.0 build 21.100301. Do not install an
assertion/error handler that logs and resumes through `PASS`; if a handler is
necessary, propagate a failed-test state and suppress the success marker.
Preserve **both** zero exit status and exact `PASS`, including its line ending.
See the [qualification matrix](../../docs/plugin-pipeline.md#qualification-and-evidence)
for what offline host tests do and do not establish.

### Download URLs

```
https://resources-download.4d.com/release/{branch}/{version}/latest/{platform}/tool4d_{suffix}.tar.xz
```

| Parameter | Examples |
|---|---|
| branch | `21.x`, `20.x` |
| version | `21.1`, `21 R2` |
| platform | `win`, `mac` |
| suffix | `win`, `x86_64`, `arm64` |

No authentication required for download.

---

## GitHub Actions CI/CD

Use the [canonical pipeline contract](../../docs/plugin-pipeline.md) and tracked
[`test.yml.in`](../../templates/plugin-pipeline/test.yml.in). **Build and Test**
runs on push, pull request, manual dispatch, and reusable workflow calls. It
builds immutable-revision native inputs, requires zero exit status and an exact
`PASS` from tool4d, and validates the combined package before smoke testing.

---

## GitHub Actions — Release Workflow

[`bump-version.yml.in`](../../templates/plugin-pipeline/bump-version.yml.in)
defines **Bump version**: manual default-branch dispatch, `patch`/`minor`/`major`
selector, and a validated `VERSION` commit without a tag.

[`release.yml.in`](../../templates/plugin-pipeline/release.yml.in) defines
**Build**: explicit release dispatch from the default branch, no
inputs, read-only source/version/release/tag preflight before native work,
same-revision reusable tests, Windows Artifact Signing before macOS bundle
signing/notarization, final package
acceptance, and verified draft publication. It creates `vVERSION` only at
publication. No PAT or tag-event chaining is required.

Generate both workflows through the canonical generator; do not duplicate their
implementation in project guidance. Credential setup below is separate from
release authorization. Plugin repositories are not yet enrolled in the central
Windows signer; see the [signing prerequisites and qualification gate](../../docs/plugin-pipeline.md#windows-artifact-signing).
The Apple helper does not configure Azure.

### Required GitHub Secrets for Release

The [canonical release template](../../templates/plugin-pipeline/release.yml.in)
uses the following secrets, configured in **Settings → Secrets and variables →
Actions** or its signing environment. Inspect the **actual target repository's
workflow** first: unsigned or Windows-only workflows may need none. This
tutorial's `main` branch has no active release workflow; do not add secrets here.

| Secret | Description |
|---|---|
| `APPLE_DEVELOPER_ID_CERTIFICATE` | Base64-encoded Developer ID Application `.p12` certificate **including its private key** |
| `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD` | Password used when exporting the `.p12` file |
| `KEYCHAIN_PASSWORD` | Independent password for the temporary CI keychain, not the `.p12` or Apple account password |
| `NOTARYTOOL_APPLE_ID` | Apple account email authorized for notarization |
| `NOTARYTOOL_TEAM_ID` | Your Apple Developer Team ID (10-character alphanumeric, visible in Apple Developer portal) |
| `NOTARYTOOL_PASSWORD` | Apple **app-specific password**, not the account password; generate at [appleid.apple.com](https://appleid.apple.com/account/manage) → Sign-In and Security → App-Specific Passwords |

The `test.yml` and `bump-version.yml` templates do not require these signing secrets. Some target workflows additionally use `CODESIGN_APPLE_ID`: this is a Developer ID Application **signing identity or certificate SHA-1 fingerprint**, **not an email address**. The helper below sets exactly the six table entries, not this additional secret; follow the target workflow for any other requirements.

#### User-run credential setup

**Agents may inspect only names and timestamps** with `gh secret list --repo OWNER/REPO`. Never run the helper, `gh secret set`, or credential/Keychain commands as an agent; never read credential values or Keychain items, choose a certificate, or ask for secrets in chat. The user chooses the certificate and runs uploads in their own terminal. Never print, log, commit, or send secret values in chat; do not enable shell tracing (`set -x`).

1. Inspect the actual workflow first, then check names and timestamps:

   ```sh
   gh secret list --repo OWNER/REPO
   ```

2. If that workflow needs the six secrets, use the tracked [helper](../../scripts/set-release-secrets.sh) from the **canonical template checkout root**. It requires macOS, zsh, the `security` CLI, OpenSSL, and an authenticated GitHub CLI with permission to set repository secrets. No particular `~/.copilot` installation is needed.

   For first-time setup with no stored certificate, export a **Developer ID Application certificate with its private key** as `.p12` from Keychain Access. The user chooses the file and its export password:

   ```sh
   CERT_P12=/path/to/DeveloperID.p12 ./scripts/set-release-secrets.sh OWNER/REPO
   ```

   The helper stores values in the macOS login Keychain under service `4d-plugin-release`, using each exact secret name as its account. Missing non-certificate values are entered twice through hidden Keychain input. Keep the login Keychain available as the user's default Keychain.

3. For another repository, **reuse the existing service and certificate** rather than assuming each repo needs a new certificate:

   ```sh
   ./scripts/set-release-secrets.sh OWNER/REPO
   ./scripts/set-release-secrets.sh OWNER/REPO OWNER/SECOND-REPO
   ```

   Only use the user-selected `CERT_P12` override when no certificate is stored or when replacing it. The helper opens the certificate with the stored password, displays its subject and expiry, and asks the user to confirm before uploading. It does **not** explicitly verify private-key presence, enforce the Developer ID Application certificate type, or reject expired certificates. The user must check these; a successful helper run is not proof that signing/notarization will succeed.

4. To replace a stored value, the **user** deletes the item by **service and account**, not its display name, and reruns the helper:

   ```sh
   security delete-generic-password -s 4d-plugin-release -a SECRET_NAME
   ./scripts/set-release-secrets.sh OWNER/REPO
   ```

   Replace `SECRET_NAME` with the exact table entry. For certificate replacement, rerun with the user-selected `CERT_P12` path. If the export password changes, also replace `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD`. Replacing shared local items affects future uploads to any repo using the service; it does not automatically change secrets already uploaded elsewhere.

5. After the user reports completion, check secret names and timestamps again. Uploads overwrite the six target repository secrets sequentially; a failure may leave a partially updated repo or set of repos. Resolve the reported error and rerun for the intended targets. **Credential setup is not release permission**: publication requires separate user authorization. Follow actual workflow filenames, dispatch inputs, tags, and triggers; do not infer a `release.yml`, `tag` input, `v` prefix, or PAT requirement from these templates.

The helper temporarily decodes the certificate into a restrictive-permission file (`umask 077`) and removes it on exit. Secret values are passed to `gh secret set` via stdin, never printed by the helper. macOS Keychain writes use the `security` CLI; its command-line interface is not a guarantee against local process inspection. Run only in a trusted user terminal, not CI or an agent session.

#### Credential troubleshooting

- **Missing or misnamed secrets:** for `SecKeychainItemImport: Unable to decode`, first check the target workflow's exact secret names and their timestamps. Missing/misnamed credentials are not plugin source-code failures; do not patch source code to fix them.
- **Certificate/password mismatch:** an incorrect passphrase during import, or the helper's inability to open the stored certificate, may mean the `.p12` and password do not match. The user replaces the relevant service/account item or supplies the correct user-selected `CERT_P12`, then checks new repository secret timestamps.
- **Legacy PKCS#12 encryption:** OpenSSL 3 can reject legacy RC2/3DES encryption. The helper retries certificate inspection with `-legacy`; LibreSSL may not support this flag. If both attempts fail, check the pair and the installed OpenSSL implementation; the user may need OpenSSL 3 with its legacy provider or a compatible re-export. The helper's generic failure does not distinguish these causes.
- **Local Keychain access:** failed lookups can also reflect a locked/inaccessible Keychain, not just absent items. The helper prompts for a missing non-certificate value only on `security`'s item-not-found status (44); other lookup errors stop setup with an explicit diagnostic. Resolve local access errors before replacing credentials. Writes and uploads stop on errors; never treat failure as successful setup.

This section is the canonical setup guidance; the tracked script is its implementation, not a second skill copy. Synchronizing an installed local skill/wrapper can be a later, separately authorized step; do not edit installed `~/.copilot/skills` files as part of repository setup.

Maintainers can validate the bundled helper without real credential operations:

```sh
zsh -n scripts/set-release-secrets.sh
python3 -m unittest discover -s scripts/tests -p 'test_*.py'
```

The tests use isolated mocked `security`, `gh`, and `openssl` commands and synthetic dummy values only.

### CI Caveats

- **`fail-fast: false`** — run both platforms independently so you see all failures
- **CMake on Windows** — use `pwsh` shell; do NOT hardcode `-G "Visual Studio 17 2022"` — use `-A x64` alone so CMake auto-detects the installed VS version (runners update frequently)
- **Universal binary** — pass `-DCMAKE_OSX_ARCHITECTURES="arm64;x86_64"` for release builds
- **Submodules** — use `submodules: recursive` and `fetch-depth: 0` in checkout action. Shallow clones (`--depth=1`) can fail to materialize files in submodule subdirectories (especially on Windows).
- **Version management** — `bump-version.yml` reads/writes a `VERSION` file, not project files
- **Codesign acceptance** — the canonical system-library-only profile verifies
  the bundle, Mach-O and DMG with `codesign --verify --strict`, checks Developer ID
  authority/team/timestamp/runtime, and requires notarization and Gatekeeper
  acceptance. Historical failures involving other bundle layouts do not justify
  deleting these gates. Third-party libraries must be linked statically through
  the [static dependency profile](../../docs/plugin-pipeline.md#static-third-party-dependency-profile);
  bundled dylibs/DLLs are unsupported and fail closed.
- **Windows imports** — the packaged 4DX may import only system DLLs; the VC++
  runtime (`VCRUNTIME*`, `MSVCP*`) is rejected, so build with the static CRT (`/MT`).

---

## README Template

Generate a `README.md` in the project root with the following structure. Replace `{name}`, `{description}`, command signatures, and examples with the actual plugin details. Adapt the CI/CD and secrets sections to the actual workflows: the signing example below is not mandatory for unsigned or Windows-only projects.

````markdown
# {name}

English | [日本語](README.ja.md)

{description}

## Requirements

- 4D v21.1 or later (compatible with the `compatibilityVersion` in `.4DProject`)

## Installation

Download the latest release from the [Releases](../../releases) page.

### macOS & Windows (single download)

1. Download the `.zip` from the release
2. Extract to get the `{name}.bundle` folder
3. Copy the `.bundle` into your 4D application's **Plugins** folder (or your database's **Plugins** folder)
4. Restart 4D

### macOS only (notarized DMG)

1. Download the `.dmg` from the release
2. Mount it and copy the `.bundle` into your **Plugins** folder
3. Restart 4D

## Commands

### `{CommandName}`

```4d
// Syntax from manifest.json, e.g.:
$result:={CommandName}($arg1; $arg2)
```

| Parameter | Type | Description |
|---|---|---|
| `$arg1` | Text | Description of first argument |
| `$result` | Text | Description of return value |

**Example:**

```4d
$result:={CommandName}("example input")
ASSERT($result="expected output")
```

{repeat for each command}

## Constants

{if the plugin defines constants in constants.xlf, list them here}

| Constant | Type | Value | Description |
|---|---|---|---|
| `Constant Name` | Longint | 1 | Description |

## Building from Source

### Prerequisites

- CMake 3.20+
- Xcode (macOS) or Visual Studio 2022 (Windows)

### Clone

```bash
git clone --recurse-submodules https://github.com/{owner}/{repo}.git
cd {repo}
```

### Build (macOS)

```bash
cd {name}
mkdir -p cmake-build && cd cmake-build
cmake .. -DCMAKE_BUILD_TYPE=Release
cmake --build .
```

### Build (Windows)

```pwsh
cd {name}
mkdir cmake-build; cd cmake-build
cmake .. -A x64
cmake --build . --config Release
```

### Run Tests

Requires [tool4d](https://developer.4d.com/docs/Admin/cli/) (free, no license needed):

```bash
/path/to/tool4d --dataless --startup-method=test_all --project=$(pwd)/{name}-test/Project/{name}.4DProject
```

Record host version/build, OS/architecture, backend version, commands exercised
and remaining gates. Distinguish native/fixture tests, offline tool4d tests,
live-backend host acceptance and packaged-host smoke tests. Require exit status
0 **and an exact `PASS` line**; the command's exit status alone is insufficient.

## CI/CD

The release-facing actions are **Bump version** and **Build**; unsigned checks are separate:

| Workflow | Trigger | Purpose |
|---|---|---|
| `test.yml` | Push / PR / manual / reusable | Build, test and validate same-revision artifacts |
| `bump-version.yml` | Manual, default branch only | Bump `VERSION` and commit; no tag |
| `release.yml` (**Build**) | Manual, default branch only; no inputs | Preflight immutable source/version/release/tag, reuse tests, sign, notarize, verify, draft and publish `vVERSION` |

### Required Secrets (for `release.yml` only)

Configure these in **Settings → Secrets and variables → Actions**:

| Secret | Description |
|---|---|
| `APPLE_DEVELOPER_ID_CERTIFICATE` | Base64-encoded Developer ID Application `.p12` including its private key |
| `APPLE_DEVELOPER_ID_CERTIFICATE_PASSWORD` | Password for the `.p12` export |
| `KEYCHAIN_PASSWORD` | Independent password for the CI runner's temporary keychain |
| `NOTARYTOOL_APPLE_ID` | Apple ID email for notarization |
| `NOTARYTOOL_TEAM_ID` | Apple Developer Team ID (10-char alphanumeric) |
| `NOTARYTOOL_PASSWORD` | Apple app-specific password, not the account password |

## License

{license}
````

### Japanese README (`README.ja.md`)

Ship a Japanese translation next to the English `README.md`. English stays the
primary, canonical text; `README.ja.md` follows it.

- **Language switcher.** The line under the title is `English | [日本語](README.ja.md)`
  in `README.md` and `[English](README.md) | 日本語` in `README.ja.md`.
- **Same structure.** Keep the same sections in the same order, so both files have
  the same headings, code blocks and links. Translate headings, prose and table
  text, and anchors that point at translated headings (for example
  `[アップグレード](#アップグレード)`).
- **Do not translate:** code blocks, commands, file paths, command and constant
  names, syntax tokens, UTIs, secret names, workflow and button names, and UI
  labels the plugin or app actually shows. Comments in code blocks may be translated
  when they explain a command to the reader; leave comments that describe code
  identifiers (for example a source-tree diagram) in English.
- **Use 4D's Japanese terms** as the Japanese 4D documentation uses them: データファイル,
  ストラクチャファイル, テーブル, フィールド, レコード, リレーション, 主キー, インデックス,
  ジャーナル, セレクション, フォーミュラ, ピクチャー, 読み込み・書き出し, コンポーネント, プラグイン.
- **Keep it in sync.** Any change to `README.md` updates `README.ja.md` in the same
  commit or PR. Before committing, fetch and rebase first: README changes that land
  on the remote in the meantime must be translated too, not only your own. A quick
  check that nothing was dropped:

  ```bash
  for f in README.md README.ja.md; do
    echo "$f: $(grep -c '^#' "$f") headings, $(grep -c '^```' "$f") fences, $(grep -o '](http[^)]*)' "$f" | sort -u | wc -l) links"
  done
  ```

---

## Common Pitfalls

### 1. Plugin not recognized by 4D (macOS)

**Symptom**: `nm -g` shows only `_PluginMain`, missing `_FourDPackex` and `_gCall4D`.

**Cause**: `4DPluginAPI.c` is not being compiled. The SDK's `PBXFileSystemSynchronizedRootGroup` is not associated with the build target.

**Fix**: Add `fileSystemSynchronizedGroups` to the `PBXNativeTarget` section of the pbxproj.

### 2. Linker errors for CoreGraphics (macOS)

**Symptom**: `Undefined symbols: _CGContextScaleCTM, _CGContextTranslateCTM`

**Cause**: SDK uses CoreGraphics functions in `PA_UseQuartzAxis` / `PA_UseQuickdrawAxis`.

**Fix**: Link `CoreGraphics.framework` in the Xcode project.

### 3. `localtime` deprecation (Windows)

**Symptom**: MSVC error: `'localtime': This function or variable may be unsafe`

**Fix**: Use `localtime_s` on Windows with `#ifdef _WIN32`.

### 4. `msbuild` not found in CI

**Symptom**: `msbuild: command not found` in GitHub Actions.

**Cause**: `microsoft/setup-msbuild` adds msbuild to PATH for PowerShell, not bash.

**Fix**: Use `shell: pwsh` for the Windows build step.

### 5. Duplicate plugin names

**Symptom**: Plugin not loaded, no error message.

**Cause**: Another plugin with the same `name` in manifest.json is installed.

**Fix**: Ensure the `name` field is unique.

### 6. wchar_t size mismatch

**Pitfall**: Using `L"string"` for `PA_Unichar` buffers.

**Why**: `PA_Unichar` is `unsigned short` (16-bit). On macOS, `wchar_t` is 32-bit. `L"string"` produces 32-bit characters on macOS.

**Fix**: Widen ASCII manually: `result[i] = (PA_Unichar)ascii_char;`

### 7. CRT mismatch with third-party libraries (Windows)

**Symptom**: `error LNK2038: mismatch detected for 'RuntimeLibrary': value 'MD_DynamicRelease' doesn't match value 'MT_StaticRelease'`

**Cause**: The plugin uses static CRT (`/MT`) but a third-party library added via `add_subdirectory` defaults to dynamic CRT (`/MD`).

**Fix**: Set `CMAKE_MSVC_RUNTIME_LIBRARY` globally **before** `add_subdirectory` so all targets use the same CRT:

```cmake
if(WIN32)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>" CACHE STRING "" FORCE)
endif()
```

### 8. CMake generator mismatch on CI (Windows)

**Symptom**: `Visual Studio 17 2022 could not find any instance of Visual Studio`

**Cause**: GitHub runner images update frequently; `windows-latest` may ship VS 2026 while the workflow hardcodes VS 2022.

**Fix**: Omit `-G` and use only `-A x64`. CMake auto-detects the installed VS version:

```cmake
cmake .. -A x64
```

### 9. Plugin loads but "License or privilege error" (macOS)

**Symptom**: `tool4d.4DRT [-9949] License or privilege error. (PluginName (1.0))`

**Cause**: CMake's default Info.plist sets `CFBundlePackageType` to `APPL`. 4D requires `BNDL`.

**Fix**: Create `Info.plist.in` with `<string>BNDL</string>` and reference it in CMakeLists.txt:
```cmake
MACOSX_BUNDLE_INFO_PLIST "${CMAKE_SOURCE_DIR}/Info.plist.in"
```

### 10. Plugin command gets file path but can't open file (macOS)

**Symptom**: `std::ifstream(path)` fails even though 4D's `Test path name` says the file exists.

**Cause**: 4D's `Get 4D folder` returns HFS-style paths (`:` separated). C/C++ `fopen`/`ifstream` need POSIX paths (`/` separated).

**Fix**: In the 4D test method, wrap paths with `Convert path system to POSIX()`:
```4d
$path:=Convert path system to POSIX(Get 4D folder(Current resources folder))+"file.html"
```

The same applies to `Folder`/`File` objects made from a filesystem name.
`Folder(fk database folder).path` is a 4D filesystem path (`/PACKAGE/...`), not a
POSIX path, so native code reports the folder as missing. Make the object from its
platform path first; its `.path` is then a real POSIX path on macOS and a
`C:/...` path that Windows file APIs accept:
```4d
var $folder : 4D.Folder
$folder:=Folder(fk database folder).folder("models")
$folder:=Folder($folder.platformPath; fk platform path)
$path:=$folder.path  // "/Users/.../models/", not "/PACKAGE/models/"
```

### 11. Third-party library fails to compile on MSVC with `constexpr` errors (C3615)

**Symptom**: MSVC error `C3615: constexpr function '...' cannot result in a constant expression` in a third-party header (e.g., litehtml's `pixel_type.h` using `std::abs` in `constexpr` operators).

**Cause**: The library marks functions as `constexpr` that call standard library functions (like `std::abs`) which MSVC does not consider `constexpr`, even in C++20. The C++ standard only requires `constexpr` math functions in C++23.

**What does NOT work**:
- `set_target_properties(lib PROPERTIES CXX_STANDARD 20)` — MSVC still rejects `std::abs` in constexpr context
- `target_compile_options(lib PRIVATE /std:c++20)` — conflicts with the `/std:c++17` flag from `CXX_STANDARD` property

**Fix**: Patch the offending header at CMake configure time, replacing `constexpr` with `inline`:
```cmake
add_subdirectory("${LITEHTML_DIR}" "${CMAKE_BINARY_DIR}/litehtml")
if(MSVC)
    file(READ "${LITEHTML_DIR}/include/litehtml/pixel_type.h" _pixel_src)
    string(REPLACE "constexpr bool operator==" "inline bool operator==" _pixel_src "${_pixel_src}")
    string(REPLACE "constexpr bool operator!=" "inline bool operator!=" _pixel_src "${_pixel_src}")
    string(REPLACE "constexpr bool operator<"  "inline bool operator<"  _pixel_src "${_pixel_src}")
    string(REPLACE "constexpr bool operator>"  "inline bool operator>"  _pixel_src "${_pixel_src}")
    string(REPLACE "constexpr bool operator<=" "inline bool operator<=" _pixel_src "${_pixel_src}")
    string(REPLACE "constexpr bool operator>=" "inline bool operator>=" _pixel_src "${_pixel_src}")
    file(WRITE "${LITEHTML_DIR}/include/litehtml/pixel_type.h" "${_pixel_src}")
endif()
```

This approach is generalizable: when a third-party header uses `constexpr` with standard library functions that MSVC rejects, patch the header with `file(READ)` / `string(REPLACE)` / `file(WRITE)` in CMake.

### 12. Windows link errors with static third-party library (`__declspec(dllimport)`)

**Symptom**: Linker warnings or errors about importing symbols that should be statically linked (e.g., unresolved `__imp_archive_*` symbols).

**Cause**: Many libraries (e.g., libarchive, libcurl) auto-detect DLL vs static via a preprocessor define. Their header uses `__declspec(dllimport)` by default on Windows, assuming you link the shared library.

**Fix**: Define the library's `*_STATIC` macro on your plugin target:
```cmake
if(WIN32)
    target_compile_definitions(${PLUGIN_NAME} PRIVATE LIBARCHIVE_STATIC)
endif()
```

Common examples: `LIBARCHIVE_STATIC`, `CURL_STATICLIB`, `LIBXML_STATIC`, `PCRE2_STATIC`.

### 13. Minimizing third-party library build scope

When integrating a large library (like libarchive, libcurl, etc.) via `add_subdirectory`, disable all optional features you don't need **before** the `add_subdirectory` call:

```cmake
# Example: libarchive — disable tools, tests, and optional dependencies
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(ENABLE_TAR OFF CACHE BOOL "" FORCE)
set(ENABLE_CPIO OFF CACHE BOOL "" FORCE)
set(ENABLE_CAT OFF CACHE BOOL "" FORCE)
set(ENABLE_TEST OFF CACHE BOOL "" FORCE)
set(ENABLE_INSTALL OFF CACHE BOOL "" FORCE)
# Disable optional deps that would require external packages:
set(ENABLE_OPENSSL OFF CACHE BOOL "" FORCE)
set(ENABLE_LZMA OFF CACHE BOOL "" FORCE)
add_subdirectory("${LIB_DIR}" "${CMAKE_BINARY_DIR}/libname")
```

This reduces build time, avoids missing-dependency errors on CI, and keeps the plugin self-contained. Only enable what you actually use.

### 14. Do NOT dispose returned pictures

`PA_ReturnPicture` takes ownership of the `PA_Picture`. Calling `PA_DisposePicture` after `PA_ReturnPicture` causes a **use-after-free crash** deep in the 4D runtime (`VPicture::FromVPicture_Retain`). The same applies to other `PA_Return*` functions that take opaque handles — check whether the runtime takes ownership before disposing.

```c
// WRONG — crashes at runtime
PA_Picture pic = PA_CreatePicture(data, size);
PA_ReturnPicture(params, pic);
PA_DisposePicture(pic);  // use-after-free!

// CORRECT
PA_Picture pic = PA_CreatePicture(data, size);
PA_ReturnPicture(params, pic);
// runtime owns it now — do not dispose
```

### 15. PA_JsonParse SDK bug — crashes with eVK_Object

`PA_JsonParse` in older SDK revisions has a bug: when called with `eVK_Object`, it does **not** zero-initialize the `PA_Variable params[2]` array before calling `PA_SetStringVariable` / `PA_SetLongintVariable`. The uninitialized memory causes a crash in `GetLongOptParam` → `do_JSONParse`. The `eVK_ArrayObject` branch works because it calls `PA_CreateVariable` which zeroes the struct.

This depends on the SDK commit your submodule pins. The SDK at `cd97d18` (this
tutorial's pin) declares `PA_Variable params[2], result;`; the SDK at `ad7944b`
initializes it with `PA_Variable params[2] = {0}, result;`. The workaround below is
correct with either, so keep it unless you have checked your pinned
`4DPluginAPI.c`.

**Workaround:** bypass `PA_JsonParse` and call `PA_ExecuteCommandByID(1218, ...)` directly with `memset`-zeroed params:

```c
PA_Unistring jsonUstr = PA_CreateUnistring((PA_Unichar*)json16buf.data());

PA_Variable cmdParams[2];
memset(cmdParams, 0, sizeof(cmdParams));
PA_SetStringVariable(&cmdParams[0], &jsonUstr);
PA_SetLongintVariable(&cmdParams[1], eVK_Object);
PA_Variable result = PA_ExecuteCommandByID(1218, cmdParams, 2); // JSON Parse

PA_ReturnObject(params, PA_GetObjectVariable(result));
```

**Do NOT** call `PA_DisposeUnistring` on the string after passing it to JSON Parse — the runtime takes ownership.

### 16. macOS case-insensitive filesystem — submodule naming

On HFS+/APFS (default case-insensitive), directory names like `CLD2/` and `cld2/` refer to the **same** directory. If you name your plugin folder `CLD2` and add a git submodule at `cld2`, removing one destroys the other. **Fix:** use an unambiguous submodule name (e.g., `cld2-src`).

### 17. manifest.json object type is `J`, not `O` (parameters and return values)

The same letters are used for parameters (`&J`) and return values (`:J`): `J` is an
Object, `O` is a **BLOB**. `O` looks like "Object" but is not one.

**Parameters.** Declare an Object parameter as `&J` and read it with
`PA_GetObjectParameter`. With `&O`, 4D accepts the call without error, but the
object never reaches the plugin, so every option silently falls back to its
default. `4d-plugin-poppler` 1.4.0 shipped `PDF Convert(&O;&Y;&L;&L;&T;&T;&O):L`
with an options object as the 7th parameter: `{format: "png"}` still produced SVG,
and the command returned `0`. Changing the token to `&J` fixed it with no code
change. If a signature already uses `&O` for a BLOB, check that every other `&O`
in it is also meant to be a BLOB.

**Return values.** In 4D manifest syntax, the return type codes are:
- `T` — Text
- `L` — Longint / Integer
- Real — not verified as a return type (the working parameter token is `&8`, not `&R`)
- `J` — Object (JSON)
- `C` — Collection
- `P` — Picture
- `O` — **BLOB**, returned with `PA_ReturnBlob(params, data, length)`; not an object

Always use `:J` in the syntax string for commands that return an object, and `:O`
for a BLOB (`4d-plugin-phonon`'s `Phonon Synthesize(&L;&T;&J):O` returns WAV data
this way).

A Boolean return (`:B`) is not covered here: the SDK has no `PA_ReturnBoolean`
setter, and returning a Boolean has not been verified with the current runtime.
Prefer a Longint (`0`/`1`), or a command without a return value plus a status the
caller can read.

### 18. Windows cross-platform build issues

**a) `__attribute__((visibility("default")))` is GCC/Clang only.**
MSVC does not support it. Use a conditional macro:
```cpp
#if defined(_WIN32)
#define PLUGIN_EXPORT
#else
#define PLUGIN_EXPORT __attribute__((visibility("default")))
#endif

extern "C" PLUGIN_EXPORT
void PluginMain(PA_long32 selector, PA_PluginParameters params) { ... }
```

**b) `__declspec(dllexport)` conflicts with the SDK's `PluginMain` declaration.**
The SDK header already declares `PluginMain` as `extern "C"`. Adding `__declspec(dllexport)` causes C2375 (redefinition with different linkage). **Use a `.def` file instead:**
```
EXPORTS
    PluginMain
    FourDPackex
```
And in CMakeLists.txt:
```cmake
set_target_properties(${PROJECT_NAME} PROPERTIES
    LINK_FLAGS "/DEF:${CMAKE_CURRENT_SOURCE_DIR}/${PROJECT_NAME}.def"
)
```

**c) `-Wno-*` flags are invalid on MSVC.**
Use `/wd` equivalents: `/wd4267` (size_t to int), `/wd4244` (narrowing), `/wd4305` (truncation).

**d) `TARGET_BUNDLE_DIR` is macOS-only.**
Wrap all bundle-related CMake logic in `if(APPLE)`.

**e) Windows plugin folder structure:**
```
Plugins/
  PluginName/
    Contents/
      Windows64/
        PluginName.4DX
      Resources/
        manifest.json
```
This mirrors the macOS `.bundle` structure but as a plain folder hierarchy.

**f) Define `UNICODE` for the plugin, not for vendored C libraries.**
A C library that passes `char *` to `FindFirstFile` and its like does not compile when
`UNICODE` is defined for it. lexbor 3.0.1 failed this way with Clang 22. Set the
definitions `PRIVATE` on the plugin target, or undefine them for the library:
`target_compile_options(<library> PRIVATE /UUNICODE /U_UNICODE)`.

### 19. catalog.4DCatalog must not be empty

A minimal catalog with no tables must still contain the base element with `name`, `uuid`, `collation_locale`, a `DEFAULT_SCHEMA`, and `journal_file` settings:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE base SYSTEM "http://www.4d.com/dtd/2007/base.dtd" >
<base name="MyPlugin" uuid="012A4E2504C248BCB748603FA468B03B" collation_locale="en-gb">
	<schema name="DEFAULT_SCHEMA"/>
	<base_extra>
		<journal_file journal_file_enabled="false"/>
	</base_extra>
</base>
```

Note: the DTD is `base.dtd`, **not** `catalog_V1.0.dtd`. Generate a unique UUID for each project.

### 20. Homebrew libraries are single-architecture

Homebrew on Apple Silicon installs arm64-only libraries. When building a universal plugin (`x86_64;arm64`) that links a Homebrew library (e.g., PoDoFo), the linker will fail for x86_64. Solutions:
- Build arm64-only for local testing
- Build the library from source as universal for CI/release
- Use a submodule with `ExternalProject_Add` in CMake

### 21. SDK `4DPluginAPI.c` compilation warnings/errors

The SDK's `4DPluginAPI.c` may produce warnings or errors on modern compilers:
- `sLONG_PTR result = NULL;` causes `-Wint-conversion` error (pointer-to-integer)
- Multi-character constants `'OK'` and `'NO'` cause `-Wmultichar` warnings

Suppress these per-file in CMakeLists.txt:
```cmake
if(APPLE)
    set_source_files_properties("${SDK_DIR}/4DPluginAPI.c" PROPERTIES
        COMPILE_FLAGS "-Wno-int-conversion -Wno-multichar")
endif()
```

### 22. `PA_GetUnistringPtr` does not exist

The correct function name is `PA_GetUnistring` (returns `PA_Unichar*`). There is no `PA_GetUnistringPtr` in the SDK. The length function is `PA_GetUnistringLength`.

---

## Step-by-Step Checklist

Given a plugin specification (name, commands, constants, behavior):

### 1. Repository Setup
- [ ] Create repository
- [ ] Add `4D-Plugin-SDK` as git submodule
- [ ] Add any third-party library dependencies as git submodules
- [ ] Create `VERSION` file with initial version `1.0.0`
- [ ] Create `.gitignore`
- [ ] Commit

### 2. Project Files
- [ ] Create `{name}/` directory
- [ ] Create `{name}-4dplugin.h` with function declarations
- [ ] Create `{name}-4dplugin.cpp` with `PluginMain` stub and empty command functions
- [ ] Create `manifest.json` with command syntax
- [ ] Create `constants.xlf` with constant definitions

### 3. CMakeLists.txt and Info.plist.in
- [ ] Create `{name}/Info.plist.in` with `CFBundlePackageType = BNDL`
- [ ] Create `{name}/CMakeLists.txt` using the template (with `MACOSX_BUNDLE_INFO_PLIST`)
- [ ] Add third-party library via `add_subdirectory` if applicable
- [ ] Set include directories for third-party headers
- [ ] Link third-party libraries to the plugin target

### 4. 4D Test Project
- [ ] Create blank 4D project in `{name}-test/`
- [ ] Set `compatibilityVersion` in `.4DProject`
- [ ] Create `folders.json` with "Tests" virtual folder
- [ ] Create test methods with ASSERT statements
- [ ] Cover each parameter with a non-default value whose effect is asserted
- [ ] Take exact expected outputs from the wrapped library's own command-line tool
      (for example `md2html`, the `cmark-gfm` CLI), built from the pinned submodule,
      rather than writing them by hand
- [ ] Prove a failure is detected: run once with a deliberately wrong `ASSERT` and check
      that `PASS` is not printed (see [Exit Behavior](#exit-behavior)), then remove it
- [ ] Create `test_all.4dm` runner method
- [ ] Run tests locally with tool4d

### 5. C/C++ Implementation
- [ ] Implement command functions using SDK getters/setters
- [ ] Handle platform differences with `#ifdef _WIN32`
- [ ] Build on both platforms (or at least macOS for initial validation)
- [ ] Run tests

### 6. GitHub Actions Workflows
- [ ] Check this tutorial for fixes not yet on `main` before generating:
      `git -C <tutorial> fetch -q && git -C <tutorial> branch -r --no-merged origin/main`.
      Commits pushed to a branch after its PR was merged never reach `main` (the
      build-directory fix in miyako/4d-plugin-template#24 was missed this way, and two plugins generated from
      `main` failed at signing)
- [ ] Generate the three workflows and required helpers from canonical pipeline configuration
- [ ] Check generated files for drift; do not hand-author a competing pipeline
- [ ] Verify default-branch-only bump and explicit release dispatch behavior
- [ ] Verify CI passes

### 7. Documentation
- [ ] Create `README.md` using the template (see [README Template](#readme-template))
- [ ] Create `README.ja.md` and keep it in sync (see [Japanese README](#japanese-readme-readmejamd))
- [ ] Document required GitHub Secrets for release workflow
- [ ] Record tested configurations and remaining gates using the
      [qualification matrix](../../docs/plugin-pipeline.md#qualification-and-evidence)
- [ ] After authorized production publication, complete the
      [documentation handoff](../../docs/plugin-pipeline.md#post-release-documentation-handoff):
      verify public assets/receipts, refresh installation text and translations,
      and retain unqualified platform/backend cases

---

## Reference: Reusable GitHub Action for tool4d

For more complex setups, see: https://github.com/miyako/4D/blob/v1/.github/actions/tool4d-download/action.yml

This action handles:
- Platform detection (Windows/macOS)
- Architecture selection (x86_64/arm64)
- Version-specific URL formatting
- Download and extraction

---

## CMake-Based Project Generation (Recommended for Automation)

Instead of manually crafting Xcode `.pbxproj` and Visual Studio `.vcxproj` files, use CMake to generate both from a single `CMakeLists.txt`. This is the **recommended approach for agents** since CMake files are plain text and easy to generate programmatically.

### Info.plist.in Template (CRITICAL)

Create `{name}/Info.plist.in` — this is **required** for the plugin to be recognized by 4D. Without it, CMake defaults `CFBundlePackageType` to `APPL` and 4D will refuse to load the plugin with a "License or privilege error".

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>English</string>
    <key>CFBundleExecutable</key>
    <string>${MACOSX_BUNDLE_EXECUTABLE_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${MACOSX_BUNDLE_GUI_IDENTIFIER}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MACOSX_BUNDLE_SHORT_VERSION_STRING}</string>
    <key>CFBundleVersion</key>
    <string>${MACOSX_BUNDLE_BUNDLE_VERSION}</string>
</dict>
</plist>
```

### CMakeLists.txt Template

Place this in the `{name}/` directory alongside the source files:

```cmake
cmake_minimum_required(VERSION 3.20)

# Set the plugin name — change this for your project
set(PLUGIN_NAME "{name}" CACHE STRING "Plugin name")

project(${PLUGIN_NAME} LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_C_STANDARD 17)

# VERSION must also drive the bundle accepted by the generated pipeline.
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/../VERSION" PLUGIN_VERSION)
string(STRIP "${PLUGIN_VERSION}" PLUGIN_VERSION)
if(NOT PLUGIN_VERSION MATCHES "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$")
    message(FATAL_ERROR "VERSION must be a numeric semantic version")
endif()

# --- SDK paths ---
set(SDK_DIR "${CMAKE_SOURCE_DIR}/../4D-Plugin-SDK/4D Plugin API")

# --- Static CRT on Windows (MUST be set before add_subdirectory for third-party libs) ---
if(WIN32)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>" CACHE STRING "" FORCE)
endif()

# --- Source files ---
set(PLUGIN_SOURCES
    ${PLUGIN_NAME}-4dplugin.cpp
    "${SDK_DIR}/4DPluginAPI.c"
)

set(PLUGIN_HEADERS
    ${PLUGIN_NAME}-4dplugin.h
    "${SDK_DIR}/4DPluginAPI.h"
    "${SDK_DIR}/EntryPoints.h"
    "${SDK_DIR}/PublicTypes.h"
    "${SDK_DIR}/PrivateTypes.h"
    "${SDK_DIR}/Flags.h"
)

set(PLUGIN_RESOURCES
    manifest.json
    constants.xlf
)

# --- Platform-specific target setup ---
if(APPLE)
    # macOS: create a .bundle
    add_library(${PLUGIN_NAME} MODULE ${PLUGIN_SOURCES} ${PLUGIN_HEADERS} ${PLUGIN_RESOURCES})

    set_target_properties(${PLUGIN_NAME} PROPERTIES
        BUNDLE TRUE
        BUNDLE_EXTENSION "bundle"
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_SOURCE_DIR}/Info.plist.in"
        MACOSX_BUNDLE_GUI_IDENTIFIER "com.4d.${PLUGIN_NAME}"
        MACOSX_BUNDLE_BUNDLE_VERSION "${PLUGIN_VERSION}"
        MACOSX_BUNDLE_SHORT_VERSION_STRING "${PLUGIN_VERSION}"
    )

    # Copy resources into the bundle
    set_source_files_properties(${PLUGIN_RESOURCES} PROPERTIES
        MACOSX_PACKAGE_LOCATION Resources
    )

    # Link CoreGraphics (required by SDK for Quartz axis functions)
    find_library(COREGRAPHICS_FRAMEWORK CoreGraphics REQUIRED)
    target_link_libraries(${PLUGIN_NAME} PRIVATE ${COREGRAPHICS_FRAMEWORK})

    # Output to test project Plugins folder
    set_target_properties(${PLUGIN_NAME} PROPERTIES
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_SOURCE_DIR}/${PLUGIN_NAME}-test/Plugins"
        LIBRARY_OUTPUT_DIRECTORY_DEBUG "${CMAKE_SOURCE_DIR}/${PLUGIN_NAME}-test/Plugins"
        LIBRARY_OUTPUT_DIRECTORY_RELEASE "${CMAKE_SOURCE_DIR}/${PLUGIN_NAME}-test/Plugins"
    )

elseif(WIN32)
    # Windows: create a DLL with .4DX extension
    add_library(${PLUGIN_NAME} SHARED ${PLUGIN_SOURCES} ${PLUGIN_HEADERS})

    set_target_properties(${PLUGIN_NAME} PROPERTIES
        SUFFIX ".4DX"
        # Module definition file exports FourDPackex
        LINK_FLAGS "/DEF:\"${SDK_DIR}/4DPluginAPI.def\""
    )

    # Static CRT linkage
    set_property(TARGET ${PLUGIN_NAME} PROPERTY
        MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
    )

    # Output to test project Plugins folder (Windows structure)
    set(PLUGIN_OUT_DIR "${CMAKE_SOURCE_DIR}/${PLUGIN_NAME}-test/Plugins/${PLUGIN_NAME}/Contents/Windows64")
    set(RESOURCE_OUT_DIR "${CMAKE_SOURCE_DIR}/${PLUGIN_NAME}-test/Plugins/${PLUGIN_NAME}/Contents/Resources")

    set_target_properties(${PLUGIN_NAME} PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY "${PLUGIN_OUT_DIR}"
        RUNTIME_OUTPUT_DIRECTORY_DEBUG "${PLUGIN_OUT_DIR}"
        RUNTIME_OUTPUT_DIRECTORY_RELEASE "${PLUGIN_OUT_DIR}"
    )

    # Post-build: copy resources
    add_custom_command(TARGET ${PLUGIN_NAME} POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E make_directory "${RESOURCE_OUT_DIR}"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_SOURCE_DIR}/manifest.json"
            "${CMAKE_SOURCE_DIR}/constants.xlf"
            "${RESOURCE_OUT_DIR}"
        COMMENT "Copying manifest.json and constants.xlf to Resources"
    )
endif()

# --- Common settings ---
target_include_directories(${PLUGIN_NAME} PRIVATE "${SDK_DIR}")

# Compile 4DPluginAPI.c as C++
set_source_files_properties("${SDK_DIR}/4DPluginAPI.c" PROPERTIES LANGUAGE CXX)

# Unicode charset
target_compile_definitions(${PLUGIN_NAME} PRIVATE UNICODE _UNICODE)
```

### Building with CMake

**macOS:**
```bash
cd {name}
mkdir -p cmake-build && cd cmake-build
cmake .. -DCMAKE_BUILD_TYPE=Debug
cmake --build .
```

**Windows:**
```pwsh
cd {name}
mkdir cmake-build; cd cmake-build
cmake .. -A x64
cmake --build . --config Debug
```

### CI/CD with CMake

Use the tracked [pipeline templates](../../templates/plugin-pipeline) through
the [canonical generator](../../docs/plugin-pipeline.md). CMake finds the
compiler automatically; `microsoft/setup-msbuild` is not needed.

### Advantages for Automation

- Single `CMakeLists.txt` generates both platform projects
- Plain text format — easy to generate and modify programmatically
- No need to manage Xcode object IDs or MSBuild XML
- Adding source files requires editing one place, not two project files
- Cross-platform build commands are simple and well-documented

---

## Worked Example: CLD2 (Compact Language Detector 2) Plugin

This section documents a complete plugin built from scratch wrapping the [CLD2 library](https://github.com/CLD2Owners/cld2).

### Overview

- **Syntax:** `result:=CLD2(text)` — takes a text string, returns a JSON object with detected languages
- **Return value:** Object containing `language`, `language_code`, `is_reliable`, `text_bytes`, and a `candidates` array with top-3 language guesses (each with name, code, percent, score)
- **Plugin ID:** 31000, Command ID: 1

### Repository Structure

```
4d-plugin-CLD2/
├── .github/workflows/
│   ├── test.yml          # CI: build + test with tool4d
│   ├── release.yml       # Build, sign, notarize, create release
│   └── bump-version.yml  # Bump VERSION file
├── CLD2/                 # Plugin source folder
│   ├── CMakeLists.txt
│   ├── CLD2-4dplugin.cpp
│   ├── manifest.json
│   ├── Info.plist
│   └── CLD2-test/        # 4D test project
│       ├── Plugins/      # Pre-built plugin for testing
│       └── Project/
├── 4D-Plugin-SDK/        # Submodule
├── cld2-src/             # Submodule (NOT "cld2" — see Pitfall #16)
├── README.md
└── VERSION
```

### Key Implementation Details

**CLD2 API usage:**
```cpp
#include "compact_lang_det.h"
#include "lang_script.h"  // for LanguageCode(), LanguageName()

CLD2::Language language3[3];
int percent3[3];
double normalized_score3[3];
int text_bytes;
bool is_reliable;

CLD2::Language lang = CLD2::DetectLanguageSummary(
    utf8text, length, true,
    language3, percent3, normalized_score3,
    nullptr, &text_bytes, &is_reliable);
```

**JSON construction pattern:**
Build a UTF-8 JSON string manually (snprintf or string concatenation), convert to UTF-16, then use the `PA_ExecuteCommandByID(1218)` workaround (see Pitfall #15) to parse it into a 4D object.

**CMakeLists.txt notes:**
- SDK path: `${CMAKE_CURRENT_SOURCE_DIR}/../4D-Plugin-SDK/4D Plugin API`
- CLD2 sources: `${CMAKE_CURRENT_SOURCE_DIR}/../cld2-src/internal/*.cc` (full variant tables)
- Suppress CLD2 warnings: `-Wno-c++11-narrowing -Wno-writable-strings -Wno-unused-variable -Wno-tautological-undefined-compare`
- Post-build copy for `manifest.json`:

```cmake
set(PLUGIN_OUTPUT "${CMAKE_BINARY_DIR}/${PROJECT_NAME}.bundle")
add_custom_command(TARGET ${PROJECT_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "${PLUGIN_OUTPUT}/Contents/Resources"
    COMMAND ${CMAKE_COMMAND} -E copy
        "${CMAKE_CURRENT_SOURCE_DIR}/manifest.json"
        "${PLUGIN_OUTPUT}/Contents/Resources/manifest.json"
)
```

### Lessons Learned

1. **Submodule naming on macOS** — never use a name that differs only in case from your plugin folder (Pitfall #16)
2. **PA_JsonParse is buggy** — use direct `PA_ExecuteCommandByID(1218)` with zeroed params (Pitfall #15)
3. **Don't dispose strings passed to the runtime** — same ownership pattern as pictures (Pitfall #14)
4. **Object return type in manifest is `J`** — not `O` (Pitfall #17)
5. **Always use `PA_GetObjectVariable(result)`** — not `result.uValue.fObject` directly
6. **Deploy both binary AND manifest.json** to the test project's Plugins folder after builds
7. **Windows needs a `.def` file** for exports — `__declspec(dllexport)` conflicts with SDK header (Pitfall #18)
8. **Wrap all macOS-specific CMake** in `if(APPLE)` — frameworks, bundle properties, visibility flags (Pitfall #18)

---

## Worked Example: PDF to PDF/A-3 (PoDoFo) Plugin

This section documents a plugin that converts PDF to PDF/A-3 for Factur-X / ZUGFeRD compliance.

### Background: Factur-X and PDF/A-3

Factur-X is a Franco-German hybrid e-invoice standard (identical to ZUGFeRD 2.x). It combines a human-readable PDF with a machine-readable XML file embedded within a single PDF/A-3 document.

**PDF/A-3** (ISO 19005-3) is required because it is the only PDF/A variant that supports embedded file attachments. Converting a standard PDF to PDF/A-3 is the first step toward Factur-X compliance.

### Library Selection

Three approaches were evaluated for C/C++ PDF→PDF/A-3 conversion:

| Approach | License | Quality | Verdict |
|----------|---------|---------|---------|
| **Ghostscript C API** | AGPL ⚠️ | Excellent — battle-tested | Requires commercial license for proprietary use |
| **Ghostscript subprocess** | No linking ✅ | Excellent | Requires `gs` installed on user's machine |
| **PoDoFo** | LGPL ✅ | Sufficient for clean input | ✅ Selected — best license, works for 4D-generated PDFs |

**Key insight:** PDFs generated by 4D's printing system (Quartz on macOS, Microsoft Print to PDF on Windows) are already "clean" — embedded fonts, RGB color space, no transparency. So PoDoFo's approach of simply adding PDF/A-3 metadata and ICC OutputIntent is sufficient. Validated with **veraPDF**: 146 rules passed, 0 failed.

### Command

```
result:=PDF TO PDFA(inputPath; outputPath)
```

- Plugin ID: 32000, Command ID: 1
- Returns: `{"success": true/false, "code": 0, "message": "..."}`

### How the Conversion Works (PoDoFo)

1. Load the PDF with `PdfMemDocument::Load()`
2. Create XMP metadata stream declaring `pdfaid:part=3`, `pdfaid:conformance=B`
3. Read sRGB ICC profile from Resources, create ICC stream object with `N=3` (RGB)
4. Create OutputIntent dictionary (`GTS_PDFA1`, `sRGB IEC61966-2.1`)
5. Add OutputIntents array to catalog
6. Save with `PdfMemDocument::Save()`

### Repository Structure

```
4d-plugin-PDFA-PoDoFo/
├── .github/workflows/
│   ├── test.yml
│   ├── release.yml       # Explicit release dispatch
│   └── bump-version.yml
├── PDFA/
│   ├── CMakeLists.txt    # C++17, pkg-config for PoDoFo
│   ├── PDFA-4dplugin.cpp
│   ├── manifest.json
│   ├── Info.plist
│   ├── PDFA.def
│   ├── resources/
│   │   └── sRGB.icc      # Bundled ICC color profile
│   └── PDFA-test/
│       ├── Plugins/PDFA.bundle/
│       └── Project/
├── 4D-Plugin-SDK/         # Submodule
├── README.md, VERSION, LICENSE
```

### CMake Notes for PoDoFo

- Requires C++17: `set(CMAKE_CXX_STANDARD 17)`
- Find via pkg-config (macOS: `brew install podofo`) or vcpkg (Windows)
- Must suppress SDK warnings: `-Wno-int-conversion -Wno-multichar` (Pitfall #21)
- Homebrew PoDoFo is arm64-only — build arm64 for local testing (Pitfall #20)
- Windows: `vcpkg install podofo:x64-windows` + `-DCMAKE_TOOLCHAIN_FILE=.../vcpkg.cmake`

### ICC Color Profile

All approaches require an sRGB ICC profile. Sources:
- macOS system: `/System/Library/ColorSync/Profiles/sRGB Profile.icc`
- Free download: https://www.color.org/srgbprofiles.xalter

The profile is bundled in `Contents/Resources/sRGB.icc` and located at runtime via `CFBundleCopyResourcesDirectoryURL` (macOS) or `GetModuleFileNameA` (Windows).

### Validation

Use [veraPDF](https://verapdf.org/) to validate the output:

```bash
brew install verapdf
verapdf --flavour 3b output.pdf
```

Expected: `isCompliant="true"`, `failedRules="0"`.

### Lessons Learned

1. **PoDoFo adds metadata but doesn't fix non-compliant input** — works only because 4D's PDF output is already clean
2. **Homebrew libraries are arm64-only** on Apple Silicon — can't build universal without building from source (Pitfall #20)
3. **SDK `4DPluginAPI.c` needs warning suppression** on modern compilers (Pitfall #21)
4. **`PA_GetUnistring`** is the correct function name, not `PA_GetUnistringPtr` (Pitfall #22)
5. **catalog.4DCatalog** must have `base.dtd`, `name`, `uuid`, `DEFAULT_SCHEMA`, `journal_file` (Pitfall #19)
6. **Generated CI:** Use the two release actions and separate unsigned checks. Link PoDoFo
   statically through the
   [static dependency profile](../../docs/plugin-pipeline.md#static-third-party-dependency-profile)
   (vcpkg on Windows), with notices and license acknowledgments; the baseline
   supports only system-library linking.
7. **Version and release:** Commit `VERSION`, then explicitly dispatch release;
   do not add a PAT or manual tag step.
8. **veraPDF** is the industry-standard open-source PDF/A validator — use it to verify output compliance

### 23. Writing output strings via pointer parameters (`&Z`)

The modern 4D Plugin API has **no `PA_SetStringParameter`**. To write a string back to the caller from a plugin command:

1. **Manifest**: declare the parameter as `&Z` (Pointer), not `&T` (Text)
2. **4D caller**: passes `->$variable` syntax
3. **Plugin code**:

```cpp
PA_Pointer ptr = PA_GetPointerParameter(params, index);
if (!ptr) return;

PA_Unistring ustr = /* your PA_Unistring */;
PA_Variable var = PA_CreateVariable(eVK_Unistring);
PA_SetStringVariable(&var, &ustr);
PA_SetPointerValue(ptr, var);
// Do NOT call PA_DisposeUnistring or PA_ClearVariable after this!
```

**Critical rules:**
- Use `eVK_Unistring` (33), NOT `eVK_Text` (2). `PA_SetStringVariable` sets `fType = eVK_Unistring`. Using the wrong type causes a crash in 4D's `copycv_plugin`.
- Use `PA_CreateVariable(eVK_Unistring)` + `PA_SetStringVariable()` — never manually construct `PA_Variable` with `memset`/field assignment.
- After `PA_SetPointerValue`, 4D **owns** the variable content (SDK comment: *"do NOT call PA_ClearVariable after this call"*). Calling `PA_DisposeUnistring` after is a use-after-free crash.
- `PA_GetVariableParameter` is for reading the variable a pointer points to — it does NOT work for `&Z` pointer params. Use `PA_GetPointerParameter` instead.

### 24. Bundling third-party dylibs (macOS Apple Silicon)

When bundling third-party dylibs (e.g., Oracle Instant Client, OpenSSL, libcurl) alongside a plugin:

1. **Copy as versioned real files** — many libraries ship as symlinks (e.g., `libfoo.dylib` → `libfoo.dylib.1.2`). CMake `copy_if_different` follows symlinks and loses the versioned name. Copy explicitly with versioned target names.
2. **Do NOT use symlinks/aliases** in the plugin bundle — causes crashes in dyld.
3. **Change `@rpath` → `@loader_path`** using `install_name_tool -id` and `-change` on ALL dylibs. This makes the library resolve relative to the plugin binary, not the application.
4. **Re-sign after `install_name_tool`** — modifying a signed dylib invalidates its code signature. Apple Silicon enforces signatures. Run `codesign -fs -` (ad-hoc) after every `install_name_tool` invocation during local development.
5. **Fix the full dependency chain** — if library A depends on library B, both must have their install names and inter-library references changed to `@loader_path`. Use `otool -L` to inspect the chain.

### 25. Native pointers exceed PA_long32

Native library handles and pointers are `void*` (8 bytes on 64-bit) but `PA_long32` is only 4 bytes. Passing raw pointers as longint parameters silently truncates the upper 32 bits. Use an internal handle table that maps small `PA_long32` IDs (1, 2, 3, ...) to actual `void*` pointers. The table should be thread-safe (`std::mutex`).

### 26. CI/CD: macOS codesigning and notarization

Use the [canonical signing and package acceptance contract](../../docs/plugin-pipeline.md#configuration-and-acceptance)
and tracked helpers, not standalone certificate-import or publication recipes.
Keychain registration/restoration, cleanup, signature identity, notarization,
stapling, and final-byte checks are mandatory for the supported signing profile.

See [Required GitHub Secrets for Release](#required-github-secrets-for-release)
for user-only credential setup. Ad-hoc signatures are for development/test
layouts, never a production fallback.

### 27. CI/CD: vendored third-party libraries

Large third-party binaries (e.g., Oracle Instant Client, database drivers, crypto libraries) often cannot be committed to the repo due to licensing or size. Store them as GitHub Release assets under a dedicated tag (e.g., `vendor-libs`):

Generated CI supports only statically linked third-party libraries through the
[static dependency profile](../../docs/plugin-pipeline.md#static-third-party-dependency-profile);
prebuilt runtime libraries that must ship beside the plugin are unsupported. Do
not add ad-hoc download steps to generated workflows.

- Create platform-specific tarballs (e.g., `libs-macos-aarm64.tar.gz`, `libs-windows-x64.tar.gz`)
- CI downloads them with `gh release download <tag>`. No extra secrets needed — `GITHUB_TOKEN` has read access to the repo's own releases.

**Committable artifacts** (small, no license issue):
- Header files (`.h`) — type definitions and function declarations
- Import libraries (`.lib` on Windows) are small symbol stubs, but they bind the
  4DX to a DLL at run time. The generated pipeline's Windows import gate accepts
  only system DLLs, so an import library for a third-party DLL does not fit it.
  See [pitfall 37](#37-vendored-windows-libraries-must-match-headers-crt-and-toolset)
  for telling import, LTCG and static archives apart.

### 28. Test methods: no member access directly on a parameterless plugin command

`Phonon Get models.query("ref = :1"; $model)` does not parse: tool4d stops with
`[58] A ")" was expected.` before running anything, and the failing method is not
named. A plugin command whose syntax has no parameters cannot be followed by `.`;
assign its result first:

```4d
var $models : Collection
$models:=Phonon Get models
ASSERT($models.query("ref = :1"; $model).length=1)
```

Commands with parameters (`Phonon Get model info($model).voices`) are fine. To find
which method has a syntax error, run each test method as `--startup-method` on its own.

### 29. Test methods: `BLOB to text` offset must be a variable

The offset parameter of `BLOB to text` is passed by reference, so a literal (`0`)
is a syntax error, again reported only as `A ")" was expected`:

```4d
var $offset : Integer
ASSERT(BLOB to text($wav; UTF8 text without length; $offset; 4)="RIFF")
```

### 30. Statically linked Rust dependencies

A library written in Rust can be linked into the single Mach-O and 4DX like any
other static dependency (`4d-plugin-phonon` links the Phonon engine this way). Expose
a small C ABI from a crate with `crate-type = ["staticlib"]`, commit its
`Cargo.lock`, and let the plugin's CMake build it, so the generated pipeline needs
no extra steps:

- **Toolchain.** GitHub's macOS and Windows runners ship `rustup`/`cargo`. Run
  `rustup target add` at configure time for each target, since the runner has only
  the host target.
- **One build per architecture.** Build `aarch64-apple-darwin` and
  `x86_64-apple-darwin` from `CMAKE_OSX_ARCHITECTURES`, join them with `lipo`, and
  pass `MACOSX_DEPLOYMENT_TARGET` to cargo. Put `CARGO_TARGET_DIR` inside the build
  directory, and use `cargo build --release --locked`.
- **Static CRT on Windows.** Rust's MSVC target links the dynamic CRT unless told
  otherwise: set `RUSTFLAGS=-C target-feature=+crt-static`, or staging rejects
  `VCRUNTIME140.dll`. Setting `RUSTFLAGS` replaces any `.cargo/config.toml` flags, so
  add a CPU baseline there too if the library needs one.
- **System libraries.** List what to link with
  `cargo rustc --release --target <t> --crate-type staticlib -- --print native-static-libs`.
  For a typical crate closure this is `kernel32 ntdll userenv ws2_32 dbghelp` on
  Windows and `iconv` on macOS. Rust 1.78+ also imports `ProcessPrng` from
  `bcryptprimitives.dll` (System32, Windows 10+) through `raw-dylib`; it does not
  appear in that list. The staging allowlist accepts it from
  miyako/4d-plugin-template#21 on; before that, staging rejects every Rust plugin
  with `Non-system Windows import: bcryptprimitives.dll`.
- **Panics.** Unwinding across the C boundary aborts the host. Wrap every exported
  function in `std::panic::catch_unwind` and turn a panic into an error result.
- **Notices.** Declare the crate closure as one static-profile component whose
  license is the conjunction of the licenses in use, and generate its notice file
  from `cargo metadata` (normal dependencies only, without build scripts and
  procedural macros, which are not linked). See `phonon-core/third_party_notices.py`
  in `4d-plugin-phonon`.

```cmake
find_program(CARGO cargo HINTS "$ENV{HOME}/.cargo/bin" "$ENV{USERPROFILE}/.cargo/bin" REQUIRED)
set(CARGO_TARGET_DIR "${CMAKE_BINARY_DIR}/cargo")
# for each Rust target ${_t}:
list(APPEND CORE_COMMANDS COMMAND ${CMAKE_COMMAND} -E env ${CARGO_ENV}
    "CARGO_TARGET_DIR=${CARGO_TARGET_DIR}"
    "${CARGO}" build --release --locked --target ${_t} --manifest-path "${CORE_DIR}/Cargo.toml")
# macOS: COMMAND lipo -create <per-target .a> -output "${CORE_LIB}"
add_custom_command(OUTPUT "${CORE_LIB}" ${CORE_COMMANDS}
    DEPENDS ${CORE_SOURCES} "${CORE_DIR}/Cargo.toml" "${CORE_DIR}/Cargo.lock" VERBATIM)
add_custom_target(core_build DEPENDS "${CORE_LIB}")
add_dependencies(${PLUGIN_NAME} core_build)
```

### 31. Background threads, per-process errors and cleanup

A command that starts work in the background (playback, a long job) returns a small
Longint handle ([pitfall 25](#25-native-pointers-exceed-pa_long32)) and runs the work
on threads that never call the 4D runtime. Patterns that held up in
`4d-plugin-phonon`:

- **Join on deinit.** Handle `kDeinitPlugin` and `kServerDeinitPlugin` in
  `PluginMain`: signal every background task to stop, then join its threads and free
  every native handle. These selectors arrive when 4D quits or closes the project.
- **Never leave a joinable `std::thread`.** If `std::thread` construction throws
  part way through a loop, destroying the joinable threads already started calls
  `std::terminate` and takes 4D down. Catch the exception, finish the remaining work
  inline, and join what started.
- **Per-process error text.** For a `Get last error` style command, key the message
  by `PA_GetCurrentProcessNumber()` in a mutex-protected map, so each 4D process
  (cooperative or preemptive) reads its own, and erase the entry on `kCloseProcess`.
- **Threads you cannot stop.** Some libraries start worker pools that live for the
  life of the process (the Rust tensor library behind Phonon does). If 4D unloads
  the plugin, those idle threads would run unmapped code. Pin the module once, on
  `kInitPlugin` and before first use:

```cpp
#if defined(__APPLE__)
Dl_info info;
if (dladdr((const void *)&PluginMain, &info) && info.dli_fname)
    dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD | RTLD_NODELETE);  // keep the reference
#elif defined(_WIN32)
HMODULE module = nullptr;
GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                   (LPCWSTR)&PluginMain, &module);
#endif
```

- **Test without audio or devices.** CI runners may have no audio output or other
  devices. Give such commands a device-less mode (`output: "none"` in phonon, which
  paces playback in real time), and keep a real-device test that accepts either
  success or a clearly prefixed device error.

### 32. Wrapped libraries with global mutable state

`threadSafe: true` promises that the command is safe in preemptive processes, so it
covers the wrapped library too. Before declaring it, search the library for `static`
variables that are not `const` and check whether any is written after start-up.

cmark-gfm has one: the table of special inline characters (`SPECIAL_CHARS` in
`inlines.c`). Attaching an extension to a parser adds its characters (`~` for
strikethrough) and freeing the parser removes them, so two conversions running at the
same time can make each other miss an extension. Nothing crashes; the output is just
wrong. `4d-plugin-cmark-gfm` serializes conversions with one `std::mutex` and does not
call the 4D runtime while holding it. One-time registration (`cmark_gfm_core_extensions_ensure_registered`)
also belongs under the lock or in `std::call_once`.

tool4d runs the test project interpreted, where every process is cooperative, so the
test project cannot exercise preemptive use. The source check is the only evidence.

### 33. Upstream CMake projects too old for CMake 4

Some libraries declare `cmake_minimum_required(VERSION 3.0)` or similar. CMake 4 refuses
anything below 3.5, so `add_subdirectory` fails on current runners. Even with
`CMAKE_POLICY_VERSION_MINIMUM=3.5`, the old policy level leaves CMP0091 at OLD, so
`CMAKE_MSVC_RUNTIME_LIBRARY` ([pitfall 7](#7-crt-mismatch-with-third-party-libraries-windows))
is ignored: the library's Windows objects get the dynamic CRT, and staging rejects the 4DX
for importing `VCRUNTIME140.dll`.

Either set both policies before adding the project:

```cmake
set(CMAKE_POLICY_VERSION_MINIMUM 3.5)
set(CMAKE_POLICY_DEFAULT_CMP0091 NEW)
add_subdirectory("${LIB_DIR}" "${CMAKE_BINARY_DIR}/lib" EXCLUDE_FROM_ALL)
```

or, for a small C library, skip its CMake project: compile its `.c` files into a static
target in the plugin's own CMake and write the few headers its CMake would have
generated (`configure_file` for `config.h.in` and version headers, `file(WRITE)` for an
export header that defines the export macro as empty). `4d-plugin-cmark-gfm` does this;
it also avoids building the library's tools and tests.

For build-time `ExternalProject` libraries, imported targets alone do not ensure
downstream `find_package` succeeds. See
[private dependency discovery](../../docs/plugin-pipeline.md#private-build-time-dependency-discovery)
for scoped config/provider discovery and fail-fast interface checks before
editing dependency lists.

### 34. Test methods: `=` on Text ignores kana type, width and case

4D compares Text with its collation, not by character codes: `"か"="カ"`,
`"ｶﾞ"="ガ"`, `"Ａ"="A"` and `"a"="A"` are all `True`. An `ASSERT` that checks a
conversion with `=` therefore passes whatever the plugin returns. In
`4d-plugin-input-method-manager-v2` every kana-conversion assertion passed this way; the
deliberately wrong `ASSERT` from the [checklist](#4-4d-test-project) still printed `PASS`,
which is how it was found. Compare by character codes in a small helper:

```4d
//%attributes = {"invisible":true,"preemptive":"capable"}
#DECLARE($actual : Text; $expected : Text)
ASSERT(Compare strings($actual; $expected; sk char codes)=0; "expected \""+$expected+"\", got \""+$actual+"\"")
```

and call it as `assert_text(IM Convert kana("か"; IM kana katakana); "カ")`. Do the
deliberately wrong check with a value that differs only in kana type, width or case,
not only with an obviously different string.

### 35. tool4d warning printed on the `PASS` line

`LOG EVENT(Into system standard outputs; "PASS"; ...)` writes no line end. If tool4d
then prints a warning, it lands on the same line: on the Windows runner,
`4d-plugin-input-method-manager-v2` printed
`PASStool4d.APPL Cooperative process doesn't yield enough (executionTime=1911, ...)`
after a test that loaded a slow COM server, and the generated action, which requires an
exact `PASS` line, failed although every test had passed. End the line:

```4d
LOG EVENT(Into system standard outputs; "PASS"+Char(Line feed); Information message)
```

A line feed alone is enough on both platforms; the action still sees the exact `PASS`
line on Windows.

### 36. Portable adversarial network fixtures

When advertising `localhost`, listen on both IPv4 `127.0.0.1` and IPv6 `::1` if
DNS advertises both. Use the same port, IPv6-only socket mode where appropriate,
and service whichever listener is ready. Do not depend on refused-IPv6 fallback
completing within a short client deadline. Bind only loopback, never wildcard
`0.0.0.0` / `::` or public interfaces; report unavailable required families
explicitly rather than silently dropping advertised coverage.

On Windows an intentional late write after client disconnect may raise
`ConnectionAbortedError` (10053), not only `BrokenPipeError` or
`ConnectionResetError`. Tolerate these only around the deliberately broken or
late-response write, not around setup, normal traffic or the whole suite.
Still require the client's exact expected failure/outcome, connection
invalidation and no-replay assertions; unexpected fixture exceptions must fail.
Do not lengthen production timeouts to make a faulty fixture pass.

For Windows CMake `-D` path values use forward slashes (for example
`Path(...).as_posix()` in a Python runner); native backslashes embedded in
generated `try_compile` CMake input can be parsed as escapes.
The pinned [transport fixtures](https://github.com/miyako/4d-plugin-redis/blob/v0.1.2/redis/tests/transport.py)
and [configuration regressions](https://github.com/miyako/4d-plugin-redis/blob/v0.1.2/scripts/tests/test_cmake_dependencies.py)
show these scoped practices. They exercise portable failures, not real-backend
host acceptance.

### 37. Vendored Windows libraries must match headers, CRT and toolset

The generated pipeline builds third-party code through the
[static dependency profile](../../docs/plugin-pipeline.md#static-third-party-dependency-profile).
Older repositories, and libraries adopted from them, often carry prebuilt
`lib/windows64/*.lib` files next to vendored headers instead. Such a `.lib` can
look fine and still fail in three ways that a macOS build never shows:

- **Header version drift.** `4d-plugin-tesseract-v2` moved its shared
  `include/json` to jsoncpp 1.9.4 for an Apple-silicon build, but its
  `lib/Windows64/jsoncpp.lib` stayed a 1.8.x build. The first CI Windows link failed
  with `LNK2001` on `Json::Value::operator=(Value&&)` and the const
  `ValueIteratorBase::deref()`
  ([failure run](https://github.com/miyako/4d-plugin-tesseract-v2/actions/runs/43037336318)).
  The library's CRT and compiler matched the project; only a symbol declared by the
  header version showed the mismatch. Mixing header and library versions is an ODR
  risk even when it happens to link.
- **LTCG objects.** Objects compiled with `/GL` are bound to the exact compiler
  that produced them; any other toolset fails with `C1047`/`LNK1257`. A v140 `/GL`
  archive does not link with v143 or v145.
- **Import libraries.** A `.lib` made of import members belongs to a DLL that must
  ship beside the 4DX (see [pitfall 27](#27-cicd-vendored-third-party-libraries)).

[`scripts/check_windows_libs.py`](../../scripts/check_windows_libs.py) inspects the
archive without MSVC and exits nonzero on LTCG objects, import members, a CRT
mismatch or a missing symbol:

```sh
python3 -I scripts/check_windows_libs.py --crt MT_StaticRelease \
  --symbol '??4Value@Json@@QEAAAEAV01@$$QEAV01@@Z' lib/windows64/jsoncpp.lib
```

Choose `--symbol` values that only the vendored header version declares (here the
jsoncpp 1.9 move assignment; 1.8.x exports the by-value
`??4Value@Json@@QEAAAEAV01@V01@@Z`). Run it before a repository's first Windows CI
build. The check is static inspection only: it does not link, load or run the
library, and passing it is not Windows host qualification.

The fix is the one the profile already prescribes: build the library from the
source release that matches the vendored headers, with the plugin's toolset and
static CRT (`CMAKE_MSVC_RUNTIME_LIBRARY`; see pitfalls 7 and 33). In tesseract-v2,
a legacy repository outside the generated pipeline, a cached step builds jsoncpp
1.9.4 (SHA-256-pinned tarball, `-T` set to the plugin's toolset, `/MT`) and the
stale `.lib` is no longer tracked
([commit](https://github.com/miyako/4d-plugin-tesseract-v2/commit/003d17daf7fcdbb10b8943160c9c1be34722b97d),
[successful run](https://github.com/miyako/4d-plugin-tesseract-v2/actions/runs/43039106856)).
That run establishes a Windows compile and link plus a macOS production package; it
does not establish Windows host behavior. Generated workflows must not copy its
ad-hoc download step.

### 38. Native state that must survive between commands

When each command opens a native handle, uses it and closes it again, a setting
made by one command survives to the next only if the library keeps it outside the
handle. That is an implementation detail of the library, not a guarantee, and any
command that re-initializes the library silently resets it.

`4d-plugin-sane` shows the pattern. `SANE SET SCAN OPTION`, `SANE Get scan option`
and `SANE Scan` each call `sane_open` and `sane_close`, while `SANE Scanners list`
calls `sane_exit` and `sane_init` to refresh the device list
([source](https://github.com/miyako/4d-plugin-sane/blob/93b264a53f0c6fedf141aab10560d96eb3f4e093/4DPlugin-SANE.cpp#L618-L678)).
In the SANE Fujitsu backend, `sane_close` only disconnects; option values such as
`source = "ADF Duplex"` live on the device structure, which `sane_exit` frees
([sane-backends 1.1.1 `fujitsu.c`](https://gitlab.com/sane-project/backends/-/blob/1.1.1/backend/fujitsu.c#L9184-L9251)).
So a duplex setting made before `SANE Scanners list` is lost, and other backends
may not keep options across `sane_open` at all. This was traced from source; it
has not been reproduced with a scanner, so it is not host-qualified.

Prefer one of these designs:

- Accept the settings as a parameter of the command that uses them (an Object
  `&J`), and apply them on the same handle immediately before the operation.
- Keep the native handle open across commands in a handle table
  ([pitfall 25](#25-native-pointers-exceed-pa_long32)) with explicit open and close
  commands, following the ownership rules in
  [Background threads, per-process errors and cleanup](#31-background-threads-per-process-errors-and-cleanup).

Never re-initialize a library from a convenience command while other processes may
hold handles from it; that is also a use-after-free risk. If re-initialization is
unavoidable, document that it resets all settings.

### 39. Statically linked libraries are exported from the plugin (macOS)

Marking the entry point visible ([pitfall 18](#18-windows-cross-platform-build-issues))
does not hide anything else. When the plugin links a static library, every global
symbol of that library becomes an export of the plugin binary, unless the library was
compiled with hidden visibility, which upstream builds usually are not. The released
`4d-plugin-svg-converter` 2.1.0 (librsvg, glib, cairo and pango linked statically)
exports 5,746 symbols on arm64, 4,640 of them `g_*`, `cairo_*`, `pango_*` and
`rsvg_*`. Two plugins in one 4D process that export the same library symbols can have
their calls bound to each other's copy by the dynamic loader. That clash has not been
observed here; the export count is measured.

Export only the entry point:

```cmake
if(APPLE)
    target_link_options(${PLUGIN_NAME} PRIVATE "LINKER:-exported_symbol,_FourDPackex")
endif()
```

(In an Xcode project: `OTHER_LDFLAGS = $(inherited) -Wl,-exported_symbol,_FourDPackex`.)
Check with `nm -arch arm64 -gU <binary>` and `nm -arch x86_64 -gU <binary>`: each
should list only `_FourDPackex`. Rebuilding svg-converter this way linked universal
cleanly, and a native `dlopen`/`dlsym` harness found `FourDPackex` with `g_malloc` and
`rsvg_handle_new_from_data` hidden on both architectures. That is native evidence, not
4D host acceptance: run the plugin's tool4d tests before releasing such a change.
Windows needs nothing extra; the `.def` file already limits the 4DX's exports.

### 40. Universal static builds of autotools dependencies (macOS)

The [static dependency profile](../../docs/plugin-pipeline.md#macos-and-windows-none)
asks for universal `arm64;x86_64` static libraries. A CMake dependency does that in one
pass with `CMAKE_OSX_ARCHITECTURES`; an autotools (`./configure`) dependency does not:

- **Build once per architecture and join with `lipo -create`.** `ar` cannot archive fat
  objects, so a single `-arch arm64 -arch x86_64` pass fails or yields a one-slice
  archive. (Compiling sources directly with both `-arch` flags and archiving with
  Apple's `libtool -static` does work, because `libtool` accepts fat objects.)
- **Force a cross build for each slice**: `--host=aarch64-apple-darwin` or
  `--host=x86_64-apple-darwin`, plus `CC="clang -isysroot $(xcrun --show-sdk-path) -arch <arch> -mmacosx-version-min=<min>"`.
  The explicit `-isysroot` keeps `/usr/local` and Homebrew headers and libraries out,
  and the cross build stops `configure` from running test programs that would only
  describe the build machine. Point `PKG_CONFIG_LIBDIR` at your own prefixes only.
  Old `config.sub`/`config.guess` files may not know `aarch64-apple-darwin`; replace
  them with newer copies.
- **Generated configuration headers can differ per architecture.** glib's
  `glibconfig.h` does. Do not copy one slice's header for both: install
  `glibconfig-arm64.h` and `glibconfig-x86_64.h` and a small `glibconfig.h` that
  includes the right one under `#if defined(__aarch64__)`. Diff the two slices'
  installed headers and fail the build on any other difference.

`4d-plugin-svg-converter` builds librsvg 2.40.21 and its stack this way
([script](https://github.com/miyako/4d-plugin-svg-converter/blob/18fff9cb4a2ce9dc6eb83812a3cf11b8efda587c/scripts/build-macos-deps.sh)).
It is a legacy repository outside the generated pipeline; in a generated plugin the
same steps belong in the plugin's own CMake (for example `ExternalProject_Add` with
per-architecture configure commands), not in ad-hoc workflow steps.

### 41. Old C libraries on arm64: endianness and integer widths

Platform detection in older C libraries often lists the little-endian CPUs it knows
(`i386`, `x86_64`, `alpha`, `ia64`) and treats every other CPU as big-endian. arm64 is
little-endian, so such a library compiles cleanly on Apple silicon and then reads and
writes multi-byte values backwards. The same header may also choose integer typedefs by
CPU. VersyPDF's `VSPlatform.h` did both: on arm64 it selected big-endian byte order and
a different `ppInt32` definition than on x86_64.

Before trusting an arm64 build of a vendored C library, search its platform headers for
CPU lists (`__x86_64__`, `__i386__`, `BIG_ENDIAN`, `WORDS_BIGENDIAN`, `LITTLE_ENDIAN`)
and add `__aarch64__`/`__arm64__` where needed, as a patch applied in the build tree.
Then pin the widths the plugin relies on in the plugin's own code, so a mismatch fails
the build instead of corrupting data:

```c
static_assert(sizeof(ppInt32) == 4 && sizeof(ppUns32) == 4, "ppInt32 must be 32-bit");
```

Compare outputs between arm64 and x86_64 (under Rosetta) for the same inputs. For
`4d-plugin-sign-pdf-versy`, signed PDFs matched apart from dates, `/ID` and signature
bytes ([source pin and patches](https://github.com/miyako/4d-plugin-sign-pdf-versy/blob/a8180db4f15c7b54ff5e73c62ce375d22a2d39d9/scripts/versypdf-source.sh),
[plugin assert](https://github.com/miyako/4d-plugin-sign-pdf-versy/blob/1b93f0c85158a355b09ec9f278cd4fa2af51940b/4DPlugin-VersyPDF.h)).
Rosetta runs are native evidence, not x86_64 4D acceptance.

### 42. Bash scripts on Windows runners (Git Bash)

The generated workflows run Windows steps in `pwsh` and already normalize
`RUNNER_TEMP`. A repository's own `shell: bash` script on `windows-latest` runs in Git
Bash, where three things differ from macOS and Linux:

- **GNU `tar` reads `D:/...` as a remote `host:path`**: `tar -xzf D:/a/_temp/x.tar.gz`
  fails with `Cannot connect to D: resolve failed`. Read the archive from stdin and
  extract inside the target directory: `( cd "$dest" && tar -xzf - ) < "$archive"`.
- **`RUNNER_TEMP` is a Windows path** (`D:\a\_temp`). Other tools accept it, but `tar -C`
  does not (`Cannot open: No such file or directory`). Convert it once:
  `command -v cygpath >/dev/null && TMPBASE="$(cygpath -u "$RUNNER_TEMP")"`.
- **Arguments that start with `/` can be rewritten as paths** when passed to native
  programs, so MSBuild switches such as `-- /m` are unsafe. Prefer the CMake form
  (`cmake --build ... --parallel`). Flags written into a generated file by `echo` are
  not affected.

Each of these cost `4d-plugin-sign-pdf-versy` one failed release run
([tar](https://github.com/miyako/4d-plugin-sign-pdf-versy/actions/runs/43054642759),
[`RUNNER_TEMP`](https://github.com/miyako/4d-plugin-sign-pdf-versy/actions/runs/43056539478);
fixes in [`cd2ae08`](https://github.com/miyako/4d-plugin-sign-pdf-versy/commit/cd2ae08391d1d9250f87c743c2aa9d273da745eb)
and [`a8180db`](https://github.com/miyako/4d-plugin-sign-pdf-versy/commit/a8180db4f15c7b54ff5e73c62ce375d22a2d39d9)).
The `/m` rewrite was fixed in the same change before it failed, so it is a precaution,
not an observed failure.

### 43. Plug-in areas in forms: events, focus and input methods

Seen with 4D 21 while building
[4d-plugin-4D-Write](https://github.com/miyako/4d-plugin-4D-Write). The first two were
also found independently by `4d-plugin-4D-Chart`.

- **A form area starts with `eAE_InitAdvancedProperties` (602)**, not only
  `eAE_InitArea` (16), which areas in plug-in windows receive. Create the area on
  whichever comes first, and ignore the other. 4D then sizes a form area in several
  steps, starting from nothing: do not compute scrolling before there is room.
- **`eAE_MouseUp` may not arrive.** While a press is open, ask the system whether the
  button is still down on every event, `eAE_Idle` included, and end the press yourself.
- **Nothing says that the pointer left the area.** To remove a hover effect or a tooltip,
  compare `MOUSE POSITION` (command 468) with the area's rectangle on `eAE_Idle`.
- **`eAE_Deselect` can arrive when your own native input view takes the focus** (an
  `NSView` for text input, for example). Ignore it while that view has the focus,
  otherwise typing stops right after a click.
- **Windows: no input method opens in the area.** 4D takes the input context away from
  its window while none of its own fields is edited. Lend one while the area takes text,
  and take it back afterwards, only if you were the one who lent it:

```cpp
// gaining the text focus
if (HIMC c = ImmGetContext(hwnd)) ImmReleaseContext(hwnd, c);
else lent = ImmAssociateContextEx(hwnd, nullptr, IACE_DEFAULT);
// losing it
if (lent) { ImmAssociateContextEx(hwnd, nullptr, 0); lent = false; }
```

A test that sends made-up `WM_IME_*` messages passes without an input context. Make it
fail when `ImmGetContext` returns null, and try a real input method by hand.
([code](https://github.com/miyako/4d-plugin-4D-Write/blob/641d75f/Write/src/plugin/HostWin.cpp))

tool4d has no forms, so none of this shows in CI. Drive the 4D application itself for
these tests. `POST CLICK` and `POST KEY` reach only the application in front.

### 44. Plug-in areas on printed forms

- 4D makes a **second instance** of the area for printing, with its own initialization
  event. It does not have the document of the area on screen: the form method has to
  fill it, or the plug-in has to load it from the record.
- **The area does not grow.** Measured in 4D 21.3 with an area of 600 points:
  - `Print form` sends `eAE_GetPrintSize` (28) after the form method has run. An answer
    of 1200 changed nothing.
  - `PRINT RECORD` sends `eAE_TestPrintSize` (27) instead, **before** the form method
    fills the area. An answer of 750 changed nothing. It then draws with `eAE_Update`,
    not `eAE_PrintBand`.

  Both drew 600 points and cut the rest. Do not promise that a printed area grows to its
  content. `PRINT SELECTION` was not tried.
- **Do not keep a layout made during these events** without checking that the document is
  still the same. A layout prepared on event 27 is empty, and printing it later gives a
  blank area.
- **On Windows the area is not asked to print** with 4D's default printing layer. Call
  `SET PRINT OPTION(Legacy printing layer option; 1)` before `OPEN PRINTING JOB`, and
  tell the users of the plug-in to do the same.

Check the printed page, not only that a PDF exists and has some size: a test like that
passed here while half of the text was missing.

### 45. `PA_ExecuteObjectMethod` passes uninitialized variables

In the SDK at `cd97d18`, `PA_ExecuteObjectMethod` declares `PA_Variable col;` and
`PA_Variable name;` without initializing them. `PA_SetObjectVariable` and
`PA_SetStringVariable` set `fType` and the value, but never `fFiller`, so 4D receives a
random byte. Calls worked most of the time and crashed 4D at random; they stopped
crashing with cleared variables. It is the same kind of mistake as
[pitfall 15](#15-pa_jsonparse-sdk-bug--crashes-with-evk_object).

Until your pinned SDK initializes them, make the call yourself, with `PA_Variable x{};`
for every variable, and `EngineBlock b{};`:

```cpp
std::vector<PA_Variable *> p{&object, &name /* , arguments */};
PA_Variable result{};
result.fType = eVK_Undefined;
EngineBlock b{};
b.fPtr1 = p.data();
b.fPtr2 = &result;
b.fParam2 = sLONG_PTR(p.size());
Call4D(EX_CALL_OBJ_FUNCTION, &b);
```

### 46. Test compiled code, and with the oldest 4D that you support

**Compiled and interpreted code pass `&Z` differently.** A command that makes one of its
`&Z` parameters point to another variable finds the pointer itself in the parameter slot
in interpreted code, and a `PA_Variable` that holds a handle to it in compiled code. The
wrong one crashes compiled databases only. (Writing *through* the pointer, as in
[pitfall 23](#23-writing-output-strings-via-pointer-parameters-z), is not affected.)
Run the test project twice: as it is, then after `Compile project` with
`--opening-mode compiled`.

**A newer 4D accepts code that the oldest one refuses.** This line compiled in 4D 21 R5
and 21.3, but the tool4d that CI downloads for `"compatibilityVersion": 2101` reported a
syntax error, because of the index after the parentheses:

```4d
return ($all[$language]=Null ? $all.en : $all[$language])[$name]
```

`compatibilityVersion` chooses the 4D that CI uses; it does not make your newer local 4D
refuse anything. Compile with the oldest supported version before you push, or read the
CI result before you build on it. Here the fix was a variable for the part in parentheses.

### 47. Finish pending I/O before freeing its buffers (Windows)

After an overlapped `ReadFile` or `WriteFile` returns `ERROR_IO_PENDING`, Windows owns the
buffer and the `OVERLAPPED` structure until the operation completes. A wait that times out
does not end the operation. `CancelIo` and `CancelIoEx` only request cancellation, and
`CancelIo` covers only operations that the calling thread started, while a 4D command can
run on a different thread each time. Freeing the memory too early lets Windows write into
memory that something else now uses, which looks like the delayed crash described in
[Typed BLOB output and staged ownership](#typed-blob-output-and-staged-ownership).

Cancel, wait for completion, and only then free:

```c
if (read_pending) {
    DWORD n;
    CancelIoEx(handle, &ol);
    GetOverlappedResult(handle, &ol, &n, TRUE);  /* TRUE: wait until it has ended */
}
CloseHandle(ol.hEvent);
CloseHandle(handle);
free(read_buf);
```

Check wrapped libraries for this too, above all commands with a timeout followed by a close
command. hidapi 0.15.0 calls only `CancelIo` in `hid_close`; 0.16.0 cancels and waits
([upstream change](https://github.com/libusb/hidapi/commit/1daa3797155806ca02d8767ef1c9f9022c21c72a)).
`4d-plugin-hidapi` linked a prebuilt `hidapi.lib` without the fix, which nothing in the
repository showed. It now compiles the unmodified 0.16.0 source, pinned by SHA-256
([PR](https://github.com/miyako/4d-plugin-hidapi/pull/10)). The old library also fails
`scripts/check_windows_libs.py`, because it contains LTCG objects
([pitfall 37](#37-vendored-windows-libraries-must-match-headers-crt-and-toolset)). This
defect was found by reading the source: no crash has been traced to it, and the new close
path has not been tested with a device.
