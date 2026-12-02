# LCP website

The public site at [lcp.betanine.dev](https://lcp.betanine.dev/) has two pages: the landing page (`index.html`) and the privacy notice for the LCP Sync server on that host (`privacy/index.html`). Both use `site.css`. The site is plain HTML and CSS with no scripts, no web fonts and no build step. Text is set in the visitor's system typefaces, and the screenshots come from the desktop app's fictional demo library.

The host's Content Security Policy allows only same-origin styles, images and scripts. Keep every style in `site.css`: inline `style` attributes and `<style>` elements are blocked.

## Deploy

Serve this directory as the site root, excluding this README. Deploy each version to a new release directory on the host and switch the live link to it, so the previous release stays available for a rollback. When `site.css` changes, raise the `?v=` value in both pages' stylesheet links. The host sends no cache headers, so a returning browser could otherwise combine new HTML with a cached stylesheet.

The host's `/download` route redirects to the versioned Apple Silicon DMG under `/downloads/`. Take the DMG from the corresponding GitHub release and verify it against the published SHA256SUMS before serving it. Update the version, release links, download size and download target together.

The privacy notice describes the server's current behavior, retention and snapshot schedule. Update it, and its date, when any of these change.

Keep deployment manifests and checksum receipts outside the public release directory. If a manifest is copied into a release temporarily for remote verification, remove it before switching the live link. The public site should contain only the files required to render the pages and serve the documented download route.
