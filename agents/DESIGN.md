---
name: desktop-ui
description: Design, implement, and review desktop application interfaces, including WebView-based interfaces. Prevent generic AI-generated aesthetics while preserving a distinct product identity.
---

# Desktop UI

Treat the interface as desktop software, not a website. The rendering technology should not dictate the visual language.

## Design principles

- Establish a distinct visual identity appropriate to the application.
- Prioritize composition, proportion, alignment, and hierarchy over decoration.
- Give each view a clear primary purpose.
- Display only information relevant to the current task.
- Use progressive disclosure for secondary information and advanced functionality.
- Allow whitespace without feeling compelled to fill it.
- Prefer a small, consistent typography scale.
- Use spacing and separators before introducing containers.
- Make common actions immediately accessible.
- Favor established desktop interaction patterns where appropriate.

## Anti-patterns

Avoid the following unless there is a deliberate, defensible design reason:

- Oversized headings paired with small, muted subtitles.
- Eyebrow labels, section captions, and redundant descriptions.
- Marketing-style heroes and promotional copy.
- Cards for every piece of information.
- Nested cards and excessive bordered containers.
- Excessive badges, pills, and chips.
- Icons enclosed in decorative colored boxes.
- Dashboards composed of arbitrary statistics and widgets.
- Gratuitous gradients, shadows, glass effects, and rounded corners.
- Excessive font sizes, weights, and colors within a single view.
- Repeating information across adjacent components.
- Excessively spacious controls that reduce usable workspace.
- Dense collections of equally prominent information.
- Generic empty states with oversized icons and instructional paragraphs.

Removing an element is often a better solution than restyling it.

## Desktop conventions

- Settings should resemble preference panes rather than landing pages.
- Libraries should prioritize their content, not surrounding interface chrome.
- Use toolbars, sidebars, menus, tabs, and inspectors purposefully.
- Support keyboard navigation, context menus, selection states, and shortcuts where appropriate.
- Consider window resizing, scrolling, focus, and minimum usable dimensions.
- Make the interface feel appropriate to its host operating system without requiring imitation of native controls.

## Design references

Study these applications for specific qualities, not as templates to reproduce:

- **OpenEmu:** content-first organization and library presentation.
- **Dolphin:** functional configuration interfaces.
- **Steam:** browsing and organizing large game collections.
- **Apple Music:** visual hierarchy and artwork-driven browsing.
- **Things 3:** restraint, typography, and purposeful whitespace.
- **Transmit:** compact, functional desktop tooling.
- **Panic Nova:** distinct personality within a professional desktop application.
- **Figma:** progressive disclosure and contextual controls.

Consult Apple Human Interface Guidelines and GNOME Human Interface Guidelines for established desktop interaction patterns.

Borrow principles, not appearances. Do not reproduce another application's layout, palette, branding, or visual identity. The result should feel purpose-built for its own product.

## Visual review

Inspect the rendered interface at realistic window sizes whenever possible.

Before completing UI work, evaluate:

- Is the primary purpose immediately apparent?
- Can any text, decoration, or container be removed?
- Are too many elements competing for attention?
- Does the interface feel like desktop software or a generic SaaS template?
- Is the information density appropriate to the task?
- Does the application have a recognizable identity of its own?
- Are visual choices intentional rather than framework or model defaults?

Correct structural problems before polishing colors, borders, or animations.

Do not introduce unrelated redesigns when making targeted changes.

## Sunset artwork

The Pages demo in `site/sunset.gba` supplies the visual reference. Keep the library’s pixel lettering and ridgeline decorative. Use system fonts for game titles and controls. The wordmark yields space to search and navigation at narrow widths.

Linux installs `src/desktop/branding/sunset.svg` directly. After changing that file, run `sh src/desktop/branding/build-icon.sh` on macOS with `rsvg-convert` and `iconutil` available. Commit the regenerated `Zaza.icns` with the SVG. Normal builds use the checked-in files.

## Documentation screenshots

Capture actual Zaza desktop windows using the computer-use screenshot tool. Choose representative content, let artwork and animations settle, and save publication candidates in `site/screenshots/`.

Trim OS-specific window chrome, including the macOS title bar, traffic lights, and screen-sharing indicator, so screenshots of shared UI apply to macOS and Linux. Keep the entire application content visible. For example, a 1080×752 macOS capture with a 33-pixel title bar can be trimmed with ImageMagick:

```sh
magick capture.jpg -crop 1080x719+0+33 +repage screenshot.png
```

Inspect each capture to determine the actual content bounds before cropping, especially at different display scales. Review the resulting image for clipped controls, transient overlays, and personal filesystem paths before publishing.
