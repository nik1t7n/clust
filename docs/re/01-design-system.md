# 01 - Design system and hover/interaction states (Claude desktop, Code tab)

Source roots (abbreviated below):
- `B` = `/var/folders/vj/wfty3f_x36d273_1djtprxc00000gn/T/re/claude-ion/extracted/assets/v1/`
- `CSS` = `B/c6a992d55-OVvlmLUa.css` (tailwind + cds tokens), `SS` = `B/shared-styles-CIGh7RfD.css` (dframe/epitaxy `--df-*`)
- `SF` = `B/shared-frame-DaLt-qSf.js` (Tooltip, Menu, Popover, Button components), `index.html` (root attrs)

All CSS px values below assume `--cds-rem-scale = 1` (macOS). The scale 16/17 exists only under `@supports (font:-apple-system-body) and (-webkit-touch-callout:default)` (iOS). 1rem = 16px.

## 0. Critical facts

1. **Reference screenshots are zoomed 1.2x.** Measured: a 27-character tooltip is 225pt wide where 13px SF gives ~185pt (x1.2); sidebar row pitch 40.6pt = (32+2)*1.2. Divide every distance measured in `reference/` by 1.2 to get CSS px. Sidebar width 364pt in the shot = ~304 CSS px (it is user-resizable, default 288).
2. **Colour system in the desktop app is `data-color-version="v2"`** (`index.html`; forced by `ev()` in `B/shared-50-BaaNsAVn.js`: `r.setAttribute("data-color-version","v2")` when the dframe is on). v2 is **neutral gray** (pure `#RRGGBB` with R=G=B), NOT the warm v1 (`60 2.1% 18.4%` = #30302E) that `Theme.swift` currently encodes. `Theme.swift` dark values (#262624, #1F1E1D, #30302E...) are v1 and are wrong for the desktop app. Screenshot colours cannot be used to verify (owner's custom blue/navy theme).
3. **Accent is blue, not clay.** `--cds-role-accent-450 = blue-450 #257de0`, fill hover `blue-500 #2370cd` (light) / `role-accent-400` = `blue-400 #338ced` (dark). Clay `#d97757` (`--cds-clay`, emphasized `#ba5b3c`) is the brand colour only (logo, `fill-brand`). The amber toggles/checkmarks in the screenshots come from the owner's theme or the warning role (bypass permissions): UNVERIFIED which.
4. **Fonts are the macOS system font.** Settings screenshot shows Interface font = "Default · System", Response font = "Match interface". With `data-font=system`, `--cds-font-sans = --cds-font-system = ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, ...` => SF Pro. Chat (response) text is sans, NOT serif. (`--font-claude-response` is `var(--font-ui)` in this mode; the serif "anthropic-serif" is only used if the user picks Anthropic fonts.) Mono: `--cds-font-mono = "anthropic-mono"?, "SF Mono", ui-monospace, Menlo...` (the `anthropic-mono` face is only picked when the Anthropic font setting is on; default resolves to SF Mono).

## 1. Typography

Source: `.cds-root{...}` block (`CSS` line ~1105 after newline-splitting) and `.text-*` utilities.

| Role / class | size | line-height | weight | Notes |
|---|---|---|---|---|
| `text-caption` / `--cds-font-size-caption` | 12px | 17px | 400 | timestamps ("Just now"), counters |
| `text-footnote` | 13px | 17px | 400 | menu group header uses `text-footnote font-medium text-muted`; menu hint cells; tooltip |
| `text-code` | 13px | 19px | mono | code blocks, diffs (`--cds-leading-code` 1.1875rem) |
| `text-body` | 14px | 20px | 400 | default UI: sidebar rows (`--df-row-font` .875rem), menu items, buttons, composer footer |
| `text-prose` / `--cds-font-size-prose` | 15px | 21px | 400 | user bubble text, prose paragraphs (`.prose` uses `--cds-leading-prose` 1.3125rem) |
| `text-heading` | 15px | 20px | 520 header axis | |
| `text-title` | 22px | 28px | | |
| `text-page-title` | 24px | 32px | | |
| `text-display` | 28px | 36px | | |

Transcript sizing (`CSS` `.epitaxy-transcript-typography`): container `--chat-body = prose (15px)`, `--chat-line = 21px`; but inside `[data-cds=AssistantMessage][data-turn-key]` and `[data-cds=UserMessage][data-turn-key]` `.text-body` children are forced to `--chat-body = body (14px) / 20px`; paragraphs rendered as `.prose` (class `epitaxy-reply-size-line` resets to prose 15/21). Measured from the screenshot: assistant paragraph line pitch 24.8pt/1.2 = 20.7px => **assistant prose 15/21** is the match. Code font size overridable via `--epitaxy-code-font-size`.
Chat paragraph spacing: `--chat-turn-gap = 0.75 * line = ~15.75px`, `--chat-item-gap = 0.5 * line = ~10.5px`, `--chat-gutter = 32px` (16px when tile width <= 560px). `.prose` flow `--_prose-flow-base = .75em` between blocks.

Weights (`CSS` `.cds-root[data-font=system]`): variable-axis values `body wght 380`, `control 420`, `header 500`, `badge 480`; named: regular 400, medium 500, semibold 580, bold 600; `--cds-font-weight-control: 435` (non-system). `font-medium` resolves to control weight (420 system). Sidebar rows, titles, menu items: `font-normal font-control` => ~regular (380-420). Section headers in sidebar (`[data-sidebar-group-label]`): color `--cds-text-primary`, size 13px (`--df-group-font`), regular. For SwiftUI: use `.system(size:, weight: .regular)` everywhere; for medium use `.medium` (500). If using NSFont continuous weights: 380 ~ -0.02, 420 ~ 0.04, 500 ~ 0.23.

Other fixed sizes: tooltip text 13/18 (below), tooltip detail `text-[0.6875rem]` 11px, shortcut hint in tooltip 12px (`text-[0.75rem]`), tooltip kbd/hint ink `--cds-text-muted`, menu hint `max-w-[160px] truncate text-footnote text-muted`, status line in sidebar group font 13px. Composer input: `--prompt-text-size = prose 15px`, `--prompt-line-height = max(1.3125rem = 21px, ...)` (`CSS` `.epitaxy-root{--prompt-text-size...}`). Composer footer chips ("Opus 5.5 High", "Bypass permissions"): ghost Button `text-body` 14/20 (UNVERIFIED size; inferred from Button base class). Activity row ("Ran 3 commands >"): `text-body text-secondary` 14/20 inside a row that is transcript-typography 15px in the screenshot; UNVERIFIED exact (`B/c09a4f97e-CpFBroDv.js`, `B/ce5658dc8-CuXsfh-w.js`).

## 2. Colour tokens (v2, neutral). Hex derived from `--cds-gray-*` (CSS line ~224912)

Gray scale used: 0 #ffffff, 10 #fcfcfc, 20 #f9f9f9, 30 #f6f6f6, 40 #f3f3f3, 50 #efefef, 60 #ececec, 70 #e9e9e9, 80 #e6e6e6, 90 #e3e3e3, 100 #e0e0e0, 150 #d1d1d1, 200 #c2c2c2, 250 #b3b3b3, 300 #a4a4a4, 350 #959595, 400 #878787, 450 #797979, 500 #6b6b6b, 550 #5e5e5e, 600 #515151, 650 #444444, 700 #383838, 750 #2c2c2c, 800 #202020, 810 #1e1e1e, 820 #1c1c1c, 830 #1a1a1a, 840 #181818, 850 #151515, 860 #131313, 870 #111111, 880 #0f0f0f, 890 #0d0d0d, 900 #0b0b0b.
Dark mode inverts `--cds-neutral-N` (neutral-900 = gray-0 white).

### 2a. Semantic cds tokens (what epitaxy/dframe components actually use)

| Token | Light | Dark | Source |
|---|---|---|---|
| `--cds-surface-0` (= `--cds-page-bg`) | #f9f9f9 | #0b0b0b | CSS surface block (`:where(.cds-root[data-mode])` / dark `@media`) |
| `--cds-surface-1` (transcript, `--df-bg-page`) | #fcfcfc | #151515 | same |
| `--cds-surface-2` (`surface-panel`) | #ffffff | #1a1a1a | same |
| `--cds-surface-3`, `--cds-surface-popover` (menus, popovers, composer, tooltip bg dark) | #ffffff | #202020 | same; composer: `bg-surface-popover` in `B/2bbd7a7e...js` `overflow-hidden bg-surface-popover rounded-composer shadow-composer` |
| sidebar bg (`--df-sidebar-bg`, dframe) | #fcfcfc (gray-10) | `color-mix(srgb, page-bg(surface-1 #151515) 80%, black)` = #111111 | `SS` line 338/357. Web variant alt: `--df-web-sidebar-bg = color-mix(surface-0 50%, surface-1)`. UNVERIFIED which applies in the Electron build (screenshot has vibrancy/custom theme) |
| `--cds-text-primary` | #0b0b0b | #efefef (gray-50) | `--cds-text-primary` |
| `--cds-text-secondary` | #515151 (neutral-600) | #c2c2c2 (gray-200) | |
| `--cds-text-muted` | #878787 | #878787 (gray-400) | |
| `--cds-text-disabled` | alpha-4 (35% ink) | alpha-4 | |
| alpha ink | #0b0b0b | #ffffff | `--cds-wash-ink = neutral-900` |
| `--cds-alpha-0..9` | 0, 5, 10, 20, 35, 50, 60, 70, 85, 95 % of ink | same | CSS |
| `--cds-border` (= alpha-2) | 10% ink | 10% white | |
| `--cds-border-line` | 12% ink | 12% white | |
| `--cds-border-line-muted` (menu separator) | 10% ink | 10% white | |
| `--cds-border-strong` | alpha-3 20% | 20% | |
| `--cds-border-stronger` | 40% ink | | |
| `--cds-fill-ghost-hover` | alpha-1 5% | 7.5% white | dark block: `hsl(from neutral-900 h s l / 7.5%)` |
| `--cds-fill-ghost-selected` | alpha-2 10% | 15% white | |
| `--cds-fill-button-ghost-hover` (icon/ghost buttons) | 10% ink | 7.5% white | |
| `--cds-fill-secondary` / hover | 5% / 7.4% | 10% / 14% | |
| `--cds-fill-card` / card-hover | 3% / 5.5% ink | 3% / `--cds-bg-neutral` (5%) | |
| `--cds-bg-neutral` / hover | 5% / 10% ink | 5% / 10% white | |
| **user bubble** `--cds-bg-user-message` | `--cds-bg-neutral` 5% ink | 5% white over surface-1 (#151515 => ~#1d1d1d) | `B/shared-21-Chwz_IaP.js` `bg-[var(--cds-bg-user-message)]`; hovering the row: `--cds-bg-neutral-hover` (10%) |
| `--cds-fill-accent` | blue-450 #257de0 | #257de0 | role-accent-fill |
| `--cds-text-accent` | blue-600 #1757ac | blue-300 #6aabf1 | |
| `--cds-bg-accent` | 12% blue-450 | 12% | |
| `--cds-fill-danger` / `text-danger` | red-500 #c83839 / red-600 #a42528 | red-450 #dc3c3d / red-250 #f49090 | |
| `--cds-fill-success` / `text-success` | green-450 #10a122 / green-600 #006c10 | #10a122 / green-250 #72d071 | |
| `--cds-fill-warning` | yellow-450 #ae7303 | yellow-200 #fbb315 | `--cds-role-warning-fill` |
| `--cds-text-git-added` | #1e9e3c | #32d74b | |
| `--cds-text-git-removed` / closed | (red) / #ff3a30 | #ff6159 | |
| `--cds-text-git-merged` | #8e6bd9 | #b796ff | |
| `--cds-text-git-conflicting` | #c5621b | #fa832e | |
| `--cds-text-git-draft` | #737373 | #a6a6a6 | |
| `--cds-bg-git-*` | 20% of git colour | 20% | diff add/remove line backgrounds |
| `--cds-clay` / emphasized | #d97757 / #ba5b3c | | brand only |
| `--cds-backdrop` (modals) | | #00000080 | |
| `--cds-composer-ring` | 12% ink | 8% white | |
| tooltip bg/fg | gray-900 #0b0b0b / gray-0 | surface-popover #202020 / text-primary #efefef | `--cds-role-tooltip-bg/fg`, `--cds-tooltip-bg/fg` |
| shortcut cap ink / line | muted / currentColor 18% | gray-300 #a4a4a4 / currentColor 22% | |
| window inactive ink | alpha-5 (50%) | alpha-4 (35%) | `--df-inactive-ink`; sidebar/titlebar icons `filter:grayscale()` when `data-window-active=false` |
| `--cds-opacity-disabled` | 0.4 | 0.4 | |

### 2b. Legacy `--bg-*`, `--text-*`, `--border-*` (HSL v1 vs v2 map; still used by some Tailwind classes `bg-bg-100`, `text-text-200`)

v2 mapping (`CSS` `[data-color-version=v2][data-theme=claude]` block, ~byte 348120):

| Token | Light (v2) | Dark (v2) |
|---|---|---|
| bg-000 | gray-0 #ffffff | gray-800 #202020 |
| bg-100 | gray-20 #f9f9f9 | gray-850 #151515 |
| bg-200 | gray-40 #f3f3f3 | gray-870 #111111 |
| bg-300 | gray-50 #efefef | gray-890 #0d0d0d |
| bg-400 / 500 | gray-80 #e6e6e6 | gray-900 #0b0b0b |
| text-000 / 100 | gray-860 #131313 | gray-20 #f9f9f9 |
| text-200 / 300 | gray-700 #383838 | gray-200 #c2c2c2 |
| text-400 / 500 | gray-450 #797979 | gray-350 #959595 |
| border-100..400 (base color; alpha applied by utility) | gray-810 #1e1e1e | gray-100 #e0e0e0 |
| accent-000/100 | blue-600 #1757ac / blue-500 #2370cd | blue-200 / blue-350 #519ced |
| accent-brand | clay #d97757 | #d97757 |
| brand-000/100/200 | clay-emphasized #ba5b3c / #ba5b3c / #d97757 | #ba5b3c / #d97757 / #d97757 |
| danger-000/100 | red-600 #a42528 / red-450 #dc3c3d | red-200 #f7a7a7 / red-350 #eb6263 |
| success-000/100 | green-600 #006c10 / green-450 #10a122 | green-200 #90da8e / green-400 #0aac23 |
| warning-000/100 | yellow-600 #794c02 / yellow-450 #ae7303 | yellow-200 #fbb315 / yellow-350 #d28e05 |
| accent-pro-100 | violet-450 #785ee8 | violet-350 |

v1 (legacy HSL, only if `data-color-version` is NOT v2, i.e. claude.ai web): bg-000 `0 0% 100%` light / `60 2.1% 18.4%` dark (#30302E); bg-100 `48 33.3% 97.1%` #FAF9F5 / `60 2.7% 14.5%` #262624; bg-200 `53 28.6% 94.5%` #F5F4ED / `30 3.3% 11.8%` #1F1E1D; bg-300 `48 25% 92.2%` #F0EEE6 / `60 2.6% 7.6%` #141413; text-000 `60 2.6% 7.6%` / `48 33.3% 97.1%` ; text-200 `60 2.5% 23.3%` / `50 9% 73.7%`; text-400 `51 3.1% 43.7%` / `48 4.8% 59.2%`; border base `30 3.3% 11.8%` / `51 16.5% 84.5%`; accent-brand `15 63.1% 59.6%` (#D97757). Source: `CSS` byte 63159-66800. This is what `Theme.swift` encodes. Use v2 for the Code tab.

### 2c. dframe zone colours (`SS` line 338/357)
`--df-z0/z1/z2/z4` (HSL): light `0 0% 100%`, `96.1%`, `92.2%`, `83.9%` (#fff, #f5f5f5, #ebebeb, #d6d6d6); dark `3.9%` (#0a0a0a), `10.2%` (#1a1a1a), `14.9%` (#262626), `23.9%` (#3d3d3d). `--df-surface-primary` = z0 light / z1 dark. `--df-hover = --cds-fill-ghost-hover`, `--df-selected = --cds-fill-ghost-selected` (inside `.dframe-sidebar`). `--df-sidebar-icon-rest = --cds-text-secondary` (sidebar leading icons; text-primary inside pinned list); icon turns to text colour (`inherit`) when row hovered, focused, menu open or selected (`SS` lines 169-178).

## 3. Radii, sizes, paddings

| Thing | Value | Source |
|---|---|---|
| `--cds-radius` (buttons, menu items, small controls) | 8px | `.cds-root` |
| `rounded-card` (panels, bubble) | 12px (= radius + 4) | `.rounded-card` |
| `rounded-dialog` | 16px (= radius + 8) | |
| **popover/menu popup radius** | 14px (`calc(var(--cds-radius)+0.375rem)`) | `OE` in `SF` |
| **composer radius** `--cds-radius-composer` | 14px | `.cds-root` |
| tooltip radius | 6px | `SF` tooltip class |
| **user bubble radius** | 12px; padding x 16 (`--cds-pad-lg`), y 12 (`--cds-pad-md`); max measure 85% (`--cds-message-bubble-measure`); stack gap 2px | `--cds-message-bubble-*` |
| `--cds-pad-xs/sm/md/lg/xl` | 6 / 8 / 12 / 16 / 24 px | |
| `--cds-gap-xs/sm/md/lg/xl` | 8 / 12 / 16 / 28 / 40 px | |
| `--cds-h-control` (default button, menu item single line) | 32px; `--sm` 28, `--xs` 24, `--lg` 40; nested 22 | |
| `--cds-icon` | 20px (sm/xs sizes: 16px) | |
| Icon-only ghost button | `aspect-square w-control px-0` = 32x32 (28x28 when `size="sm"`), radius 8 (+1 `--cds-button-radius-add` in some contexts), icon 20 (16 when sm) | `ol` in `SF` |
| Text button padding x | `min(--cds-pad-md 12, --cds-button-pad-max)`; gap 1.5 (6px) | |
| Sidebar width | 288 default, left inset 8 (floating card variant; radius 8; `--df-shadow-card`) | `SS` 358 |
| Sidebar row | height 32px (`--df-row-h`), radius 8 (`--df-radius-pill`), font 14px, leading slot 28px, icon 20px, row gap 4px (8 in `df-sidebar-geometry`), `--df-row-px` 2px, row stack gap 2px, row trailing control 24px (`--df-row-ctl`) with inset 4px, pad-end 8px | `SS` 339/200 |
| Sidebar nesting | indent 20px per level (`--df-family-step` 20, guide line 1px `--cds-border`) | `SS` 234-257 |
| Sidebar group label | height = row-h 32, margin-top 10-2=8 (non-web) or 16+4-2=18 (web), font 13px, colour text-primary in sidebar / muted otherwise | `SS` 203 |
| Sidebar footer avatar button | 32px (`--df-footer-btn-size`), footer gap 6 | |
| Header / titlebar | `--df-header-h = 48px` (`--frame-row-h`), `--df-chrome-bar-height` 44px, traffic light spacer 74px, pill 32px (`--df-pill-size`), nav pair extent `2*28-4 = 52px`, collapsed left offset 8/10px | `SS` |
| Menu popup | min-w 128, max-w 320, padding 6px (measured: text starts 16px from edge = 6 + item px 10), radius 14, flex col | `OE`, `kE` |
| Menu item | `flex w-full items-center gap-xs(8) px-2.5(10) py((32-20)/2 = 6) rounded(8) text-body font-control`; min height 32 (single line), multi-line description rows grow (description is `text-footnote`-ish muted below label; `descriptionLines` clamp via `--cds-menu-description-lines`) | `PT` in `SF` |
| Menu separator | `mx-2.5 my-1 h-px` colour `--cds-border-line-muted` | `VD` |
| Menu header / group label | `px-2.5 py-1 text-footnote font-medium text-muted` (hidden if first and equals trigger label) | `HD`, `UD` |
| Menu checkmark | 20px icon cell at trailing edge (`checkPosition` default trailing; leading for checkbox), colour `--cds-fill-accent` (inline style) | `PD` |
| Popover (generic) | radius card 12 + shadow-panel; body `p-lg`=16px, max-w `clamp(280px, 17.5rem, 45vw)`, side offset 6px | `Rv`/`wv` in `SF` |
| Composer | radius 14, bg surface-popover, ring 1px (dark inset 8% white; light outer 12% ink), shadow `0 4px 20px` black 3.5% (`.shadow-composer`) | `CSS` |
| Message bubble bg | see 2a | |
| Scroll fade etc | `--epitaxy-top-fade-height` (not extracted) | |

## 4. Hover / active / focus states

| Element | Rest | Hover | Pressed / selected / open | Transition | Cursor | Source |
|---|---|---|---|---|---|---|
| Ghost icon button (top bar, sidebar header, drawer) | transparent, icon text-primary (secondary in sidebar rest) | bg `--cds-fill-button-ghost-hover` (dark 7.5% white, light 10% ink) | held: extra layer `--cds-fill-ghost-hover` on top (cds-btn-press; no scale, no darker colour); `aria-pressed` => text-accent; popup open (`aria-expanded`) = same fill as hover | bg swaps instantly; only `box-shadow` has `transition-shadow 60ms` (`--cds-dur-fast`) | `--cds-cursor-interactive` = pointer | `ol`/`sl` in `SF`, `.cds-btn-press*` in `CSS` |
| Secondary button | fill-secondary (dark 10% / light 5%) | + ghost-hover layer | | | pointer | `sl` |
| Primary button | fill-primary (neutral-900: white in dark) | fill-primary-hover (gray-100 dark / gray-750 light) | held layer `fill-primary-layer` (#0000001a dark / #ffffff26 light) | | pointer | |
| Disabled | | | opacity 0.4 (`opacity-disabled`) or text-button-disabled | | default | |
| Sidebar row (`hit-row`) | transparent, text-secondary, icon text-secondary | bg `--df-hover` (7.5% white dark / 5% ink light), text-primary | selected (`data-selected=focused|open`): bg `--df-selected` (15% / 10%) + text-primary; selected+hover: extra ghost-hover layer (`background-image linear-gradient`); `data-menu-open` / context menu open: hover fill | no transition (instant) | default arrow (row is a button; `cursor-grab` on draggable rows) | classes in JS (`hover:bg-[var(--df-hover)] data-[selected=focused]:bg-[var(--df-selected)] ...`), `SS` 173 |
| Sidebar row focus-visible | | | `inset 0 0 0 1px --cds-fill-accent` + glow `0 0 6px 0 accent 20%` | | | |
| Sidebar row trailing "..." and count controls | hidden (`df-sidebar-hover-reveal`, opacity 0) | visible on row hover or focus (opacity 1) | | opacity fade (not extracted; `--df-dur-fast` .12s / `--df-ease-out` cubic-bezier(.32,.72,0,1) are the dframe defaults) | | `SS` 253 |
| Sidebar row control (24px "..." button) | | bg `--df-hover`, text-primary | | | | `df-row-control size-6 rounded-md` |
| Menu item | text-primary on transparent | `data-[highlighted]` (hover or keyboard) bg `--cds-fill-ghost-selected` (15% white / 10% ink), no text change | submenu open (`data-popup-open`): bg ghost-hover; highlighted+open: ghost-selected. Press: `--menu-row-held-layer-override` | instant | default | `PT`, `PD` |
| Menu item destructive (`variant=danger`) | text-danger | highlight uses danger layer | | | | `jT` |
| Activity row ("Ran 4 commands >") | text-secondary (screenshot ~ #c2c2c2 dark, caret muted) | text goes primary; muted spans `[&_span.text-muted]` -> secondary with `transition-colors duration-200`; icons `cds-Icon:transition-colors duration-200` | | 200ms (tailwind default ease for `transition-colors`: cubic-bezier(.4,0,.2,1)) | pointer | `B/c09a4f97e` / `c3e2391e3` class strings. Exact row hover colour UNVERIFIED |
| Message action bar (Copy, Fork, Pin, Read aloud, timestamp) | hidden (revealed when assistant message hovered/focused; `feed-bubble-reacts` + `[data-feed-pill-band]`) | each action = ghost icon button `size=sm` (28px, icon 16) | | reveal timing UNVERIFIED | pointer | `B/c1c1ec7b9-vM1Im3Y_.js` (`HX`), `.feed-bubble-reacts` in `CSS`. Timestamp "Just now" = `text-caption text-muted` |
| User bubble | bg 5% | row hover/menu open: `--cds-bg-neutral-hover` (10%) via `--feed-bubble-mix:16%` variant | | | text cursor | `CSS` ~line 19806 |
| Composer footer chips ("Opus 5.5 High", "Bypass permissions", "This computer") | ghost button | ghost-hover fill | popup open: fill-ghost-hover; screenshot shows pill with radius 8 at ~30px height | 60ms shadow only | pointer | `ol` |
| Links in prose | | `hover:underline underline-offset-[3px]` seen for file-link titles; composer link colours `#184e95`(light)/`#9fc5f4`(dark), hover `#256bc1`/`#5599e7` (`--cds-chat-composer-link*`) | | | pointer | |
| Focus ring (generic `shadow-focus`) | | | `inset 0 0 0 1px page-bg, 0 0 0 1px --cds-fill-accent, halo 0 0 6px 1px` (light: `--cds-bg-accent` 12% blue; dark: role-accent-600 at 60%). Danger variant same with fill-danger | 60ms box-shadow; `focus-visible` only; `data-cds-focus-by=key` for keyboard | | `--cds-focus-shadow` in `CSS` |
| Press scale | none anywhere in the button system (no transform on :active) | | | | | |
| Reduced motion | `motion-reduce:transition-none`, `data-reduce-motion` | | | | | |

Window inactive (`data-window-active=false`): sidebar/titlebar icons grayscale, ink alpha 35% (dark), `--cds-focus-halo:initial`, accent roles desaturate to gray.

## 5. Tooltips

Component: `vx`/`yx`/`_x` in `SF` (`data-cds="Tooltip"`, base-ui).
- Default open delay **300ms** (`Gx=300`; overridable via context `Kx`). Close delay default (instant-ish), `closeOnClick` true, hover on popup disabled unless `hoverable`. Pointer jitter filter: mouse moves < sqrt(2)px inside `delay+100ms` do not re-arm. Only one tooltip open at a time (`Bb/Hb` closeInstant on the previous). Also opens on keyboard focus-visible. Opens instantly (`data-instant`, duration 0) when moving between adjacent tooltips (`Ib({immediate:true})`, the `data-[instant]:duration-0` class).
- Placement: `side` default `top`, `sideOffset` **4px**, `align` center; the top-bar and sidebar toggle buttons pass `tooltipSide:"bottom"` (nav buttons) or `"right"` (sidebar toggle, `left` in RTL). Collision padding from container; positionMethod fixed.
- Style (class string in `SF`): `px-2 rounded-[6px] bg-[var(--cds-tooltip-bg)] text-[var(--cds-tooltip-fg)] shadow-sm (dark: shadow-panel-sm) text-[13px]/[18px] font-normal`; single-line: `inline-flex items-center gap-2 min-h-[24px] max-w-[240px] py-[3px]`; multi-line / detail: `flex flex-col gap-0.5 max-w-[240px] whitespace-normal py-1.5(6px)`. Text `text-balance`. Colours: dark bg #202020 on any surface, fg #efefef; light bg #0b0b0b, fg #ffffff.
- Shadow: `--cds-shadow-sm` = `0 1px 2px 0 gray-900@6%, 0 2px 8px 0 shadow-color (light 8% / dark #0000003d)` plus ring (dark: inner 1px 10% white `--cds-ring-inner:1px`; light: outer 1px 10% ink).
- Animation: `transition-[opacity,scale] duration-snap (120ms) ease-[cubic-bezier(.1,1.18,0,1) (opacity), cubic-bezier(.32,.72,0,1) (scale)]`, `origin = var(--transform-origin)` (anchor side), start/end state opacity 0 and scale 0.98.
- Shortcut chip inside tooltip: component `fx` -> `Ao keys variant="text"`: no capsule, plain glyph text (e.g. `⌘.`) in `text-[12px]` with ink `--cds-text-muted`, gap 8px after the label, `self-start`. The bordered kbd "cap" variant (used in menus/settings: `border` + `bg --cds-shortcut-cap-fill transparent`, line `currentColor 18-22%`, ink gray-300 dark) is `[⌘][K]` as two caps (seen in Settings screenshot: ~20x20px caps, radius ~4-6, 12px text) (cap geometry UNVERIFIED).
- Detail line: `text-[11px]` second line (muted).
- Truncation tooltip on sidebar rows (screenshot `hover_sidebar_row`): text only, observed height ~21 CSS px (25pt/1.2), width tight; does not match min-h 24 exactly, probably a smaller variant; UNVERIFIED.
- Wording found (labels, defaultMessage): "Hide sidebar"/"Show sidebar" (shortcut `cmd+b`, `toggle_sidebar` in `B/cd166ef60-9k9bBf2_.js`, side right), "Go back"/"Go forward" (side bottom; shortcuts back `cmd+[`, forward `cmd+]`), "Back"/"Forward" (`B/index-Ca4ahb0r.js`), "New session" (`cmd+n`; `cmd+shift+o` for "new conversation" variant), "Close" (`cmd+w`), "Settings" (`cmd+,`), "Copy" (copy button tooltip, switches to "Copied"/Check icon), "Read aloud"/"Pause"/"Resume", "Expand"/"Collapse", "Run in background" (shortcut = `backgroundTasks`), "Home".
- Code-session shortcuts (`B/shared-19-WLS-hbwS.js`, mac): terminal pane `cmd+J` (also ctrl+`), diff pane `cmd+shift+D`, files pane `cmd+shift+F`, browser pane `cmd+shift+B`, preview pane `cmd+shift+P`, close side pane `cmd+\`, side chat `cmd+;`, jump prev/next prompt `cmd+alt+up/down`, pin `cmd+alt+P`, rename `cmd+alt+R`, fork `cmd+alt+O`, open PR `cmd+alt+G`, archive `cmd+alt+A`, mark read `cmd+alt+U`, new session from current `cmd+shift+N`, shortcuts modal `cmd+/`, quick chat `cmd+ctrl+K`, file upload `cmd+U`, model selector `cmd+shift+.`, extended thinking `cmd+shift+E`, dictation `cmd+D`, session switch `cmd+1..9`, next/prev session `cmd+shift+] / [`. The "Show side panel ⌘." (`cai_rosy_feather_toggle = cmd+.`) tooltip exists in the registry but the exact label string was not located (UNVERIFIED).
- Sidebar-row context menu letter hints (`Pin P`, `Mark as unread U`, `Rename R`, `Fork F`, `Archive A`, `Delete D`, `Copy link C`) are `shortcut:"p"`, `"u"`, `"r"`... in `B/c0c543e99-Dnwiqilb.js`: single plain letters, shown as muted text on the trailing edge (`Ne && "pointer-coarse:-me-1"`), rendered by the same shortcut component (text variant).

## 6. Popover / menu shell

| Property | Value | Source |
|---|---|---|
| Background | `--cds-surface-popover` (#202020 dark / #ffffff light) | `kp("popover")` |
| Shape | radius 14px (menus); 12px (`rounded-card`) for non-menu popovers | `OE` vs `kp` |
| Shadow + ring | `--cds-shadow-popover`: dark `0 8px 24px #00000052, 0 2px 6px #0003`; light `0 8px 24px #0000001f, 0 2px 6px #00000014`. Ring: `--cds-ring-color` = `--cds-border` (alpha-2, 10% ink/white); dark = inner (inset) 1px, light = outer 1px. (screenshot confirms a faint light 1px edge) | `.shadow-panel`, `.cds-root` |
| Text | `text-body font-normal text-primary` | |
| Item | see section 3; hover/highlight fill ghost-selected | |
| Description line | `text-footnote`-sized muted/secondary under the label (e.g. "Claude handles permission decisions"); in screenshots secondary colour ~ text-secondary; label 14/20, description 13/17 (UNVERIFIED precise) | |
| Hint / badge ("Recommended") | pill, `text-footnote`, bg ~ `--cds-bg-neutral`/tint, radius full (UNVERIFIED classes) | screenshot |
| Number key hints (1..5) | trailing, muted, via `shortcut`/`hint` cell (`max-w-[160px] truncate text-footnote text-muted`, `ms-md` = 16px left margin) | `PD` |
| Checkmark | trailing, 20px cell, colour `--cds-fill-accent` (inline) | `PD` |
| Group header ("Mode") | `px-2.5 py-1 text-footnote font-medium text-muted` | `HD` |
| Open animation | `transition-[opacity,scale] duration-snap(120ms) ease-[fade, snap]`, from opacity 0 + scale .98 (menus); generic popovers: 200ms (`duration-base`) ease-out, from opacity 0 + scale .97; both `origin = anchor` (`--transform-origin`) | `SF` class strings |
| Close animation | same properties reversed, `data-[ending-style]`: opacity 0, scale .98; `data-[instant]` duration 0 | |
| Submenus | open on hover with pointer-aim hold (`aim` / `hold` safe-triangle logic, ~3 move samples) | `LD` |
| Modal/sheet backdrop | `bg-backdrop` = #00000080 (dark), fade `duration-base` (200ms) `ease-out`; sheets slide `translate-y(100% + 1.5rem)` | `SF` |
| Context menu | same Menu popup (`data-cds=Menu`); `contextmenu` trigger | |
| Disclosure panel | height transition `duration-base ease-out` | `SF` |
| z-index layering | portal layers via `--cds-layer-base` | |

Cmd+K palette, settings modal: not analysed in this file.

## 7. Scrollbar, selection, focus

- Scrollbar: default `scrollbar-width: thin; scrollbar-color: var(--cds-alpha-4) transparent` (thumb 35% ink, transparent track; i.e. overlay thin bar that is light grey in dark mode) (`CSS` `scrollbar-color:var(--cds-alpha-4,...) transparent`). Webkit variants: width 6px (`w-1.5`), height 8px, thumb `--cds-solid-muted @80%`, thumb hover `--cds-solid-muted` / `--cds-alpha-4`. Hidden scrollbars via `.u-hidden-scrollbar`. On macOS Electron the system overlay scrollbars appear (fade).
- Text selection: no global `::selection` colour is defined (default OS/Chromium accent: system accent blue). Editor selection: `--cds-bg-editor-selection` = 35% (light) / 50% (dark) of accent-450 (#257de0). Ultrathink gradient keeps text fill on selection.
- Focus ring: `--cds-focus-shadow` (see section 4). `--cds-ring-focus-width: 1px`. Sidebar rows use inset 1px accent + soft glow (6px, 20% accent).
- Hit targets: `hit-row` adds `--cds-hit-gap-y: 7px` pseudo hit area.

## 8. Easing / duration tokens

| Token | Value |
|---|---|
| `--cds-dur-fast` | 60ms |
| `--cds-dur-snap` | 120ms |
| `--cds-dur-base` | 200ms |
| `--cds-dur-sheet` | 300ms |
| `--cds-dur-slow` | 450ms |
| `--cds-ease-out` | cubic-bezier(.165, .84, .44, 1) |
| `--cds-ease-snap` | cubic-bezier(.32, .72, 0, 1) |
| `--cds-ease-overshoot` | cubic-bezier(.34, 1.3, .64, 1) |
| `--cds-ease-fade` | cubic-bezier(.1, 1.18, 0, 1) |
| dframe `--df-dur-fast` / `--df-dur-slow` | 120ms / 300ms |
| dframe `--df-ease-out` / `--df-ease-out-cubic` | cubic-bezier(.32,.72,0,1) / cubic-bezier(.215,.61,.355,1) |
| tailwind `transition-colors` default | 150ms in tailwind; the activity rows set `duration-200` explicitly |
| check draw / pill pulse / plan exit | .18s / .42s `--cds-ease-out` / `--cds-dur-base` (`CSS` ~line 19694-19717) |
| linear shimmer sweep | 1.1s cubic-bezier(.45,0,.55,1) infinite |

## 9. SwiftUI mapping hints

- Replace `ClaudeTheme` warm greys with v2: dark `surface0 #0B0B0B`, `surface1 #151515` (transcript), `surface2 #1A1A1A`, `popover/composer #202020`, sidebar `#111111`; light `#F9F9F9 / #FCFCFC / #FFFFFF / #FFFFFF`. Text dark `#EFEFEF / #C2C2C2 / #878787`; light `#0B0B0B / #515151 / #878787`. Ghost hover `Color.white.opacity(0.075)` dark, `Color(#0B0B0B).opacity(0.05)` light for rows (button ghost hover light 0.10); selected `0.15` / `0.10`; borders 0.10 / 0.12 alpha of ink; user bubble 0.05 ink.
- Font: `.system` (SF). Sizes 12/13/14/15/22; leading 17/17/20/21/28.
- Row 32pt high radius 8, no hover animation, icon button 32/28 radius 8, menu item 32 high radius 8 with 10pt horizontal padding in a 6pt-padded 14pt-radius popup, 120ms scale(.98)+fade for popups, tooltip delay 0.3s.

## 10. Not verified / gaps

- Whether the Electron "Code" sidebar uses `--df-sidebar-bg` (#111111 dark) or vibrancy glass (`html[data-sidebar-vibrancy]`, `--df-sidebar-tint*`); screenshots tinted by owner's theme.
- Accent colour actually used for checkmarks, toggles, Send button (default blue in tokens; screenshots show amber; owner theme or warning role).
- Exact class strings of: activity row ("Ran N commands"), message action bar reveal, composer footer chips, "Recommended" badge, toggle switch (`--cds-switch-h` 20px, knob gray-0), kbd caps geometry.
- Exact label string of the "Show side panel" tooltip (registry has `cmd+.`).
- Pressed state of sidebar rows (none found beyond selected/hover; `.df-update-strip` uses `--df-selected` on `:active`).
- Zoom: reference captured at 1.2x; confirm with owner whether app zoom was 120% (all sizes in this doc are unzoomed CSS px).
- Extraction helper copies used: `/private/tmp/claude-501/main.css`, `ss.css` (newline-split copies of CSS bundles; scratch only).

### Lane 4 pass (2026-12-03)

- Light theme checked in the test copy (empty state, settings): all surfaces come from the dynamic `DT.C` tokens (`[data-mode=light]` v2 values, e.g. bg-100 #F9F9F9, bg-200 #F3F3F3); no mismatch found.
- Raw colours replaced by tokens: edit-diff colours (`cdsBgGit*`/`cdsTextGit*`), user bubble dark literal, permission "Deny" (`cdsTextDanger`/`cdsBgDanger`), unread dots (`cdsTextWarning`).
- Badge: Claude.app `neutral` badge is `bg-neutral text-secondary` (shared-frame sS map); `BadgePill` uses the ghost fill + secondary text, same intent. Exact xs/sm paddings not extracted.
- Still raw (left): SyntaxHighlighter palette, MainWindowView mascot and dictation overlay, EnvironmentPanel swatches, sidebar avatar gradient.

### Lane 4, second pass (2026-12-03)

- Link (`a,:where(.prose-link)` in ion CSS): colour `--cds-text-link-color` (default `--cds-text-accent`), underline offset 3px, thickness auto, line colour color-mix(currentColor 40%, link 41.67%) = link at 65% alpha, 60 ms colour transition. Applied in `MarkdownProse.swift` (colour; the offset has no NSAttributedString equivalent).
- Focus ring: `shadow-focus` = inset 1px page-bg, 2px `fill-accent` ring, 6px halo at 60%, keyboard focus only (`--cds-focus-shadow`; danger variant uses `fill-danger`). `claudeFocusRing` in `Interaction.swift`, on icon/row/chip/ghost/cds buttons and the switch.
- Buttons (shared-frame variant maps): primary `bg-fill-primary` / hover `fill-primary-hover` / `text-on-primary` / weight 500; secondary `bg-fill-secondary` / hover ghost layer / `text-primary` / weight 435; ghost transparent / `fill-button-ghost-hover`; danger `bg-danger` / `text-danger` / 500; disabled `fill-disabled` + `text-button-disabled`; height `--cds-h-control`, radius `--cds-radius`. One `ClaudeButtonStyle` replaces `MCPButtonStyle` and the hand-built `DialogButton` (which used surface-1 as on-primary ink).
- Switch: `[data-cds=Switch]` width `switch-h * 1.8`, height `switch-h`, track `switch-track` (hover `-hover`), checked `fill-accent`, knob `switch-knob`. `ClaudeToggleStyle` replaces the native NSSwitch with per-view tints (brand clay, owner-theme amber).
- Code theme: shiki `pierre-dark` / `pierre-light` (ion `c15c77ef9`, `cb4f243f3`), not the old hljs atom-one-dark. `PierreCode` in `SyntaxHighlighter.swift`.
- Avatar: `[data-cds=Avatar]` is a solid categorical fill with `text-gray-0/90`, no gradient; context-bar swatches are `--cds-chart-categorical-1..4`.
- Not extracted: avatar hue tokens (`*-450` variants) and the exact hash Claude.app uses to pick the hue; the avatar uses chart-categorical colours by a stable name hash.
