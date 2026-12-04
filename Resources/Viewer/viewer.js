/* SvS.yenidosya Markdown görüntüleyici. Swift tarafı SvS.render(...) ile içerik gönderir. */
(function () {
  'use strict';

  const post = (msg) => {
    try { window.webkit.messageHandlers.svs.postMessage(msg); } catch (e) { /* tarayıcıda test */ }
  };

  // ---- Tema -------------------------------------------------------------
  let themePref = 'auto';
  const media = window.matchMedia('(prefers-color-scheme: dark)');
  const isDark = () => themePref === 'dark' || (themePref === 'auto' && media.matches);

  function applyTheme() {
    const dark = isDark();
    document.documentElement.dataset.theme = dark ? 'dark' : 'light';
    document.getElementById('gh-light').disabled = dark;
    document.getElementById('gh-dark').disabled = !dark;
    document.getElementById('hl-light').disabled = dark;
    document.getElementById('hl-dark').disabled = !dark;
  }
  media.addEventListener('change', () => { if (themePref === 'auto') { applyTheme(); rerender(); } });

  // ---- Markdown motoru ----------------------------------------------------
  const escapeHtml = (s) => s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  function slugify(text, used) {
    let base = text.toLowerCase().trim()
      .replace(/<[^>]+>/g, '')
      .replace(/[^\p{L}\p{N}\s-]/gu, '')
      .replace(/\s+/g, '-') || 'baslik';
    let slug = base, n = 1;
    while (used.has(slug)) slug = `${base}-${n++}`;
    used.add(slug);
    return slug;
  }

  const md = window.markdownit({
    html: true, linkify: true, typographer: true,
    highlight(code, lang) {
      lang = (lang || '').trim().toLowerCase();
      if (lang && window.hljs && hljs.getLanguage(lang)) {
        try { return hljs.highlight(code, { language: lang, ignoreIllegals: true }).value; } catch (e) { }
      }
      return '';   // markdown-it kendisi kaçışlar
    }
  });
  md.use(window.markdownitFootnote)
    .use(window.markdownitTaskLists, { enabled: false, label: true })
    .use(window.markdownitDeflist)
    .use(window.markdownitEmoji.full || window.markdownitEmoji)
    .use(window.markdownitMark)
    .use(window.markdownitSub)
    .use(window.markdownitSup)
    .use(window.texmath, { engine: window.katex, delimiters: ['dollars', 'brackets'], katexOptions: { throwOnError: false } });

  // Başlıklara kimlik ekle (içindekiler ve #bağlantılar için).
  md.core.ruler.push('svs_heading_ids', (state) => {
    const used = new Set();
    state.env.headings = [];
    const t = state.tokens;
    for (let i = 0; i < t.length; i++) {
      if (t[i].type !== 'heading_open') continue;
      const inline = t[i + 1];
      const text = inline.children.filter((c) => c.type === 'text' || c.type === 'code_inline' || c.type === 'emoji')
        .map((c) => c.content).join('').trim();
      const id = slugify(text, used);
      t[i].attrSet('id', id);
      state.env.headings.push({ level: Number(t[i].tag.slice(1)), text, id });
    }
  });

  // Kod blokları: mermaid diyagramı ya da dil etiketi + kopyala düğmesi.
  const defaultFence = md.renderer.rules.fence;
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const token = tokens[idx];
    const lang = (token.info || '').trim().split(/\s+/)[0].toLowerCase();
    if (lang === 'mermaid') return `<pre class="mermaid">${escapeHtml(token.content)}</pre>\n`;
    const html = defaultFence(tokens, idx, options, env, self);
    const label = lang ? `<span class="code-lang">${escapeHtml(lang)}</span>` : '';
    return `<div class="code-wrap"><div class="code-tools">${label}<button class="copy-btn" type="button">Kopyala</button></div>${html}</div>`;
  };

  // ---- Ön bilgi (YAML front matter) ---------------------------------------
  function splitFrontMatter(text) {
    const m = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(text);
    if (!m) return { meta: null, body: text };
    const rows = [];
    for (const line of m[1].split(/\r?\n/)) {
      const kv = /^([A-Za-z0-9_\-ÇĞİÖŞÜçğıöşü ]+):\s*(.*)$/.exec(line);
      if (kv) rows.push([kv[1].trim(), kv[2].trim()]);
      else if (rows.length && line.trim()) rows[rows.length - 1][1] += ' ' + line.trim();
    }
    return { meta: rows, body: text.slice(m[0].length) };
  }

  // ---- Çizim --------------------------------------------------------------
  let last = null;            // {text, baseHref}
  let mermaidSeq = 0;
  const content = document.getElementById('content');

  function setBase(href) {
    let b = document.querySelector('base');
    if (!b) { b = document.createElement('base'); document.head.prepend(b); }
    b.href = href;
  }

  async function renderMermaid() {
    const nodes = Array.from(content.querySelectorAll('pre.mermaid'));
    if (!nodes.length || !window.mermaid) return;
    mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', theme: isDark() ? 'dark' : 'default' });
    for (const node of nodes) {
      const src = node.textContent;
      try {
        const { svg } = await mermaid.render(`svs-mermaid-${++mermaidSeq}`, src);
        node.innerHTML = svg;
      } catch (e) {
        node.outerHTML = `<pre class="mermaid-error">Mermaid hatası: ${escapeHtml(String(e.message || e))}\n\n${escapeHtml(src)}</pre>`;
      }
    }
  }

  function buildToc(headings) {
    const list = document.getElementById('toc-list');
    list.innerHTML = '';
    for (const h of headings) {
      const li = document.createElement('li');
      li.className = 'l' + h.level;
      const a = document.createElement('a');
      a.href = '#' + h.id;
      a.textContent = h.text || '(başlıksız)';
      a.title = h.text;
      li.appendChild(a);
      list.appendChild(li);
    }
    document.body.classList.toggle('empty-toc', headings.length === 0);
  }

  function stats(text) {
    const words = (text.replace(/```[\s\S]*?```/g, ' ').match(/[\p{L}\p{N}]+/gu) || []).length;
    return { words, minutes: Math.max(1, Math.round(words / 200)) };
  }

  function render(text, baseHref, keepScroll) {
    last = { text, baseHref };
    const ratio = keepScroll ? window.scrollY / Math.max(1, document.body.scrollHeight - window.innerHeight) : 0;
    if (baseHref) setBase(baseHref);

    const { meta, body } = splitFrontMatter(text);
    const fm = document.getElementById('frontmatter');
    if (meta && meta.length) {
      fm.innerHTML = '<table>' + meta.map(([k, v]) => `<tr><td class="k">${escapeHtml(k)}</td><td>${escapeHtml(v)}</td></tr>`).join('') + '</table>';
      fm.hidden = false;
    } else { fm.hidden = true; fm.innerHTML = ''; }

    const env = {};
    content.innerHTML = md.render(body, env);
    for (const h of content.querySelectorAll('h1[id],h2[id],h3[id],h4[id]')) {
      const a = document.createElement('a');
      a.className = 'heading-anchor'; a.href = '#' + h.id; a.textContent = '#'; a.setAttribute('aria-hidden', 'true');
      h.appendChild(a);
    }
    buildToc(env.headings || []);
    renderMermaid().then(() => {
      if (keepScroll) window.scrollTo(0, ratio * Math.max(0, document.body.scrollHeight - window.innerHeight));
      spy();
    });
    if (!keepScroll) window.scrollTo(0, 0);
    const s = stats(body);
    post({ type: 'stats', words: s.words, minutes: s.minutes, headings: (env.headings || []).length });
  }

  function rerender() { if (last) render(last.text, last.baseHref, true); }

  // ---- Etkileşim ----------------------------------------------------------
  document.addEventListener('click', (e) => {
    const copy = e.target.closest('.copy-btn');
    if (copy) {
      const code = copy.closest('.code-wrap').querySelector('pre code, pre');
      post({ type: 'copy', text: code ? code.innerText : '' });
      copy.textContent = 'Kopyalandı';
      setTimeout(() => { copy.textContent = 'Kopyala'; }, 1200);
      return;
    }
    const a = e.target.closest('a[href^="#"]');
    if (a) {
      const id = decodeURIComponent(a.getAttribute('href').slice(1));
      const el = document.getElementById(id) || document.querySelector(`[name="${CSS.escape(id)}"]`);
      if (el) { e.preventDefault(); el.scrollIntoView({ behavior: 'smooth', block: 'start' }); history.replaceState(null, '', '#' + id); }
    }
  });

  // Görünen başlığı içindekilerde vurgula.
  let spyTimer = null;
  function spy() {
    const hs = Array.from(content.querySelectorAll('h1[id],h2[id],h3[id],h4[id],h5[id],h6[id]'));
    let current = null;
    for (const h of hs) { if (h.getBoundingClientRect().top <= 90) current = h.id; else break; }
    if (!current && hs.length) current = hs[0].id;
    for (const a of document.querySelectorAll('#toc a')) {
      const on = a.getAttribute('href') === '#' + current;
      if (on !== a.classList.contains('active')) {
        a.classList.toggle('active', on);
        if (on) a.scrollIntoView({ block: 'nearest' });
      }
    }
  }
  window.addEventListener('scroll', () => { clearTimeout(spyTimer); spyTimer = setTimeout(spy, 60); }, { passive: true });

  // ---- Swift'e açılan arayüz ----------------------------------------------
  window.SvS = {
    render,
    setTheme(pref) { themePref = pref; applyTheme(); rerender(); },
    setTOC(show) { document.body.classList.toggle('no-toc', !show); },
    html() {   // HTML olarak dışa aktarma için çizilmiş içerik
      return { body: content.innerHTML, frontmatter: document.getElementById('frontmatter').hidden ? '' : document.getElementById('frontmatter').innerHTML, dark: isDark() };
    }
  };

  applyTheme();
  post({ type: 'ready' });
})();
