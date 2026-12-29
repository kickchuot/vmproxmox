// Đọc catalog/*.json và tạo trang tĩnh trong _site/. Không cần cài thêm gói nào.
//   node site/build.mjs [--catalog <thư mục>] [--out <thư mục>]
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const SITE = dirname(fileURLToPath(import.meta.url));
const ROOT = dirname(SITE);
const { values: args } = parseArgs({
  options: { catalog: { type: 'string', default: join(ROOT, 'catalog') }, out: { type: 'string', default: join(ROOT, '_site') } },
});
const OUT = resolve(args.out);

const readJson = (file) => {
  try {
    return JSON.parse(readFileSync(file, 'utf8'));
  } catch (e) {
    throw new Error(`${file}: ${e.message}`);
  }
};
const cfg = readJson(join(SITE, 'config.json'));
const t = readJson(join(SITE, 'strings', `${cfg.lang}.json`));
const fill = (text, vars) => text.replace(/\{(\w+)\}/g, (_, k) => vars[k]);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const date = (iso) => iso.split('-').reverse().join('/');

// Mọi chuỗi trong catalog có thể viết thẳng, hoặc theo ngôn ngữ: {"vi": "...", "en": "..."}
const LANGS = readdirSync(join(SITE, 'strings')).map((f) => f.replace('.json', ''));
const localize = (v) => {
  if (Array.isArray(v)) return v.map(localize);
  if (!v || typeof v !== 'object') return v;
  const keys = Object.keys(v);
  if (keys.length && keys.every((k) => LANGS.includes(k))) return localize(v[cfg.lang] ?? v[keys[0]]);
  return Object.fromEntries(keys.map((k) => [k, localize(v[k])]));
};

// ---------------------------------------------------------------- catalog
function lastCommitDate(path) {
  try {
    return execFileSync('git', ['log', '-1', '--format=%cs', '--', path], { cwd: ROOT, encoding: 'utf8' }).trim();
  } catch {
    return '';
  }
}

