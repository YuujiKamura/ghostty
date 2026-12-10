# WinUI3 Known-Good APIs

This file records high-value WinUI3/WinRT APIs that are available and usable in this repo, but easy to forget or misjudge during debugging.

Every entry here should stay evidence-backed and repo-specific.

## `Microsoft.UI.Xaml.Markup.XamlReader.Load`

### Status

- known-good for the current layout-only `surface_grid` use case

### What it is used for here

- building the inner surface grid at runtime
- composing:
  - `Grid`
  - `SwapChainPanel`
  - `ScrollBar`

### Evidence

- [com_native.zig](../src/apprt/winui3/com_native.zig):487
- [Surface.zig](../src/apprt/winui3/Surface.zig):177
- [Surface.zig](../src/apprt/winui3/Surface.zig):199
- [ghostty #57](https://github.com/YuujiKamura/ghostty/issues/57)

### Known-good usage conditions

- built-in controls only
- layout composition only
- event hookup remains in Zig after loading

### Do not assume

- that this replaces all future XAML compiler/XBF/PRI needs
- that code-behind style usage is in scope

## `PreviewKeyDown` on the XAML surface

### Status

- known-good for normal key routing on the XAML-owned path

### What it is used for here

- navigation and non-text key interception before XAML consumes them
- IME switching trigger via `VK_PROCESSKEY`

### Evidence

- [Surface.zig](../src/apprt/winui3/Surface.zig):294
- [Surface.zig](../src/apprt/winui3/Surface.zig):889

### Known-good usage conditions

- XAML surface owns focus
- normal typing is not routed through `input_hwnd`

## `CharacterReceived` on the XAML surface

### Status

- known-good for text input on the normal keyboard path

### What it is used for here

- receiving text-producing input after key routing

### Evidence

- [Surface.zig](../src/apprt/winui3/Surface.zig):303
- [Surface.zig](../src/apprt/winui3/Surface.zig):914

### Known-good usage conditions

- XAML surface owns keyboard focus
- IME path is only active during composition windows

## `input_hwnd` IME path

### Status

- valid as an IME-only path

### What it is used for here

- IME messages
- commit text via `WM_CHAR`

### Evidence

- [input_overlay.zig](../src/apprt/winui3/input_overlay.zig):82
- [input_overlay.zig](../src/apprt/winui3/input_overlay.zig):92
- [input_runtime.zig](../src/apprt/winui3/input_runtime.zig):32

### Known-good usage conditions

- not the default focus target
- focus returns to XAML after IME activity

### Do not assume

- that it is safe to restore `input_hwnd` after every tab or startup transition

## Runtime metrics over UIA for ScrollBar acceptance

### Status

- preferred evidence source for current ScrollBar validation

### What it is used for here

- proving ScrollBar layout/update correctness when UIA reports bad bounding rectangles

### Evidence

- [winui3-scrollbar-smoke.ps1](../scripts/winui3-scrollbar-smoke.ps1)
- [ghostty #57](https://github.com/YuujiKamura/ghostty/issues/57)

### Known-good usage conditions

- combine:
  - `scrollbar_sync` metrics
  - right-band pixel diff
  - contract/build acceptance

### Do not assume

- that UIA `is_offscreen` means the control is not rendered

## WebView2 DevTools Protocol in a background window

`IWebView2.CoreWebView2` exposes the live browser for a XAML preview.
Resolve it and read `CoreWebView2.Source` on the UI STA before calling
`CallDevToolsProtocolMethodAsync`. The operation returns an HSTRING once
`IAsyncInfo.Status` is completed. The heartbeat checks its status without
waiting for the operation on the UI thread.

`tabslot-web-cdp` exercises a drag in CSS pixels against a local page and
uses the screenshot-to-viewport width ratio to sample the PNG at the same
positions. It passes with the test window off screen and display scaling at
150%. See [the smoke test](../tests/winui3/run_smoke.py),
[CoreWebView2](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/winrt/microsoft_web_webview2_core/corewebview2),
and the [DevTools Input domain](https://chromedevtools.github.io/devtools-protocol/tot/Input/).

If the installed Deckpilot predates the `web` command, run the smoke suite
with `--deckpilot PATH` pointing to a CDP-capable build. The CDP test checks
that command before opening the fixture and reports the selected executable
when the command is unavailable.

## External surface producer handoff and keyboard input

`SET_TAB_SURFACE|<tab>|<edge>|<size>|<pid>|<handle_hex>[|<caption_b64>]`
queues a legacy DXGI shared BGRA8 texture handle. Keep the texture alive
while Ghostty opens and copies it on the UI thread. The reply acknowledges
the queued request. Republishing to the same slot retains the XAML host
and the current focus. After a frame from a new PID presents, Ghostty
resets its drag state and sends the current physical size to the new PID.
Send the current caption with each publish to keep it visible.

Listen on `\\.\pipe\ghostty-surface-evt-<pid>` for one newline-terminated
record per connection. A click inside the drawn frame gives the surface
keyboard focus. It receives `KEY|down|<vk>|<mods>` and
`KEY|up|<vk>|<mods>`, with decimal virtual key codes and modifier bits
0 for Shift, 1 for Ctrl and 2 for Alt. Clicking the terminal restores its
normal keyboard routing. The existing worker sends key, pointer and
resize records independently of the WinUI thread.

The slot focuses a control inside its Grid, which receives the routed
preview key events. During Island teardown, release the panel's native
interface and let the panel release its swap-chain reference.
`SetSwapChain(null)` can fault once the Island is closing.
