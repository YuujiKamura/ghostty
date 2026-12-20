# WinUI3 Playbook

This playbook is the repo-local operating guide for WinUI3 work in `ghostty-win`.

It exists because WinUI3 in this project is not a normal C#/MSBuild environment:

- Zig is the primary implementation language
- Win32, WinRT, XAML, and COM interop overlap
- some facts are easy to forget and expensive to rediscover

Use this file as the first stop before ad-hoc WinUI3 exploration.

## Acceptance First

Do not treat app build alone as success.

Current acceptance line:

1. `zig build -Dapp-runtime=winui3 -Drenderer=d3d11`
2. `pwsh -File .\scripts\winui3-contract-check.ps1 -Build`
3. `pwsh -File ..\win-zig-core\scripts\winui3-verify-all.ps1`

For ScrollBar-specific visual acceptance:

4. `pwsh -File .\scripts\winui3-scrollbar-smoke.ps1 -NoBuild`

`winui3-contract-check.ps1` is the local gate. `winui3-verify-all.ps1` is the cross-repo gate.

## Architecture Boundaries

The WinUI3 stack here is split into three layers.

### 1. XAML / visual tree layer

Owned primarily by:

- [Surface.zig](../src/apprt/winui3/Surface.zig)

Current rules:

- layout-only visual composition may use `XamlReader.Load()`
- runtime event hookup stays in Zig
- `surface_grid` is the visual container for `SwapChainPanel + ScrollBar`

Evidence:

- [Surface.zig](../src/apprt/winui3/Surface.zig):177
- [Surface.zig](../src/apprt/winui3/Surface.zig):199
- [Surface.zig](../src/apprt/winui3/Surface.zig):235

### 2. Input / focus ownership layer

Owned primarily by:

- [input_runtime.zig](../src/apprt/winui3/input_runtime.zig)
- [Surface.zig](../src/apprt/winui3/Surface.zig)
- [ime.zig](../src/apprt/winui3/ime.zig)
- [event_handlers.zig](../src/apprt/winui3/event_handlers.zig)

Current rules:

- the hidden XAML `ime_text_box` is the authoritative keyboard/text/IME owner
- normal printable text and IME composition both stay on the WinUI3/TSF path
- `input_hwnd` exists only as a fallback/native companion window
- restoring focus means returning to `ime_text_box`, not splitting ownership again

Evidence:

- [input_runtime.zig](../src/apprt/winui3/input_runtime.zig):32
- [Surface.zig](../src/apprt/winui3/Surface.zig):889
- [Surface.zig](../src/apprt/winui3/Surface.zig):914
- [ime.zig](../src/apprt/winui3/ime.zig):124

### 3. COM / interop boundary

Owned primarily by:

- [com_generated.zig](../src/apprt/winui3/com_generated.zig)
- [com_native.zig](../src/apprt/winui3/com_native.zig)
- [native_interop.zig](../src/apprt/winui3/native_interop.zig)

Current rules:

- `com_generated.zig` is generator-facing
- `com_native.zig` is consumer rescue/native glue, not bindgen truth
- `native_interop.zig` contains interfaces outside ordinary WinMD-covered bindgen scope
- generator truth is tracked in `win-zig-bindgen` manifests/issues, not here

Related issues:

