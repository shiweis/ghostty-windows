// Builds the project site into dist/.
//
// Pages are the Markdown files in content/. Every name that could change
// (product, host, repository, executable, download files) comes from
// site.config.json and reaches the pages as {{tokens}}. The changelog page is
// rendered from the repository's CHANGELOG.md, which also supplies the latest
// version for the landing page.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import MarkdownIt from "markdown-it";

const root = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(root, "..");
const out = path.join(root, "dist");
const config = JSON.parse(
  fs.readFileSync(path.join(root, "site.config.json"), "utf8"),
);

const github = (repository) => `https://github.com/${repository}`;
const repoUrl = github(config.repository);

const escapeHtml = (text) =>
  String(text)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

function slugify(text) {
  return text
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

// ---------------------------------------------------------------- changelog

function readChangelog() {
  const file = path.resolve(root, config.changelog);
  const text = fs.readFileSync(file, "utf8");
  const releases = [
    ...text.matchAll(/^## win-v(\d+\.\d+\.\d+) — (\d{4}-\d{2}-\d{2})$/gm),
  ].map((match) => ({ version: match[1], date: match[2] }));
  if (releases.length === 0) {
    throw new Error(
      `${config.changelog} has no "## win-vX.Y.Z — DATE" heading`,
    );
  }
  return { file, text, releases };
}

// Outside code, turn "#53" into a link to that issue or pull request.
function linkIssues(line) {
  return line
    .split("`")
    .map((part, index) =>
      index % 2 === 1
        ? part
        : part.replace(
            /(^|[\s(,])#(\d+)\b/g,
            (_, before, number) =>
              `${before}[#${number}](${repoUrl}/issues/${number})`,
          ),
    )
    .join("`");
}

// The changelog's own title and introduction are replaced by the page's, and
// each release heading gets a short, stable anchor.
function changelogMarkdown(text) {
  const lines = text.split("\n");
  const first = lines.findIndex((line) => line.startsWith("## "));
  let fenced = false;
  return lines
    .slice(first)
    .map((line) => {
      if (line.trimStart().startsWith("```")) fenced = !fenced;
      if (fenced) return line;
      const release = line.match(/^## win-v(\S+) — (\S+)$/);
      if (release) return `## ${release[1]} — ${release[2]} {#v${release[1]}}`;
      if (line === "## Unreleased") return "## Unreleased {#unreleased}";
      return linkIssues(line);
    })
    .join("\n");
}

// ----------------------------------------------------------------- markdown

function createMarkdown({ html, repositoryLinks }) {
  const md = new MarkdownIt({ html, linkify: false, typographer: false });

  // Give every heading an id, from a trailing {#id} or from its text.
  md.core.ruler.push("heading_ids", (state) => {
    const used = (state.env.ids ??= new Set());
    const headings = (state.env.headings ??= []);
    state.tokens.forEach((token, index) => {
      if (token.type !== "heading_open") return;
      const children = state.tokens[index + 1].children;
      let id;
      const last = children.at(-1);
      const explicit =
        last?.type === "text" && last.content.match(/\s*\{#([\w.-]+)\}$/);
      if (explicit) {
        id = explicit[1];
        last.content = last.content.slice(0, explicit.index);
      }
      const text = children
        .filter((child) => ["text", "code_inline"].includes(child.type))
        .map((child) => child.content)
        .join("")
        .trim();
      id ??= slugify(text);
      const base = id;
      for (let n = 2; used.has(id); n++) id = `${base}-${n}`;
      used.add(id);
      token.attrSet("id", id);
      headings.push({ level: Number(token.tag.slice(1)), id, text, index });
    });
  });

  // Wide tables scroll inside their own box on narrow screens.
  md.renderer.rules.table_open = () => '<div class="table-wrap"><table>\n';
  md.renderer.rules.table_close = () => "</table></div>\n";

  if (repositoryLinks) {
    // A relative link in a repository document points at a repository file.
    const fallback =
      md.renderer.rules.link_open ??
      ((tokens, index, options, env, self) =>
        self.renderToken(tokens, index, options));
    md.renderer.rules.link_open = (tokens, index, options, env, self) => {
      const href = tokens[index].attrGet("href");
      if (href && !/^(?:[a-z]+:|#|\/)/i.test(href)) {
        tokens[index].attrSet(
          "href",
          `${repoUrl}/blob/${config.branch}/${href}`,
        );
      }
      return fallback(tokens, index, options, env, self);
    };
  }
  return md;
}

const pageMarkdown = createMarkdown({ html: true, repositoryLinks: false });
const repositoryMarkdown = createMarkdown({
  html: false,
  repositoryLinks: true,
});

// [[Ctrl+Shift+N]] becomes one <kbd> per key, kept on one line. Code is left
// alone.
function expandKeys(markdown) {
  let fenced = false;
  return markdown
    .split("\n")
    .map((line) => {
      if (line.trimStart().startsWith("```")) fenced = !fenced;
      if (fenced) return line;
      return line
        .split("`")
        .map((part, index) =>
          index % 2 === 1
            ? part
            : part.replace(/\[\[(.+?)\]\](?!\])/g, (_, keys) => {
                const combination = keys
                  .split(/\+(?=.)/)
                  .map((key) => `<kbd>${escapeHtml(key)}</kbd>`)
                  .join("+");
                return `<span class="keys">${combination}</span>`;
              }),
        )
        .join("`");
    })
    .join("\n");
}

function expandTokens(text, tokens, file) {
  return text.replace(/\{\{(\w+)\}\}/g, (_, name) => {
    if (!(name in tokens))
      throw new Error(`${file}: unknown token {{${name}}}`);
    return tokens[name];
  });
}

function parseFrontMatter(source, file) {
  const match = source.match(/^---\n([\s\S]*?)\n---\n/);
  if (!match) throw new Error(`${file}: missing front matter`);
  const meta = {};
  for (const line of match[1].split("\n")) {
    if (!line.trim()) continue;
    const pair = line.match(/^(\w+):\s*(.*)$/);
    if (!pair) throw new Error(`${file}: bad front matter line "${line}"`);
    meta[pair[1]] = pair[2].replace(/^"(.*)"$/, "$1");
  }
  return { meta, body: source.slice(match[0].length) };
}

function stripTags(html) {
  return html
    .replace(/<[^>]+>/g, "")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&amp;/g, "&")
    .replace(/\s+/g, " ")
    .trim();
}

// Questions are the level-two headings that end in a question mark; an
// answer runs to the next level-two heading.
function faqEntries(md, tokens, env) {
  const sections = env.headings.filter((heading) => heading.level === 2);
  return sections
    .map((heading, position) => {
      const end = sections[position + 1]?.index ?? tokens.length;
      const answer = md.renderer.render(
        tokens.slice(heading.index + 3, end),
        md.options,
        env,
      );
      return { question: heading.text, answer: stripTags(answer) };
    })
    .filter((entry) => entry.question.endsWith("?"));
}

function tableOfContents(headings) {
  const items = headings
    .filter((heading) => heading.level === 2)
    .map(
      (heading) =>
        `<li><a href="#${heading.id}">${escapeHtml(heading.text)}</a></li>`,
    )
    .join("");
  return `<nav class="toc" aria-label="On this page"><ul>${items}</ul></nav>\n`;
}

// ------------------------------------------------------------------- layout

function jsonLd(data) {
  const json = JSON.stringify(data).replace(/</g, "\\u003c");
  return `<script type="application/ld+json">${json}</script>`;
}

function layout(page, pages, site) {
  const url = config.origin + page.path;
  const indexed = page.meta.index !== "false";
  const tabs = config.nav
    .map((target) => {
      const label = pages.find((other) => other.path === target).meta.nav;
      const current = target === page.path ? ' aria-current="page"' : "";
      return `<li><a href="${target}"${current}>${escapeHtml(label)}</a></li>`;
    })
    .join("\n          ");
  const head = [
    `<meta charset="utf-8">`,
    `<meta name="viewport" content="width=device-width, initial-scale=1">`,
    `<title>${escapeHtml(page.meta.title)}</title>`,
    `<meta name="description" content="${escapeHtml(page.meta.description)}">`,
    indexed
      ? `<link rel="canonical" href="${url}">`
      : `<meta name="robots" content="noindex">`,
    `<meta name="color-scheme" content="dark light">`,
    `<meta name="theme-color" content="#101218">`,
    `<link rel="icon" href="/favicon.ico" sizes="32x32">`,
    `<link rel="icon" href="/assets/favicon.svg" type="image/svg+xml">`,
    `<link rel="apple-touch-icon" href="/assets/icon.png">`,
    `<link rel="stylesheet" href="/assets/site.css">`,
    `<meta property="og:type" content="website">`,
    `<meta property="og:site_name" content="${escapeHtml(config.name)}">`,
    `<meta property="og:title" content="${escapeHtml(page.meta.title)}">`,
    `<meta property="og:description" content="${escapeHtml(page.meta.description)}">`,
    `<meta property="og:url" content="${url}">`,
    `<meta property="og:image" content="${site.screenshot.url}">`,
    `<meta property="og:image:width" content="${site.screenshot.width}">`,
    `<meta property="og:image:height" content="${site.screenshot.height}">`,
    `<meta property="og:image:alt" content="${escapeHtml(config.screenshot.alt)}">`,
    `<meta name="twitter:card" content="summary_large_image">`,
    ...page.schemas.map(jsonLd),
  ].join("\n    ");

  return `<!doctype html>
<html lang="${config.language}">
  <head>
    ${head}
  </head>
  <body class="${page.meta.layout ?? "page"}">
    <a class="skip" href="#content">Skip to content</a>
    <header class="top">
      <div class="top-inner">
        <a class="brand" href="/"${page.path === "/" ? ' aria-current="page"' : ""}><img class="icon" src="/assets/favicon.svg" width="20" height="20" alt="">${escapeHtml(config.name)}</a>
        <nav aria-label="Site">
          <ul class="tabs">
          ${tabs}
          </ul>
        </nav>
      </div>
    </header>
    <p class="notice">
      ${escapeHtml(config.name)} is an unofficial, community-maintained Windows port of
      <a href="${site.upstreamUrl}">Ghostty</a>. It is not affiliated with or
      endorsed by the Ghostty project.
    </p>
    <main id="content">
${page.html}
    </main>
    <footer class="status">
      <div class="status-inner">
        <p>
          <a href="${repoUrl}">Source on GitHub</a>
          <a href="${repoUrl}/releases">Releases</a>
          <a href="${repoUrl}/issues">Report an issue</a>
          <a href="${repoUrl}/blob/${config.branch}/LICENSE">MIT license</a>
          <a href="/code-signing/">Code signing policy</a>
          <a href="/privacy/">Privacy</a>
        </p>
        <p>
          The terminal core and its configuration are upstream Ghostty's:
          <a href="${config.upstreamDocs}">ghostty.org/docs</a> documents them.
          The Ghostty name and logo belong to the Ghostty project.
        </p>
      </div>
    </footer>
  </body>
</html>
`;
}

// -------------------------------------------------------------------- build

// Width and height of a PNG, from its header.
function pngSize(file) {
  const header = fs.readFileSync(file).subarray(0, 24);
  if (header.toString("latin1", 1, 4) !== "PNG") {
    throw new Error(`${file} is not a PNG`);
  }
  return { width: header.readUInt32BE(16), height: header.readUInt32BE(20) };
}

// The day a file last changed in git; undefined outside a full checkout.
function lastChanged(...files) {
  try {
    const date = execFileSync(
      "git",
      ["log", "-1", "--format=%cs", "--", ...files],
      { cwd: repoRoot, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] },
    ).trim();
    return /^\d{4}-\d{2}-\d{2}$/.test(date) ? date : undefined;
  } catch {
    return undefined;
  }
}

function build() {
  const changelog = readChangelog();
  const latest = changelog.releases[0];
  const screenshotSource = path.resolve(root, config.screenshot.source);
  const site = {
    upstreamUrl: github(config.upstreamRepository),
    screenshot: {
      url: `${config.origin}/assets/screenshot.png`,
      ...pngSize(screenshotSource),
    },
  };

  const tokens = {
    name: config.name,
    origin: config.origin,
    exe: config.exe,
    cli: config.cli,
    asset: config.asset,
    setup_asset: config.setupAsset,
    tip_asset: config.tipAsset,
    tip_setup_asset: config.tipSetupAsset,
    first_setup_after: config.firstSetupAfter,
    former_name: config.formerName,
    former_exe: config.formerExe,
    former_asset: config.formerAsset,
    last_former_version: config.lastFormerVersion,
    config_path: config.configPath,
    repository: config.repository,
    repo_url: repoUrl,
    releases_url: `${repoUrl}/releases`,
    latest_url: `${repoUrl}/releases/latest`,
    tip_url: `${repoUrl}/releases/tag/tip`,
    issues_url: `${repoUrl}/issues`,
    source_url: `${repoUrl}/blob/${config.branch}`,
    upstream_url: site.upstreamUrl,
    upstream_site: config.upstreamSite,
    upstream_docs: config.upstreamDocs,
    latest_version: latest.version,
    latest_date: latest.date,
    screenshot_width: site.screenshot.width,
    screenshot_height: site.screenshot.height,
    screenshot_alt: escapeHtml(config.screenshot.alt),
  };

  const contentDir = path.join(root, "content");
  const pages = fs
    .readdirSync(contentDir)
    .filter((name) => name.endsWith(".md"))
    .sort()
    .map((name) => {
      const file = path.join("content", name);
      const source = fs.readFileSync(path.join(root, file), "utf8");
      const { meta, body } = parseFrontMatter(source, file);
      for (const key of ["path", "title", "description"]) {
        if (!meta[key]) throw new Error(`${file}: front matter lacks ${key}`);
      }
      const env = {};
      const markdown = expandKeys(expandTokens(body, tokens, file));
      const parsed = pageMarkdown.parse(markdown, env);
      let html = pageMarkdown.renderer.render(
        parsed,
        pageMarkdown.options,
        env,
      );
      const sources = [path.join("site", file)];
      const schemas = [];

      if (meta.append === "changelog") {
        html += repositoryMarkdown.render(
          changelogMarkdown(changelog.text),
          env,
        );
        sources.push(path.relative(repoRoot, changelog.file));
      }
      if (meta.toc === "true") {
        const at = html.indexOf("<h2");
        html =
          html.slice(0, at) + tableOfContents(env.headings) + html.slice(at);
      }
      if (meta.schema === "faq") {
        schemas.push({
          "@context": "https://schema.org",
          "@type": "FAQPage",
          mainEntity: faqEntries(pageMarkdown, parsed, env).map((entry) => ({
            "@type": "Question",
            name: entry.question,
            acceptedAnswer: { "@type": "Answer", text: entry.answer },
          })),
        });
      }
      if (meta.schema === "software") {
        schemas.push({
          "@context": "https://schema.org",
          "@type": "SoftwareApplication",
          name: config.name,
          description: meta.description,
          url: `${config.origin}/`,
          image: `${config.origin}/assets/icon.png`,
          screenshot: site.screenshot.url,
          applicationCategory: "DeveloperApplication",
          applicationSubCategory: "Terminal emulator",
          operatingSystem: "Windows 10, Windows 11",
          processorRequirements: "x64",
          softwareVersion: latest.version,
          datePublished: latest.date,
          downloadUrl: tokens.latest_url,
          installUrl: `${config.origin}/download/`,
          releaseNotes: `${config.origin}/changelog/`,
          license: `${repoUrl}/blob/${config.branch}/LICENSE`,
          isAccessibleForFree: true,
          offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
          sameAs: repoUrl,
          isBasedOn: {
            "@type": "SoftwareSourceCode",
            name: "Ghostty",
            codeRepository: site.upstreamUrl,
          },
        });
      }
      return { file, path: meta.path, meta, html, schemas, sources };
    });

  for (const target of config.nav) {
    const page = pages.find((other) => other.path === target);
    if (!page?.meta.nav)
      throw new Error(`nav entry ${target} has no page with a nav label`);
  }

  fs.rmSync(out, { recursive: true, force: true });
  fs.mkdirSync(path.join(out, "assets"), { recursive: true });
  for (const page of pages) {
    // "/download/" is written to download/index.html, "/404.html" as it is.
    const target = page.path.endsWith("/")
      ? path.join(out, page.path, "index.html")
      : path.join(out, page.path);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(target, layout(page, pages, site));
  }

  for (const directory of ["assets", "public"]) {
    const destination = directory === "assets" ? path.join(out, "assets") : out;
    fs.cpSync(path.join(root, directory), destination, { recursive: true });
  }
  fs.copyFileSync(screenshotSource, path.join(out, "assets", "screenshot.png"));
  // The application's own icon files. assets/favicon.svg is its small drawing.
  for (const [type, target] of [
    ["svg", "assets/icon.svg"],
    ["png", "assets/icon.png"],
    ["ico", "favicon.ico"],
  ]) {
    fs.copyFileSync(
      path.resolve(root, config.icon[type]),
      path.join(out, target),
    );
  }

  const indexed = pages.filter((page) => page.meta.index !== "false");
  const entries = indexed
    .map((page) => {
      const date = lastChanged(...page.sources);
      const lastmod = date ? `<lastmod>${date}</lastmod>` : "";
      return `  <url><loc>${config.origin}${page.path}</loc>${lastmod}</url>`;
    })
    .join("\n");
  fs.writeFileSync(
    path.join(out, "sitemap.xml"),
    `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${entries}\n</urlset>\n`,
  );
  fs.writeFileSync(
    path.join(out, "robots.txt"),
    `User-agent: *\nAllow: /\n\nSitemap: ${config.origin}/sitemap.xml\n`,
  );

  console.log(
    `Built ${pages.length} pages for ${config.origin} (latest release ${latest.version}, ${latest.date}).`,
  );
}

build();
