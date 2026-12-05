# LCP website

The public site at [lcp.betanine.dev](https://lcp.betanine.dev/) has three pages: the landing page (`index.html`), the user guide for LCP Desktop (`guide/index.html`) and the privacy notice for the LCP Sync server on that host (`privacy/index.html`). All three use `site.css`; the guide adds `guide.css` for its two-column layout, steps, callouts, keys and tables, and needs no JavaScript. The landing page's hero is a product demo: a simplified LCP Desktop window built in HTML (`demo.css`) that `demo.js` plays through five steps, with step buttons and a pause control. Without JavaScript, or with reduced motion, the demo shows each step's finished state. The site has no web fonts, no build step and no third-party requests, and the demo uses a fictional class. Keep its labels in line with the app's.

The guide describes the newest test build and marks features that aren't in the stable download with a “Test builds” badge. When a release changes a label, menu path or shortcut, update the guide and its date, and remove a badge once its feature reaches the stable channel.

The guide's screenshots in `assets/guide/` are lossless WebP files cropped from LCP Desktop's synthetic preview mode (a temporary `--demo` profile with fictional classes, rendered with `--render-preview`). Never use a real library for them. When a release changes a pictured screen, render it again, keep the crop and raise the images' `?v=` value.

The host's Content Security Policy allows only same-origin styles, images and scripts. Keep styles in `site.css`, `demo.css` and `guide.css` and scripts in `demo.js`: inline `style` attributes, `<style>` elements and inline scripts are blocked.

## Deploy

Serve this directory as the site root, excluding this README. Deploy each version to a new release directory on the host and switch the live link to it, so the previous release stays available for a rollback. When a stylesheet or script changes, raise the `?v=` value wherever the pages link it. The host sends no cache headers, so a returning browser could otherwise combine new HTML with a cached stylesheet.

The host's `/download` route redirects to the versioned Apple Silicon DMG under `/downloads/`. Take the DMG from the corresponding GitHub release and verify it against the published SHA256SUMS before serving it. Update the version, release links, download size and download target together.

The privacy notice describes the server's current behavior, retention and snapshot schedule. Update it, and its date, when any of these change.

Keep deployment manifests and checksum receipts outside the public release directory. If a manifest is copied into a release temporarily for remote verification, remove it before switching the live link. The public site should contain only the files required to render the pages and serve the documented download route.
