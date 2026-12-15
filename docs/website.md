# Kelpie — Website

The website is the static `site/` folder. There is no build step: the files in
the repository are the files that get served.

It is published in two places from the same folder:

| Address | Host | How it is published |
| --- | --- | --- |
| <https://kelpie.rocks> | nginx container on the UnlikeOtherAI web host | `scripts/deploy-website.sh`, run by hand |
| <https://unlikeotherai.github.io/kelpie> | GitHub Pages | `.github/workflows/pages.yml`, on every push to `main` that touches `site/` |

The GitHub Pages copy is the apps' default home page and help link, and it also
carries the Linux `apt` and `dnf` repositories that CI builds into
`site/packages`. `kelpie.rocks` is the address to share; every page names it as
its canonical URL.

Because the Pages copy lives under `/kelpie/`, every link between site files is
relative. Do not start a path with `/`.

## Layout

```text
site/index.html          Landing page
site/privacy/index.html  Privacy policy, linked from the store listings
site/llms.txt            Short description and links for language models
site/css/                One stylesheet per part of the page
site/js/links.js         App Store and Google Play listing URLs
site/js/site.js          Navigation, copy buttons, store and download links
site/js/wall.js          The hero's animated device wall
site/assets/             Fonts, brand marks, icons and screenshots
```

The design follows the Nessie site: navy bars with a water edge, white
sections, Geist headings and pill buttons. Kelpie's accent is the pink of the K
in the Orbit icon. Colours are defined once, at the top of `site/css/base.css`.

## Store links

`site/js/links.js` holds the App Store and Google Play listing URLs. While a
value is empty, every store button on the site reads "Coming soon" and is not a
link. Paste the listing URL there when a listing goes live; nothing else needs
to change.

## Download links

Download buttons link to the GitHub releases page. Each one names the file it
wants in a `data-asset` pattern, and `site/js/site.js` points it at the newest
published release asset that matches. A new release needs no website change.

The Android card offers the signed APK as a direct download for Android 9
or later. The HTML links to a published APK so the button works when the
GitHub API is unavailable. The Google Play button follows the store
configuration in `site/js/links.js`.

The Linux card offers an x86-64 Debian package for Debian 13 and Ubuntu
24.04 or 26.04, plus a portable archive that also runs on Fedora 45 with
`openssl3-libs` installed. The 0.2.26 checks used Ubuntu 24.04 on X11 and
Debian 13, Ubuntu 26.04 and Fedora 45 in WSL2 guests with virtual X11.
Both downloads have direct release links in the HTML so they work if the
GitHub API is unavailable. The card also links to the package repositories
and earlier AppImage and RPM builds.

## Website analytics

Only the production origin `https://kelpie.rocks` loads the analytics module.
The GA4 web stream is configured in `site/js/analytics.js`. The Google tag
loads after a visitor allows analytics. The footer's **Analytics settings**
control lets visitors change a saved choice on either page.

Run the browser checks with `node --test tests/website/analytics.test.mjs`
after installing workspace dependencies and the Playwright Chromium browser.
Set `KELPIE_TEST_ENGINE=webkit` to use Playwright WebKit or
`KELPIE_TEST_EXECUTABLE` to select an installed browser executable.

To verify a deploy, open the site in a fresh browser profile and confirm there
are no Google Analytics requests before a choice or after declining. Allow
analytics and confirm a `page_view` appears in the property's Realtime report.

## Screenshots

`site/assets/screens/` holds captures of the real apps, resized to WebP. The
phone and tablet captures come from the store listing set (iPhone 16 Pro Max
and iPad Air simulators, Pixel 8 emulator). The device-wall photograph was
generated for the store banner and recoloured to the site's pink. When the apps
change, replace the captures with new ones of the same pixel size, check that
they show no private browsing data, and keep the `alt` text accurate.

The phones in the hero, the Mac window in "Chrome and Safari in one browser"
and the small demos in the "for agents" cards are drawn in HTML and CSS. The
tool names and arguments they show are real; keep them in step with
`packages/shared/src/extension-tools.ts`.

The Mac window shows the engine switch, which only the direct Mac download
has. The Mac App Store build is WebKit only (`TUIST_KELPIE_WEBKIT_ONLY`), so
keep that section's claim tied to the download. The real switch shows two
browser icons; the drawing uses the words "Safari" and "Chrome" instead of the
logos.

## Preview

```sh
python -m http.server 8765 --directory site
```

Open <http://127.0.0.1:8765>. Use a server rather than opening the file: the
icons are loaded from `assets/icons.svg`, which browsers refuse to read from
`file://`.

## Publish to kelpie.rocks

```sh
scripts/deploy-website.sh <ssh-target>
```

`<ssh-target>` is the SSH host or alias of the machine that serves
`kelpie.rocks`. The script uploads `site/` without `packages/`, copies the
version it replaces to `/srv/kelpie-web/previous`, and syncs the upload into
`/srv/kelpie-web/dist`. To undo the last publish:

```sh
scripts/deploy-website.sh <ssh-target> --rollback
```

After publishing, load <https://kelpie.rocks> and <https://kelpie.rocks/privacy/>
and check both.

To rehearse without touching the live site, point the script at a scratch
folder on the host that holds a `dist` directory:

```sh
KELPIE_WEB_ROOT=/tmp/kelpie-web-rehearsal scripts/deploy-website.sh <ssh-target>
```
