---
name: native-app-task
description: Complete a Mac app task using fresh observations, exact controls and verified effects.
tools: [list_apps, open_app, observe_app, inspect_native_window, control_native_window, set_value, press_control, scroll_control]
triggers: [click, button, window, app, type into, form]
---
Find the exact application and inspect its actual current window. For named accessible controls, prefer observe_app and the returned native references. Use image inspection/control only when that capability is actually available and needed. Keep references bound to the observed app/window; reobserve after mutations. Separate text entry from any consequential button press and read back before committing. Stop on target ambiguity, protected input or user focus conflict. Read an uncertain outcome rather than replaying input. Report the verified state and remaining blockers; process launch or input dispatch alone is not task completion.
