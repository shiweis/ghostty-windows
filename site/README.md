# Project site

The static site for GhostWin, served at <https://ghostwin.dev>. It is plain
HTML and one stylesheet: no client-side JavaScript, no web fonts, nothing
loaded from another origin. Binaries stay on GitHub Releases; the site only
links to them.

## Layout

| Path               | Contents                                                                            |
| ------------------ | ----------------------------------------------------------------------------------- |
| `site.config.json` | Product name, host, repository, executable and download names. Pages use no others. |
| `content/*.md`     | One page each. Front matter sets the path, title, description and navigation label. |
| `assets/`          | The stylesheet and the small icon, copied to `/assets/`.                            |
| `public/`          | Files copied to the site root as they are, such as `_headers`.                      |
| `build.mjs`        | Renders the pages into `dist/` and writes `sitemap.xml` and `robots.txt`.           |
| `check.mjs`        | Checks `dist/`.                                                                     |
| `wrangler.jsonc`   | The Cloudflare Worker that serves `dist/` as static assets.                         |

## Build and check

Needs Node 20 or later.

```bash
cd site
npm ci
npm run build
npm run check
```

`npm run check` fails on a duplicate or overlong title, a description outside
70 to 160 characters, a wrong canonical URL, a broken internal link or
anchor, structured data that does not parse, a page without the
unofficial-port notice, a script or inline style, and a sitemap that does not
match the pages.

To look at the result as Cloudflare serves it, with the response headers,
the 404 page and the trailing-slash redirects:

```bash
npx wrangler dev
```

## Writing pages

- `{{name}}`, `{{exe}}`, `{{repo_url}}` and the other tokens come from
  `site.config.json` and `CHANGELOG.md`; `build.mjs` lists them and rejects
  an unknown one. Do not write the product name, the executable name, a
  download file name or a repository URL into a page.
- `[[Ctrl+Shift+N]]` renders as keys.
- A heading takes its anchor from its text, or from a trailing `{#anchor}`.
- `toc: true` lists the page's level-two headings at the top.
  `schema: faq` turns the level-two headings that end in a question mark
  into `FAQPage` structured data.
- The changelog page is `CHANGELOG.md` rendered below `content/changelog.md`.
  The landing page takes the latest version and its date from the first
  `## win-vX.Y.Z — DATE` heading.

The product is called GhostWin. "Ghostty" may describe it ("an unofficial
Windows port of Ghostty", "looking for Ghostty for Windows?") and must not
name it: no page title or main heading is "Ghostty for Windows", and the
site uses GhostWin's own icon, never the Ghostty icon. The icon files come
from `dist/windows/icon/`; change the drawings there and run `build-icon.mjs`,
which also writes `assets/favicon.svg`. `check.mjs` enforces the part of this
that it can. The notice at the top of every page comes from `build.mjs`.

Take facts from `README.md`, `DEVELOPMENT.md`, `CHANGELOG.md` and the
application. The shortcut tables are the output of
`ghostwin +list-keybinds --default`, and the configuration examples pass
`ghostwin +validate-config`; repeat both when the defaults change. An action's
name does not always say what it does on Windows: `close_tab:this` closes
the focused pane, and the tab only with its last pane. Read the Win32 runtime
before describing an action.

The comparison page, `content/ghostty-windows-ports.md`, describes other
people's projects and gives the date its facts were checked. Take each fact
from the project's own documentation or releases, say where another port is
ahead, and change the date only after checking every row again.

## Deployment

`.github/workflows/site.yml` builds and checks the site on every pull request
and push that touches `site/`, `CHANGELOG.md` or the screenshot. It deploys
only when the repository variable `SITE_DEPLOY` is `true`:

- a push to `main` runs `wrangler deploy`, which publishes the Worker
  `ghostwin-site` on the host named in `wrangler.jsonc`;
- publishing a stable release deploys `main` again, so that the pages name
  that release;
- a pull request from this repository gets a Preview on a `workers.dev`
  address, written to the run's summary and deleted when the pull request
  closes. Cloudflare serves those addresses with `X-Robots-Tag: noindex`.
  Previews are an open beta of Wrangler.

### First deployment

1. Publish a release under the GhostWin name first. The download page names
   `ghostwin-x64-<version>.zip`, which no release has before that.
2. In the Cloudflare dashboard, under Manage account, Account API tokens,
   create a token with two policies: Workers Scripts Edit on the account, and
   Workers Routes Edit on the `ghostwin.dev` domain only.
3. Store it and the account ID as repository secrets:

   ```bash
   gh secret set CLOUDFLARE_API_TOKEN
   gh secret set CLOUDFLARE_ACCOUNT_ID
   ```

4. Turn deployment on and deploy:

   ```bash
   gh variable set SITE_DEPLOY --body true
   gh workflow run site.yml --ref main
   ```

   The first deploy attaches `ghostwin.dev` to the Worker and creates its DNS
   record. The zone must not already have a record for that name.

5. Redirect `www.ghostwin.dev` to `https://ghostwin.dev` with a proxied DNS
   record for `www` and a redirect rule in the zone, and turn on **Always Use
   HTTPS** under SSL/TLS, Edge Certificates, so `http://` addresses redirect.
6. Set the repository's homepage to `https://ghostwin.dev`.
7. Add `ghostwin.dev` as a domain property in Google Search Console and Bing
   Webmaster Tools, verify it with the DNS record they give, and submit
   `https://ghostwin.dev/sitemap.xml`.

To move the site to another host name, change `origin` in `site.config.json`
and the route in `wrangler.jsonc` together; `npm run check` fails when they
differ.
