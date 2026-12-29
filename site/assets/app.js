const $ = (id) => document.getElementById(id);
const S = JSON.parse($('strings').textContent);
const fill = (text, vars) => text.replace(/\{(\w+)\}/g, (_, k) => vars[k]);
const store = {
  get(k) { try { return localStorage.getItem(k); } catch { return null; } },
  set(k, v) { try { localStorage.setItem(k, v); } catch {} },
};

// ---- Sáng/tối
const themeBtn = $('theme');
const systemDark = matchMedia('(prefers-color-scheme: dark)');
const isDark = () => (document.documentElement.dataset.theme || (systemDark.matches ? 'dark' : 'light')) === 'dark';
const paintTheme = () => { themeBtn.textContent = isDark() ? S.themeLight : S.themeDark; };
themeBtn.hidden = false;
themeBtn.onclick = () => {
  const next = isDark() ? 'light' : 'dark';
  document.documentElement.dataset.theme = next;
  store.set('theme', next);
  paintTheme();
};
systemDark.addEventListener('change', paintTheme);
paintTheme();

// ---- Yêu thích
const readFavs = () => {
  try {
    const v = JSON.parse(store.get('favorites'));
    return new Set(Array.isArray(v) ? v : []);
  } catch { return new Set(); }
};
let favs = readFavs();
let refresh = () => {};
const stars = [...document.querySelectorAll('[data-fav]')];
function paintStars() {
  for (const b of stars) {
    const on = favs.has(b.dataset.fav);
    b.hidden = false;
    b.setAttribute('aria-pressed', on);
    b.setAttribute('aria-label', fill(on ? S.favRemove : S.favAdd, { name: b.dataset.name }));
  }
}
for (const b of stars) {
  b.onclick = () => {
    favs = readFavs(); // tab khác có thể vừa đổi
    if (!favs.delete(b.dataset.fav)) favs.add(b.dataset.fav);
    store.set('favorites', JSON.stringify([...favs]));
    paintStars();
    refresh();
  };
}
const syncFavs = () => { favs = readFavs(); paintStars(); refresh(); };
addEventListener('storage', (e) => { if (e.key === 'favorites') syncFavs(); });
addEventListener('pageshow', (e) => { if (e.persisted) syncFavs(); });
paintStars();

// ---- Chép lệnh
const copyBtn = $('copy');
if (copyBtn) {
  const label = copyBtn.textContent;
  let timer;
  copyBtn.hidden = false;
  copyBtn.onclick = async () => {
    let ok = true;
    try {
      await navigator.clipboard.writeText($('cmd').textContent);
    } catch {
      getSelection().selectAllChildren($('cmd')); // chọn sẵn để người dùng tự chép
      ok = false;
    }
    copyBtn.textContent = ok ? S.copied : S.copyFailed;
    clearTimeout(timer);
    timer = setTimeout(() => { copyBtn.textContent = label; }, 2500);
  };
}

// ---- Tìm, lọc, sắp xếp
const list = $('list');
if (list) {
  // Bỏ dấu để gõ "luu tru" vẫn ra "lưu trữ"
  const plain = (s) => s.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '').replace(/đ/g, 'd');
  const units = [...list.querySelectorAll('.unit')].map((el) => ({ el, ...el.dataset, text: plain(el.dataset.text) }));
  const shelves = [...list.querySelectorAll('.shelf')];
  const blanks = [...list.querySelectorAll('.blank')];
  const chips = [...document.querySelectorAll('.chips [data-type]')];
  const q = $('q'), cat = $('cat'), sort = $('sort'), favBtn = $('favs');
  const byName = (a, b) => a.name.localeCompare(b.name, document.documentElement.lang);
  const sorters = {
    category: (a, b) => a.order - b.order || byName(a, b),
    added: (a, b) => b.added.localeCompare(a.added) || byName(a, b),
    updated: (a, b) => b.updated.localeCompare(a.updated) || byName(a, b),
    name: byName,
  };

  const p = new URLSearchParams(location.search);
  const pick = (select, v) => { if ([...select.options].some((o) => o.value === v)) select.value = v; };
  q.value = p.get('q') || '';
  pick(cat, p.get('cat'));
  pick(sort, p.get('sort'));
  let type = chips.some((c) => c.dataset.type === p.get('type')) ? p.get('type') : '';
  let onlyFavs = p.get('fav') === '1';

  refresh = () => {
    const words = plain(q.value).split(/\s+/).filter(Boolean);
    const shown = units
      .filter((u) => (!type || u.type === type) && (!cat.value || u.cat === cat.value) && (!onlyFavs || favs.has(u.slug)) && words.every((w) => u.text.includes(w)))
      .sort(sorters[sort.value]);
    const rows = [];
    let last;
    for (const u of shown) {
      if (sort.value === 'category' && u.cat !== last) rows.push(shelves.find((s) => s.dataset.cat === u.cat));
      last = u.cat;
      rows.push(u.el);
    }
    const focused = document.activeElement;
    list.replaceChildren(...rows, ...blanks);
    if (list.contains(focused)) focused.focus();
    for (const c of chips) c.setAttribute('aria-pressed', c.dataset.type === type);
    favBtn.setAttribute('aria-pressed', onlyFavs);
    favBtn.querySelector('b').textContent = units.filter((u) => favs.has(u.slug)).length;
    $('count').textContent = fill(S.count, { n: shown.length });
    list.hidden = !shown.length;
    $('empty').hidden = shown.length > 0;
    $('empty').firstElementChild.textContent = onlyFavs && !units.some((u) => favs.has(u.slug)) ? S.emptyFavorites : S.emptyFilter;

    const url = new URLSearchParams();
    if (q.value.trim()) url.set('q', q.value.trim());
    if (type) url.set('type', type);
    if (cat.value) url.set('cat', cat.value);
    if (onlyFavs) url.set('fav', '1');
    if (sort.value !== 'category') url.set('sort', sort.value);
    const search = url.toString();
    try { history.replaceState(null, '', location.pathname + (search && `?${search}`) + location.hash); } catch {}
  };

  q.oninput = cat.onchange = sort.onchange = () => refresh();
  for (const c of chips) c.onclick = () => { type = c.dataset.type; refresh(); };
  favBtn.onclick = () => { onlyFavs = !onlyFavs; refresh(); };
  $('reset').onclick = () => { q.value = ''; cat.value = ''; type = ''; onlyFavs = false; refresh(); q.focus(); };
  $('tools').hidden = false;
  refresh();
}
