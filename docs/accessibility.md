# Accessibility semantics

PhantomUI's semantics tree describes controls independently of how they are drawn. Buttons, switches, and text fields provide roles, accessible names, state, and actions. Tree nodes carry stable IDs for the lifetime of the mounted render object and physical bounds in view coordinates.

On the web, the prerenderer and live renderer both expose native HTML controls for these nodes. The browser controls mirror PhantomUI's focus and values. Activation and text editing go back through the same widget callbacks used by PhantomUI input. For text fields, set `label` to give the control a persistent accessible name. `helper_text` and `error_text` become the field's accessible description, and errors mark the field invalid. Set `label` on switches to name what they toggle.

The Input gallery has a long field for trying text selection. Drag to select a range, double-click a word, or hold Shift while moving the caret. Ctrl+Shift+Arrow selects by word. Ctrl+A selects all, Ctrl+X/C/V cut, copy, and paste, and Ctrl+Z and Ctrl+Shift+Z undo and redo. TextField uses an in-app clipboard on hosts without clipboard integration. Protected fields block cut and copy.

On Linux Wayland, the native window exchanges clipboard text directly with compositors that expose `ext-data-control-v1` or `wlr-data-control-v1`. Compositors without either interface use the in-app clipboard.

In the Input gallery's Message field, enter enough lines to fill the field. Hold a selection drag above or below the field to scroll and extend the selection. Shift+Up and Shift+Down extend or shrink the same selection across wrapped lines.

Right-click a text field or press Menu or Shift+F10 to open its editing menu. Use the arrow keys to move between Cut, Copy, Paste, and Select All, and press Escape to return to the field.

A platform bridge can call `phantom.semantics.collect` on the view's mounted root after layout and paint, then map the resulting nodes and their parent IDs to platform objects. Free the returned slice with the same allocator and copy any strings that must survive a rebuild. Route focus, activation, and text replacement through `phantom.semantics.perform` on the live root and its focus manager. A removed node's ID stops accepting actions. Protected text fields publish their protection state and an empty value.

Menus and dialogs establish a focus scope while open. Menus support Up, Down, Home, End, and label search by typing. Tab and Shift+Tab stay within the active scope, and Escape dismisses it and returns focus to the previous control. The Settings gallery demonstrates both scopes.

In the compact gallery, the navigation drawer starts on the current page. Up and Down move between destinations, Home and End move to the first and last destination, and Enter opens the focused destination. Escape closes the drawer and returns focus to the app bar's navigation button.

Press Ctrl+K in the gallery to open the Command palette. Type to filter pages, settings, and actions. Up and Down highlight a result while focus stays on the search field. Enter runs the highlighted command. Search for “text size” or “notification frequency” to open Settings and focus that control. Escape closes the palette and returns focus to the previous control.

When focus enters a mounted control in a scroll view, PhantomUI moves each enclosing viewport just enough to reveal the control, starting with the innermost one. Scrolling by hand leaves the viewport where the user put it until focus changes again.

Set `arrow_focus = true` on a ScrollView or ListView to move among its focusable descendants with the arrow keys along the scroll axis. Controls get first use of their own arrow keys. Tab and Shift+Tab follow the usual traversal order and can leave the view. In the Scrolling gallery, try Down and Up in the 10,000-row list, or Tab and Shift+Tab through the focus targets.

Omit `item_extent` on a `ListView` to measure each mounted row at its natural height. `estimated_extent` gives rows an initial height until they are measured. The list preserves the first visible row and its scroll position when measurements above it change. In the Scrolling gallery, scroll row 1 just out of view and toggle **Expand row 1**.

Set `sticky_headers` on ListView to pin section titles. Give it an increasing list of header row indices and a logical height. The row builder supplies those headers alongside ordinary rows. Keep headers noninteractive. In the Scrolling gallery, the next batch title pushes the old one away, and keyboard focus reveals rows below it.

Set `cell_navigation = true` on a GridView with focusable tiles to give the grid one Tab stop. Arrows move by row or column, skipping unavailable tiles, and the grid scrolls to reveal the focused tile. Tab or Shift+Tab leaves the grid, and re-entering returns to the last available tile. The Scrolling gallery's numbered tiles demonstrate this behavior.

