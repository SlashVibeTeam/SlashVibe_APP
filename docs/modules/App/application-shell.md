# Opening, closing and quitting the Mac app

Closing the main window leaves SlashVibe running in the menu bar. Quitting ends the process. A visible overlay alone tells you neither whether the main window is open nor which app has focus.

## Opening the app

Open the main window once at cold start. [Onboarding progress](overview.md#first-launch-and-return) determines whether it shows setup or the workbench. A signed-out user who finished setup can open the workbench.

On macOS 13 and 14 the menu bar scene must come first to avoid an empty startup window. Its label supplies the scene opener even while the main window is closed. Recreating the label must never open the window again.

## While the app runs

| User action or event | Expected result |
|---|---|
| Open the main window | The app appears in the Dock and Command-Tab switcher. |
| Close the main window | Keep services running in menu-bar mode. Keep the main window available to reopen even if a panel remains visible. |
| Click the Dock icon or the browser’s Open SlashVibe link | Unhide the app, restore a minimized main window or open a closed one. Leave an already focused window alone. |
| Start dictation | The panel appears without taking focus or raising the main window. |

Only the shell changes activation policy. Derive it from main-window visibility. Exclude [floating panels](design-system.md#floating-panels), including the window-switch preview. Changing policy synchronously inside a menu action or hiding the app to mask a focus error can disturb the user's target.

### Diagnosing a missed reopen or a focus flash

A closed SwiftUI scene loses its own notification receiver. AppKit can count an open panel as a visible window. Check the main window directly and test closed and minimized windows with a panel still visible.

LaunchServices already activates the app for the [browser return link](../Auth/browser-sign-in.md#callback-page). Routing it through SwiftUI document opening can briefly return focus to the browser. Handle the exact URL Apple event and let macOS activate the app. If the window flashes, compare process IDs and foreground changes in the Mac logs. One process can gain, lose and regain focus within a tenth of a second.

## Quitting and relaunching

Menu Quit and Command-Q dismiss sheets and transient panels, finish cleanup and terminate the process. If termination arrives before cleanup completes, cancel it and request termination again after cleanup. A nested termination loop can otherwise block the main actor that must finish the work.

After a new [Screen Recording grant](permissions.md#recovery-and-onboarding), wait for the user to choose when to restart. Preserve the setup checkpoint so the next launch resumes where the user left off.