function load(file) {
  const slug = file.replace(/\.json$/, '');
  const s = localize(readJson(join(args.catalog, file)));
  const need = (ok, msg) => {
    if (!ok) throw new Error(`${file}: ${msg}`);
  };
  const isText = (v) => typeof v === 'string' && v.trim() !== '';
  need(/^[a-z0-9]+(-[a-z0-9]+)*$/.test(slug), 'tên file chỉ gồm chữ thường, số và dấu gạch ngang');
  for (const k of ['name', 'summary', 'script', 'added']) need(isText(s[k]), `thiếu "${k}"`);
  need(cfg.types.includes(s.type), `"type" phải là một trong: ${cfg.types.join(', ')}`);
  need(cfg.categories.includes(s.category), `"category" phải là một trong: ${cfg.categories.join(', ')}`);
  need(typeof s.tested === 'boolean', '"tested" phải là true hoặc false');
  need(/^\d{4}-\d{2}-\d{2}$/.test(s.added) && !Number.isNaN(Date.parse(s.added)), '"added" phải có dạng YYYY-MM-DD');
  // Đường dẫn đi thẳng vào lệnh shell nên chỉ nhận ký tự an toàn
  need(/^[\w-]+(\/[\w-]+)*\.sh$/.test(s.script), '"script" phải là đường dẫn .sh trong repo');
  need(existsSync(join(ROOT, s.script)), `không tìm thấy ${s.script}`);
  for (const k of ['keywords', 'description', 'warnings', 'requirements', 'steps', 'links']) {
    s[k] ??= [];
    need(Array.isArray(s[k]), `"${k}" phải là danh sách`);
    if (k !== 'links') need(s[k].every(isText), `"${k}" chỉ được chứa chuỗi`);
  }
  for (const l of s.links) need(isText(l.label) && /^https:\/\//.test(l.url), 'mỗi mục "links" cần "label" và "url" https://');
  s.specs ??= {};
  const commit = lastCommitDate(s.script);
  return {
    ...s,
    slug,
    updated: commit > s.added ? commit : s.added,
    command: `bash -c "$(curl -fsSL https://raw.githubusercontent.com/${cfg.repo}/${cfg.branch}/${s.script})"`,
  };
}

const order = (s) => cfg.categories.indexOf(s.category);
const scripts = readdirSync(args.catalog)
  .filter((f) => f.endsWith('.json'))
  .map(load)
  .sort((a, b) => order(a) - order(b) || a.name.localeCompare(b.name, cfg.lang));

// ---------------------------------------------------------------- templates
const repoUrl = `https://github.com/${cfg.repo}`;
const star = (s) => `<button class="star" type="button" data-fav="${s.slug}" data-name="${esc(s.name)}" aria-pressed="false" aria-label="${esc(fill(t.favAdd, s))}" hidden><svg viewBox="0 0 24 24" aria-hidden="true"><path d="m12 3 2.7 5.8 6.3.8-4.6 4.4 1.2 6.3L12 17.2l-5.6 3.1 1.2-6.3L3 9.6l6.300-.8z"/></svg></button>`;

function page({ title, description, root, body, cls }) {
  const client = Object.fromEntries(
    ['favAdd', 'favRemove', 'themeDark', 'themeLight', 'copied', 'copyFailed', 'count', 'emptyFilter', 'emptyFavorites'].map((k) => [k, t[k]]),
  );
  return `<!doctype html>
<html lang="${cfg.lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'">
<title>${esc(title)}</title>
<meta name="description" content="${esc(description)}">
<link rel="icon" href="${root}assets/icon.svg" type="image/svg+xml">
<link rel="stylesheet" href="${root}assets/style.css">
<script src="${root}assets/theme.js"></script>
<script src="${root}assets/app.js" defer></script>
</head>
<body class="${cls}">
<header class="top wrap">
<a class="brand" href="${root}index.html"><img src="${root}assets/icon.svg" width="32" height="32" alt="">${esc(t.siteName)}</a>
<button class="theme" id="theme" type="button" hidden></button>
</header>
${body}
<footer class="wrap">
<p>${esc(t.footer)}</p>
<a href="${repoUrl}">${esc(t.source)}</a>
</footer>
<script type="application/json" id="strings">${JSON.stringify(client).replace(/</g, '\\u003c')}</script>
</body>
</html>
`;
}

const row = (s) => `<li class="unit t-${s.type}" data-slug="${s.slug}" data-type="${s.type}" data-cat="${s.category}" data-order="${order(s)}" data-name="${esc(s.name)}" data-added="${s.added}" data-updated="${s.updated}" data-text="${esc([s.name, s.summary, ...s.keywords, t.types[s.type], t.categories[s.category]].join(' '))}">
<div class="body">
<h3><a href="scripts/${s.slug}/index.html">${esc(s.name)}</a></h3>
<p>${esc(s.summary)}</p>
</div>
<div class="tags"><span class="type">${esc(t.types[s.type])}</span>${s.tested ? '' : `<span class="untested">${esc(t.untested)}</span>`}</div>
${star(s)}
</li>`;

function indexPage() {
  const used = (key, all) => all.filter((v) => scripts.some((s) => s[key] === v));
  const n = (key, v) => scripts.filter((s) => s[key] === v).length;
  const chip = (v, label, count) =>
    `<button type="button" data-type="${v}" aria-pressed="${v === ''}">${esc(label)} <b>${count}</b></button>`;
  const units = used('category', cfg.categories)
    .map((c) => `<li class="shelf" data-cat="${c}"><h2>${esc(t.categories[c])}</h2></li>\n${scripts.filter((s) => s.category === c).map(row).join('\n')}`)
    .join('\n');
  // Ít script thì lắp thêm tấm che trống cho đầy tủ rack
  const blanks = '<li class="blank" aria-hidden="true"></li>'.repeat(Math.max(0, 4 - scripts.length));
  return page({
    title: `${t.title} | ${t.siteName}`,
    description: t.metaDescription,
    root: '',
    cls: 'home',
    body: `<a class="skip" href="#list">${esc(t.skip)}</a>
<main>
<div class="wrap intro">
<h1>${esc(t.title)}</h1>
<p>${esc(t.intro)}</p>
</div>
<div class="wrap tools" id="tools" hidden>
<label class="find">${esc(t.search)}<input id="q" type="search" placeholder="${esc(t.searchPlaceholder)}" autocomplete="off"></label>
<label>${esc(t.category)}<select id="cat"><option value="">${esc(t.allCategories)}</option>${used('category', cfg.categories).map((c) => `<option value="${c}">${esc(t.categories[c])} (${n('category', c)})</option>`).join('')}</select></label>
<label>${esc(t.sort)}<select id="sort"><option value="category">${esc(t.sortCategory)}</option><option value="added">${esc(t.sortNewest)}</option><option value="updated">${esc(t.sortUpdated)}</option><option value="name">${esc(t.sortName)}</option></select></label>
<div class="chips" role="group" aria-label="${esc(t.filterType)}">${chip('', t.all, scripts.length)}${used('type', cfg.types).map((v) => chip(v, t.types[v], n('type', v))).join('')}<button type="button" id="favs" aria-pressed="false">${esc(t.favorites)} <b>0</b></button></div>
</div>
<div class="wrap">
<div class="rack">
<p class="count" id="count" role="status">${esc(fill(t.count, { n: scripts.length }))}</p>
<ul id="list" tabindex="-1">
${units}
${blanks}
</ul>
<div class="empty" id="empty" hidden><p></p><button type="button" id="reset">${esc(t.reset)}</button></div>
</div>
</div>
</main>`,
  });
}

function detailPage(s) {
  const list = (tag, items) => `<${tag}>${items.map((x) => `<li>${esc(x)}</li>`).join('')}</${tag}>`;
  const section = (title, html, cls = '') => (html ? `<section${cls && ` class="${cls}"`}><h2>${esc(title)}</h2>${html}</section>` : '');
  const specs = Object.entries(s.specs);
  const notes = [...(s.tested ? [] : [t.untestedNote]), ...s.warnings];
  return page({
    title: `${s.name} | ${t.siteName}`,
    description: s.summary,
    root: '../../',
    cls: 'detail',
    body: `<main>
<div class="wrap intro">
<a class="back" href="../../index.html">${esc(t.back)}</a>
<div class="head"><h1>${esc(s.name)}</h1>${star(s)}</div>
<p>${esc(s.summary)}</p>
<p class="facts"><span>${esc(t.types[s.type])}</span><span>${esc(t.categories[s.category])}</span>${s.tested ? '' : `<span class="untested">${esc(t.untested)}</span>`}</p>
</div>
<div class="wrap">
<section class="rack run t-${s.type}">
<h2>${esc(t.command)}</h2>
<p>${esc(t.commandHint)}</p>
<div class="cmd"><pre tabindex="0"><code id="cmd">${esc(s.command)}</code></pre><button type="button" id="copy" hidden>${esc(t.copy)}</button></div>
<a href="${repoUrl}/blob/${cfg.branch}/${s.script}">${esc(t.readSource)}</a>
</section>
<div class="cols">
<div>
${section(t.about, s.description.map((p) => `<p>${esc(p)}</p>`).join(''))}
${section(t.warnings, notes.length ? list('ul', notes) : '', 'warn')}
${section(t.steps, s.steps.length ? list('ol', s.steps) : '')}
</div>
<div>
${section(t.specs, specs.length ? `<dl>${specs.map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('')}</dl>` : '')}
${section(t.requirements, s.requirements.length ? list('ul', s.requirements) : '')}
${section(t.links, s.links.length ? `<ul>${s.links.map((l) => `<li><a href="${esc(l.url)}" rel="noopener">${esc(l.label)}</a></li>`).join('')}</ul>` : '')}
<p class="dates">${esc(fill(t.added, { date: date(s.added) }))}<br>${esc(fill(t.updated, { date: date(s.updated) }))}</p>
</div>
</div>
</div>
</main>`,
  });
}

// ---------------------------------------------------------------- output
rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });
cpSync(join(SITE, 'assets'), join(OUT, 'assets'), { recursive: true });
writeFileSync(join(OUT, 'index.html'), indexPage());
for (const s of scripts) {
  mkdirSync(join(OUT, 'scripts', s.slug), { recursive: true });
  writeFileSync(join(OUT, 'scripts', s.slug, 'index.html'), detailPage(s));
}
console.log(`Đã tạo ${scripts.length} script vào ${OUT}`);