In the Media gallery, the icon grid fits as many columns as its minimum tile width allows. Resize the view while a tile is focused and the same tile remains focused. The next arrow key follows the new column layout. Set `min_tile_width` to enable this behavior on a `GridView` and `shrink_wrap` when the grid should fit its content up to its height limit.

DataTable keeps its headers above the scrolling rows. Activate a sortable header to change the sort direction, then Tab into the rows and use Up or Down to move between records. The table remembers the last focused record across sorting. The Layout gallery has a 3,000-record example.

In the Layout gallery, click a record or press Enter on a focused cell to open its details. On wide screens, use Left and Right on the divider to resize the panes. Home and End move to the size limits. The divider is also draggable. On compact screens, Back to records or Escape closes the full-width details and restores the same cell and scroll position.

With `row_selection = true`, Space toggles the focused record and Shift+Up or Shift+Down extends or shrinks a range in the current sort order. The footer shows the selection count. Selection stays with the records when you sort or scroll them out of view.

DataTable shows a search field when given a `filter` predicate. Filtering keeps the sort order and reports how many selected records are hidden. Typing keeps focus on the search field. If a programmatic filter removes the focused row, focus moves to the nearest remaining record in sort order. The Layout gallery accepts batch and region searches.

`Tabs` gives a named tab strip one stop in Tab traversal. Left and Right wrap through enabled tabs and display their panels. Home and End move to the first and last enabled tabs. Tab enters the active panel. Set `panel_tab_stop = false` on an item to go straight to its first focusable control. Only the active panel is mounted, so keep settings that must survive a tab change in the parent state. The Actions gallery demonstrates the pattern.

`RadioGroup` holds one checked choice. Tab enters at that choice, or at the first enabled option if nothing is checked. Arrow keys wrap through enabled options and check the one they move to. Space checks the focused option. Store the index from `on_changed` in the parent state and pass it back as `selected`. The Themes gallery uses this pattern and keeps the selected palette while navigating between pages.

`Slider` supports drag, arrow keys, and Home and End to jump to its bounds. Give it a `label` and an optional `value_text` for units or a meaningful phrase. The Settings gallery uses a 75% to 150% slider to resize a preview and resets it to 100% with the other preferences.

`Disclosure` gives expandable content a labeled toggle. Enter and Space open or close it. An optional `Disclosure.Controller` lets another control close the section and return focus to the toggle when focus was inside. Keep state that should survive closing in the parent, since the content is unmounted. In Settings, expand Notification defaults and activate Reset frequency to Daily to try the focus return.

The Input gallery's Feedback form shows field-specific errors after an invalid submission and focuses the first invalid field. Fixing a field clears its error and preserves the other entry. A successful submission confirms the result through the status announcement API. Use `TextField.required` to expose the requirement and `TextField.error_text` to describe validation failures.

The gallery remembers the selected theme, Reduce Motion, and the Layout divider position across browser reloads and Linux app restarts. Use **Settings → Reset appearance** to restore those defaults. Missing or unreadable saved settings fall back to the defaults.

The Settings gallery's Reduce motion switch applies to dialogs, navigation drawers, disclosures, and switch transitions across the gallery. Dialogs and drawers return focus to their opener as soon as they close, and their controls are removed from the accessibility tree during the exit animation. Widgets can read `ThemeData.motion` for transition durations, use `SlideIn` for an entrance, or drive custom transitions with `Animation(T)` and the view scheduler.

## Experimental Linux bridge

The native window backend can register its accessibility tree on the AT-SPI bus through PhantomUI's Zig D-Bus client. The bridge publishes compositor window activation, control names, descriptions, roles and states, focus and actions, and text reads and replacement. Start the Input demo in a Linux desktop session with an AT-SPI registry to try it.

```sh
cd examples/app
zig build
PHANTOM_ATSPI=1 PHANTOM_DEMO_ROUTE=/input ./zig-out/bin/demo
```

Use `PHANTOM_DEMO_ROUTE=/layout` to try structural navigation. In Orca, cycle structural navigation to GUI mode and use the next-heading command to reach “Sortable table of 3,000 records.” Page titles are level 1 and section titles are level 2. The main content and primary navigation are landmarks. On compact layouts, the navigation landmark appears inside the open drawer. Orca 50.2 may turn structural navigation off after a native focus change. Cycle back to GUI mode if the next command is unavailable.
