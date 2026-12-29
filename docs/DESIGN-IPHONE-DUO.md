# DeskWidget Companion on the iPhone Duo

The user's iPhone is an iPhone Duo (a foldable), so the app and its Live Activity have to look right on both
screens and while switching between them. These rules follow the ones MailHub's iOS app set with the user on
2026-12-16. Follow them in every change to `App/`, `Shared/` and `Activity/`.

## The screens

| Screen | Size (points) | Layout |
|---|---|---|
| Flat iPhones | at most 440 on the short side | the normal iPhone layout |
| Duo, folded: **outer screen** | 466 × 678 | the iPhone layout; by third-party notes on iOS 27.1 the tabs and toolbar go in a side bar here too (not checked on the phone) |
| Duo, unfolded: **inner screen** | about 669 × 951 | the same app, with the tabs and every toolbar button in the **reserved bar on the right edge, below the camera**, when it is held sideways; held upright, iOS keeps the bars at the top and bottom |

Tell the inner screen apart by the window's size (`ScreenKind` in `App/ScreenLayout.swift`: short side ≥ 560 pt on a
phone), never by the model or `userInterfaceIdiom` alone. Don't hard-code the inner screen's size, the bar's
width or the camera's position.

## The rules

1. **Every menu item is standard, so the system can move it into the bar.** Tabs are the one `TabView` in
   `MainTabs` (Jobs, Claude, Settings); actions are toolbar items (Refresh, Show on the Lock Screen, Remove this
   pairing). Each is a `Label` with a title and an SF Symbol. Never draw a bar or a row of action buttons by
   hand, never opt out of the vertical bar, don't put actions in `.principal`. Buttons inside a page's content
   (Pair, on the pairing form) aren't menu items.
2. **The outer screen is a flat iPhone.** Nothing Duo-specific happens there. The tab bar shrinks while you
   scroll down (`minimizingTabBar`, iOS 26+). Pushed pages keep the system's back swipe.
3. **Content stays clear of the bar, the camera and the fold.** Interactive content respects the safe area;
   nothing sits under the camera or on the fold of a half-open phone.
4. **Folding keeps your place.** One view tree on every screen; the selected tab lives in `AppModel`.
5. **Unfolding:** the page opens out from the middle (0.94 → 1, spring 0.55 s, bounce 0.16) and a light in
   DeskWidget's blue runs from the crease to both edges (0.8 s). Not at launch, not on folding, nothing with
   Reduce Motion.
6. **The look:** always dark, DeskWidget's colours (`Palette`). Touch targets at least 44 × 44 pt. On the wider
   screen use the room for more content, not bigger text.

7. **The Claude tab** is a page of DeskWidget's (`assets/claude.html`) and tells the screens apart by its own width
   (500 px wide and high). On the outer screen the picture fills the height and is dragged sideways. On the inner screen the PC gives
   Claude's window the view's shape, so all of it fits; folding or leaving puts it back.
8. **A page's buttons** (Claude, reviews): on the inner screen the page hands the buttons marked `data-symbol` to the app
   (the `menu` message: id, title, SF Symbol, off) and hides its own; `PageMenuItems` makes them toolbar items, so iOS puts
   them in the bar. Adding or changing one needs no app build. Text fields stay on the page. The outer screen's bar is too
   short for them: there the page keeps its row.

## The Live Activity

- The Lock Screen strip (`JobStrip`) has no fixed width: `ViewThatFits` shows the longest row of batch blocks
  and gauges that fits, about four on a flat iPhone and more on the inner screen. The relay sends up to 8 jobs
  for that (`SHOWN`); the payload stays under APNs' 4 KB (tested in `test_state_size_and_order`).
- The height limit (about 160 pt) is the same on every screen: one header and one row.
- **The narrow island.** On the Duo the Dynamic Island sits in the side bar, and iOS shows only the compact
  leading view, inside a 28-pt circle (`isDynamicIslandLimitedInWidth`, iOS 27; Apple's page names the iPhone
  Duo, iPhones in landscape and two activities on an iPhone 18 Pro). There the activity is one `IslandToken`: the
  lead job's ring in its colour (cut into runs for a batch) with its figure inside (runs done, or the percent).
  In the side bar the pill keeps a slot for the trailing view *under* the leading one even when it is empty (seen
  on the phone, 2026-12-17: the lower half stayed blank), so the trailing view is the next current job's token, or,
  with one job, its time left counting down. The pill's black is the system's: no API makes it see-through
  (`keylineTint` only colours its outline). The minimal view is the lead's token. Where the island is
  wide, the compact view stays ring + short title + figure. No text in the narrow view: it would be truncated.

## Checking

The app compiles only in GitHub Actions (no Mac here). The workflows pick the newest Xcode on the runner;
the vertical bar needs the iOS 27.1 SDK or later. Check a change at 393 pt wide (a regular iPhone),
466 × 678 (the outer screen) and about 669 × 951 (the inner screen).