- `win-zig-bindgen #112-#117`
- [ghostty #59](https://github.com/YuujiKamura/ghostty/issues/59)

## What Goes Where

### Prefer XAML when

- the problem is pure layout or visual composition
- the control is a built-in WinUI control
- no code-behind or package compiler output is needed

Current known-good example:

- `surface_grid` via `XamlReader.Load()`

### Prefer Zig-side event hookup when

- the handler must call into terminal/runtime logic
- handler ownership and token cleanup must stay explicit
- you need compile-visible control over the delegate wiring

Evidence:

- [Surface.zig](../src/apprt/winui3/Surface.zig):295
- [Surface.zig](../src/apprt/winui3/Surface.zig):304

### Keep native interop when

- the interface is outside ordinary WinMD-covered bindgen scope
- the bindgen-side exception manifest still classifies it as an exception

Do not remove such entries optimistically.

## Known-Good Facts

### `XamlReader.Load()` is usable here

This repo can build layout-only XAML at runtime without XBF/PRI/compiler tooling for the current `surface_grid` use case.

Evidence:

- [com_native.zig](../src/apprt/winui3/com_native.zig):487
- [Surface.zig](../src/apprt/winui3/Surface.zig):177
- [Surface.zig](../src/apprt/winui3/Surface.zig):199

Scope limit:

- this is for built-in controls and layout-only composition
- it does not imply that full XBF/PRI/tooling is unnecessary for every future XAML scenario

### ScrollBar rendering is real even when UIA lies

For the current ScrollBar implementation:

- runtime metrics and pixel-diff are more trustworthy than UIA bounding rectangles

Evidence:

- [winui3-scrollbar-smoke.ps1](../scripts/winui3-scrollbar-smoke.ps1)
- [ghostty #57](https://github.com/YuujiKamura/ghostty/issues/57)

### Input routing is intentionally unified

This repo uses:

- `ime_text_box` PreviewKey/TextChanged/composition events for keyboard text input
- WinUI3/TSF for IME lifecycle
- `input_hwnd` only for fallback/native behavior when XAML focus escapes

That single-owner rule is required to avoid duplicate input and broken IME toggling.

## Known Failure Patterns

### 1. Build passes but input does not work

Likely causes:

- the hidden `ime_text_box` is no longer the active text owner
- IME toggle keys were handled before TSF could process them
- focus fell back to `input_hwnd` and never returned to the XAML text path

Check:

- [input_runtime.zig](../src/apprt/winui3/input_runtime.zig)
- [Surface.zig](../src/apprt/winui3/Surface.zig):889

### 2. UIA says a control is offscreen, but visuals look correct

Likely cause:

- UI Automation peer limitation, not layout failure

Check:

- smoke pixel-diff
- runtime metrics
- issue [#57](https://github.com/YuujiKamura/ghostty/issues/57)

### 3. Random crash or unrelated COM failure after interface edits

Likely cause:

- vtable slot drift or bad manual interop boundary

Check:

- generator truth in `win-zig-bindgen`
- exception boundary before editing `com_native.zig`

### TabView UIA smoke reports zero tabs

Run the three TabView checks independently:

```powershell
pwsh -NoProfile -File tests/winui3/run-all-tests.ps1 -SkipBuild -Only test-12-split-view,test-13-restart-restore,test-14-tab-strip-width
```

Compare the UIA result with `TabViewRoot.xbf loaded into RootGrid` and
`TabItems.size` in the matching PID's debug log. On 2026-12-10 the app
logged a successful XBF load and one added tab during the failed push
run. The same HEAD later reported one tab in UIA with the installed
assets. The three checks also passed with the tracked XBF and PRI kept
together. Record the XBF and PRI hashes when comparing runs, since build
output can contain a Debug PRI alongside a prebuilt XBF.

Scope descendant searches to the actual `GhosttyWindow` HWND. Search
the desktop UIA tree for the separate flyout and match its process ID.
The resize test sets its own starting rectangle because a new window can
inherit the desktop-sized rectangle of an existing window.

### 4. WebView2 shows a blank page and never starts a browser process

Seen 2026-12-05 (Windows App SDK 1.6.250108002, WebView2 SDK 1.0.2651.64,
XAML Islands host) while adding `SET_TAB_WEB`.

Symptom:

- the `WebView2` element is in the tree and sized, but stays blank
- `EnsureCoreWebView2Async` returns S_OK and the operation stays `Started` forever
- no `msedgewebview2.exe` child process, the user data folder stays empty
- nothing is logged; the control swallows the failure

Cause:

- `Microsoft.Web.WebView2.Core.dll` is not next to `ghostty.exe`. WinUI's
  activation fallback loads it by DLL name, which does not see the
  `SetDllDirectory`/package paths, so `CoreWebView2Environment` is never created.
  Upstream reports: microsoft/microsoft-ui-xaml#12158, #7201.

Fix in this repo:

- `xaml/prebuilt/runtime/x64/Microsoft.Web.WebView2.Core.dll` (from NuGet
  `microsoft.web.webview2/1.0.2651.64/runtimes/win-x64/native_uap/`, the version
  Windows App SDK 1.6 depends on) is copied into `bin/` by `build-winui3.sh`
  with the other runtime DLLs. Bump it together with the Windows App SDK.
- Before queueing a web preview the control plane calls
  `CoreWebView2Environment.GetAvailableBrowserVersionString()` (Microsoft's
  recommended runtime check; registry keys can be missing for per-user
  installs). No runtime -> `ERR|webview2_runtime_missing`, nothing is created.
  `GHOSTTY_WEBVIEW2_RUNTIME=missing|present` overrides the check for tests.
- The WebView2 profile stays in WebView2's default place (next to the exe).
  Signing in to Google inside WebView2 is out of scope: Google refuses sign-in
  from embedded browsers, so only pages that need no sign-in are targeted
  (published `/pub` / `/embed` decks, "anyone with the link" `/preview`).

Check:

- `python tests/winui3/run_smoke.py --only tabslot-web` (render, page turn by
  tap, scroll, and the no-runtime path)

## Working Rules For Future Agents

1. Read this playbook first for WinUI3 work.
2. Do not use chat memory as the primary source of truth.
3. New facts must land in one of:
   - docs
   - smoke tests
   - manifests
   - issue comments with code/test references
4. Do not treat `com_native.zig` as bindgen truth.
5. Prefer acceptance-backed evidence over architectural guesses.

## Ctrl+Click and Unicode paths

WinUI3 dispatches both OSC 8 and detected links through App.zig's
`.open_url` worker. Keep shell activation off the XAML thread. For local
drive URLs, decode percent escapes as UTF-8 before converting to UTF-16.
In testing, PathCreateFromUrlW returned six code units for the escaped
UTF-8 bytes of 日本. See the target tests in `src/apprt/winui3/open_url.zig`.
Use OSC 8 or encode spaces as `%20` when a plain path's end is ambiguous.

For a regression check, run this in PowerShell inside Ghostty from the
checkout root, then Ctrl+Click each line. Both should open the checkout
directory in Explorer. Also check a plain HTTPS link in the default browser.

```powershell
$uri = ([uri]$PWD.Path).AbsoluteUri
Write-Host $uri
Write-Host "`e]8;;$uri`e\Open checkout`e]8;;`e\"
```

A plain URL goes through `Surface.resolvePathForOpening` before dispatch.
Probing a URL as a relative path caused an OBJECT_NAME_INVALID panic in
Zig's Windows faccessatW. OSC 8 bypasses that filesystem check.
