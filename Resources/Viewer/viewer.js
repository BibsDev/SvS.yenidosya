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

  // Kaynak satır numaraları: önizlemede tıklanan yer düzenleyicide bulunsun, kaydırma eşleşsin.
  md.core.ruler.push('svs_source_lines', (state) => {
    const off = state.env.lineOffset || 0;
    for (const t of state.tokens) {
      if (t.map && t.nesting >= 0 && t.type !== 'inline') t.attrSet('data-line', String(t.map[0] + off));
      if (t.type === 'inline' && t.map && t.children) {
        let line = t.map[0] + off;
        for (const c of t.children) {
          if (c.type === 'softbreak' || c.type === 'hardbreak') { line++; c.meta = Object.assign(c.meta || {}, { line }); }
        }
      }
    }
  });
  const lineAttr = (tok) => (tok.meta && tok.meta.line != null ? ` data-line="${tok.meta.line}"` : '');
  md.renderer.rules.hardbreak = (tokens, idx) => `<br${lineAttr(tokens[idx])}>\n`;
  md.renderer.rules.softbreak = (tokens, idx, options) => {
    const a = lineAttr(tokens[idx]);
    return options.breaks ? `<br${a}>\n` : (a ? `<span class="sb"${a}></span>\n` : '\n');
  };

  // Kod blokları: mermaid diyagramı ya da dil etiketi + kopyala düğmesi.
  const defaultFence = md.renderer.rules.fence;
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const token = tokens[idx];
    const lang = (token.info || '').trim().split(/\s+/)[0].toLowerCase();
    const dl = token.map ? ` data-line="${token.map[0] + (env.lineOffset || 0)}"` : '';
    if (lang === 'mermaid') {
      return `<div class="mermaid-wrap"${dl}><div class="mermaid-tools">` +
        `<button class="mm-btn" type="button" data-act="zoom" title="Tam ekran, yakınlaştır/kaydır">⤢ Büyüt</button>` +
        `<button class="mm-btn" type="button" data-act="png" title="PNG olarak kaydet">PNG</button>` +
        `<button class="mm-btn" type="button" data-act="svg" title="SVG olarak kaydet">SVG</button>` +
        `<button class="mm-btn" type="button" data-act="copy" title="Mermaid kodunu kopyala">Kodu Kopyala</button>` +
        `</div><pre class="mermaid">${escapeHtml(token.content)}</pre></div>\n`;
    }
    const html = defaultFence(tokens, idx, options, env, self);
    const label = lang ? `<span class="code-lang">${escapeHtml(lang)}</span>` : '';
    return `<div class="code-wrap"${dl}><div class="code-tools">${label}<button class="copy-btn" type="button">Kopyala</button></div>${html}</div>`;
  };

  // ---- Ön bilgi (YAML front matter) ---------------------------------------
  function splitFrontMatter(text) {
    const m = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(text);
    if (!m) return { meta: null, body: text, offset: 0 };
    const rows = [];
    for (const line of m[1].split(/\r?\n/)) {
      const kv = /^([A-Za-z0-9_\-ÇĞİÖŞÜçğıöşü ]+):\s*(.*)$/.exec(line);
      if (kv) rows.push([kv[1].trim(), kv[2].trim()]);
      else if (rows.length && line.trim()) rows[rows.length - 1][1] += ' ' + line.trim();
    }
    return { meta: rows, body: text.slice(m[0].length), offset: (m[0].match(/\n/g) || []).length };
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

  // Aynı kaynak tekrar çizilmesin (düzenlerken her tuşta yeniden çizim titremesin).
  const mermaidCache = new Map();
  let mermaidTheme = null;
  async function renderMermaid() {
    const nodes = Array.from(content.querySelectorAll('pre.mermaid'));
    if (!nodes.length || !window.mermaid) return;
    const theme = isDark() ? 'dark' : 'default';
    if (theme !== mermaidTheme) {
      mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', theme });
      mermaidTheme = theme;
    }
    for (const node of nodes) {
      const src = node.textContent;
      const wrap = node.closest('.mermaid-wrap');
      if (wrap) wrap.dataset.src = src;
      const key = theme + '\u0000' + src;
      let svg = mermaidCache.get(key);
      if (!svg) {
        const id = `svs-mermaid-${++mermaidSeq}`;
        try {
          svg = (await mermaid.render(id, src)).svg;
          mermaidCache.set(key, svg);
          if (mermaidCache.size > 60) mermaidCache.delete(mermaidCache.keys().next().value);
        } catch (e) {
          for (const stray of [document.getElementById('d' + id), document.getElementById(id)]) {
            if (stray && !content.contains(stray)) stray.remove();
          }
          if (wrap) wrap.classList.add('has-error');
          node.outerHTML = `<pre class="mermaid-error">Mermaid hatası: ${escapeHtml(String(e.message || e))}\n\n${escapeHtml(src)}</pre>`;
          continue;
        }
      }
      node.innerHTML = svg;
    }
  }

  // ---- Mermaid: tam ekran görünüm, kaydırma/yakınlaştırma, dışa aktarma ----
  let overlay = null;
  const svgSource = (svg) => {
    const clone = svg.cloneNode(true);
    clone.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
    clone.setAttribute('xmlns:xlink', 'http://www.w3.org/1999/xlink');
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + clone.outerHTML;
  };
  const diagramIndex = (wrap) => Array.from(content.querySelectorAll('.mermaid-wrap')).indexOf(wrap) + 1;

  function openDiagram(wrap) {
    closeDiagram();
    const svg = wrap.querySelector('pre.mermaid svg');
    if (!svg) return null;
    const vb = svg.viewBox && svg.viewBox.baseVal;
    const w = (vb && vb.width) || svg.getBoundingClientRect().width, h = (vb && vb.height) || svg.getBoundingClientRect().height;
    const el = document.createElement('div');
    el.id = 'mm-overlay';
    el.innerHTML = `<div class="mm-bar">
        <button type="button" data-z="out" title="Uzaklaştır (−)">−</button>
        <span class="mm-pct">100%</span>
        <button type="button" data-z="in" title="Yakınlaştır (+)">+</button>
        <button type="button" data-z="fit" title="Sığdır (0)">Sığdır</button>
        <button type="button" data-z="one" title="Gerçek boyut (1)">1:1</button>
        <span class="mm-sep"></span>
        <button type="button" data-z="png">PNG Kaydet</button>
        <button type="button" data-z="svg">SVG Kaydet</button>
        <button type="button" data-z="copy">Kodu Kopyala</button>
        <button type="button" data-z="mini" title="Küçük haritayı göster/gizle (M)">Harita</button>
        <span class="mm-hint">Sürükle: kaydır · ⌘/pinch + tekerlek: yakınlaştır · M: harita · Esc: kapat</span>
        <button type="button" data-z="close" class="mm-close" title="Kapat (Esc)">✕</button>
      </div><div class="mm-stage"><div class="mm-canvas"></div>
        <div class="mm-mini hidden" title="Haritada tıkla/sürükle: o bölgeye git"><div class="mm-view"></div></div></div>`;
    const canvas = el.querySelector('.mm-canvas');
    const copy = svg.cloneNode(true);
    copy.removeAttribute('style');
    copy.setAttribute('width', w); copy.setAttribute('height', h);
    canvas.appendChild(copy);
    // Küçük harita: bütün diyagram + görünen bölgenin çerçevesi
    const mini = el.querySelector('.mm-mini'), view = el.querySelector('.mm-view');
    const ms = Math.min(220 / w, 160 / h);
    mini.style.width = (w * ms) + 'px'; mini.style.height = (h * ms) + 'px';
    const thumb = svg.cloneNode(true);
    thumb.removeAttribute('style');
    thumb.setAttribute('width', w * ms); thumb.setAttribute('height', h * ms);
    mini.insertBefore(thumb, view);
    document.body.appendChild(el);
    document.documentElement.classList.add('mm-open');
    const stage = el.querySelector('.mm-stage');
    const st = { s: 1, x: 0, y: 0, w, h, wrap, miniPref: null };
    const apply = () => {
      canvas.style.transform = `translate(${st.x}px, ${st.y}px) scale(${st.s})`;
      el.querySelector('.mm-pct').textContent = Math.round(st.s * 100) + '%';
      // Görünen bölge (diyagram koordinatlarında)
      const W = stage.clientWidth, H = stage.clientHeight;
      const vx = -st.x / st.s, vy = -st.y / st.s, vw = W / st.s, vh = H / st.s;
      const fits = vx <= 1 && vy <= 1 && vx + vw >= w - 1 && vy + vh >= h - 1;
      mini.classList.toggle('hidden', st.miniPref === null ? fits : !st.miniPref);
      const x0 = Math.max(0, vx), y0 = Math.max(0, vy), x1 = Math.min(w, vx + vw), y1 = Math.min(h, vy + vh);
      view.style.display = x1 > x0 && y1 > y0 ? '' : 'none';
      view.style.left = (x0 * ms) + 'px'; view.style.top = (y0 * ms) + 'px';
      view.style.width = Math.max(6, (x1 - x0) * ms) + 'px'; view.style.height = Math.max(6, (y1 - y0) * ms) + 'px';
    };
    // Haritada tıklanan noktayı ekranın ortasına getir
    let miniDrag = false;
    const goMini = (e) => {
      const r = mini.getBoundingClientRect();
      const dx = Math.min(w, Math.max(0, (e.clientX - r.left) / ms)), dy = Math.min(h, Math.max(0, (e.clientY - r.top) / ms));
      st.x = stage.clientWidth / 2 - dx * st.s; st.y = stage.clientHeight / 2 - dy * st.s; apply();
    };
    mini.addEventListener('mousedown', (e) => { e.stopPropagation(); e.preventDefault(); miniDrag = true; goMini(e); });
    mini.addEventListener('dblclick', (e) => e.stopPropagation());
    mini.addEventListener('wheel', (e) => e.stopPropagation(), { passive: true });
    const zoomAt = (f, cx, cy) => {
      const ns = Math.min(20, Math.max(0.05, st.s * f));
      st.x = cx - (cx - st.x) * (ns / st.s); st.y = cy - (cy - st.y) * (ns / st.s); st.s = ns; apply();
    };
    st.fit = () => {
      const W = stage.clientWidth, H = stage.clientHeight;
      st.s = Math.min((W - 48) / w, (H - 48) / h, 4);
      st.x = (W - w * st.s) / 2; st.y = (H - h * st.s) / 2; apply();
    };
    st.one = () => { const W = stage.clientWidth, H = stage.clientHeight; st.s = 1; st.x = (W - w) / 2; st.y = Math.max(24, (H - h) / 2); apply(); };
    st.zoomCenter = (f) => zoomAt(f, stage.clientWidth / 2, stage.clientHeight / 2);
    stage.addEventListener('wheel', (e) => {
      e.preventDefault();
      if (e.ctrlKey || e.metaKey) zoomAt(Math.exp(-e.deltaY * 0.01), e.offsetX, e.offsetY);
      else { st.x -= e.deltaX; st.y -= e.deltaY; apply(); }
    }, { passive: false });
    let drag = null;
    stage.addEventListener('mousedown', (e) => { drag = { x: e.clientX - st.x, y: e.clientY - st.y }; stage.classList.add('grabbing'); });
    window.addEventListener('mousemove', st.move = (e) => {
      if (miniDrag) goMini(e);
      else if (drag) { st.x = e.clientX - drag.x; st.y = e.clientY - drag.y; apply(); }
    });
    window.addEventListener('mouseup', st.up = () => { drag = null; miniDrag = false; stage.classList.remove('grabbing'); });
    st.toggleMini = () => { st.miniPref = mini.classList.contains('hidden'); apply(); };
    stage.addEventListener('dblclick', (e) => zoomAt(2, e.offsetX, e.offsetY));
    el.querySelector('.mm-bar').addEventListener('click', (e) => {
      const b = e.target.closest('button'); if (!b) return;
      ({ in: () => st.zoomCenter(1.25), out: () => st.zoomCenter(0.8), fit: st.fit, one: st.one,
         png: () => exportPng(false), svg: () => exportSvg(wrap), copy: () => copySource(wrap), mini: st.toggleMini,
         close: closeDiagram })[b.dataset.z]();
    });
    st.zoomAt = zoomAt;
    st.mouse = null;
    stage.addEventListener('mousemove', (e) => { const r = stage.getBoundingClientRect(); st.mouse = { x: e.clientX - r.left, y: e.clientY - r.top }; });
    stage.addEventListener('mouseleave', () => { st.mouse = null; });
    // Klavyeyle yakınlaştırma: imleç diyagramın üzerindeyse onun etrafında
    st.zoomKey = (f) => (st.mouse ? zoomAt(f, st.mouse.x, st.mouse.y) : st.zoomCenter(f));
    overlay = { el, st };
    st.fit();
    post({ type: 'overlay', open: true });
    return overlay;
  }

  function closeDiagram() {
    if (!overlay) return;
    window.removeEventListener('mousemove', overlay.st.move);
    window.removeEventListener('mouseup', overlay.st.up);
    overlay.el.remove();
    overlay = null;
    document.documentElement.classList.remove('mm-open');
    post({ type: 'overlay', open: false });
  }

  function exportSvg(wrap) {
    const svg = wrap.querySelector('pre.mermaid svg');
    if (svg) post({ type: 'saveFile', name: `diyagram-${diagramIndex(wrap)}.svg`, data: svgSource(svg) });
  }
  function copySource(wrap) { post({ type: 'copy', text: wrap.dataset.src || '' }); }

  // PNG: diyagram tam ekranda sığdırılır, Swift o bölgenin ekran görüntüsünü alır.
  function exportPng(closeAfter) {
    if (!overlay) return;
    overlay.el.classList.add('capturing');
    requestAnimationFrame(() => requestAnimationFrame(() => {
      const r = overlay.el.querySelector('.mm-canvas svg').getBoundingClientRect();
      const x = Math.max(0, r.left - 16), y = Math.max(0, r.top - 16);
      const w = Math.min(window.innerWidth, r.right + 16) - x, h = Math.min(window.innerHeight, r.bottom + 16) - y;
      post({ type: 'snapshot', x, y, w, h, closeAfter, name: `diyagram-${diagramIndex(overlay.st.wrap)}.png` });
    }));
  }

  document.addEventListener('keydown', (e) => {
    if (!overlay) return;
    const st = overlay.st;
    if (e.key === 'Escape') closeDiagram();
    else if (e.metaKey) return;   // ⌘+/⌘− Swift tarafında işlenir
    else if (e.key === '+' || e.key === '=') st.zoomKey(1.25);
    else if (e.key === '-') st.zoomKey(0.8);
    else if (e.key === '0') st.fit();
    else if (e.key === '1') st.one();
    else if (e.key === 'm' || e.key === 'M') st.toggleMini();
    else return;
    e.preventDefault();
  });
  window.addEventListener('resize', () => { if (overlay) overlay.st.fit(); });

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

    const { meta, body, offset } = splitFrontMatter(text);
    const fm = document.getElementById('frontmatter');
    if (meta && meta.length) {
      fm.innerHTML = '<table>' + meta.map(([k, v]) => `<tr><td class="k">${escapeHtml(k)}</td><td>${escapeHtml(v)}</td></tr>`).join('') + '</table>';
      fm.hidden = false;
    } else { fm.hidden = true; fm.innerHTML = ''; }

    const env = { lineOffset: offset };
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
    const mm = e.target.closest('.mm-btn');
    if (mm) {
      const wrap = mm.closest('.mermaid-wrap');
      const act = mm.dataset.act;
      if (act === 'zoom') openDiagram(wrap);
      else if (act === 'svg') exportSvg(wrap);
      else if (act === 'copy') { copySource(wrap); mm.textContent = 'Kopyalandı'; setTimeout(() => { mm.textContent = 'Kodu Kopyala'; }, 1200); }
      else if (act === 'png') { if (openDiagram(wrap)) exportPng(true); }
      return;
    }
    if (e.target.closest('#mm-overlay')) return;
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
      return;
    }
    // Tıklanan yerin kaynak satırını bildir (düzenleme modunda imleç oraya gider).
    if (e.target.closest('a, button, input, #toc')) return;
    const sel = window.getSelection();
    if (sel && !sel.isCollapsed) return;
    const block = e.target.closest('[data-line]');
    if (!block) return;
    let line = Number(block.dataset.line), word = '';
    const caret = document.caretRangeFromPoint && document.caretRangeFromPoint(e.clientX, e.clientY);
    if (caret) {
      for (const br of block.querySelectorAll('br[data-line], span.sb[data-line]')) {
        if (br.compareDocumentPosition(caret.startContainer) & Node.DOCUMENT_POSITION_FOLLOWING) line = Number(br.dataset.line);
      }
      const node = caret.startContainer;
      if (node.nodeType === Node.TEXT_NODE) {
        const t = node.data, isW = (ch) => /[\p{L}\p{N}_]/u.test(ch);
        let a = caret.startOffset, b = caret.startOffset;
        while (a > 0 && isW(t[a - 1])) a--;
        while (b < t.length && isW(t[b])) b++;
        word = t.slice(a, b);
      }
    }
    post({ type: 'clickLine', line, word });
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

  let zoomAnchorState = null;

  // ---- Swift'e açılan arayüz ----------------------------------------------
  window.SvS = {
    render,
    setTheme(pref) { themePref = pref; applyTheme(); rerender(); },
    setTOC(show) { document.body.classList.toggle('no-toc', !show); },
    // Tek satır sonlarını <br> yap (boş satırsız alt alta yazılmış satırlar birleşmesin).
    setBreaks(on) { md.set({ breaks: !!on }); rerender(); },
    // Düzenleyiciyle eşzamanlı kaydırma
    closeDiagram() { closeDiagram(); },
    // Tam ekran diyagramda yakınlaştırma (x,y: sayfa koordinatı; <0 ise orta)
    overlayZoom(f, x, y) {
      if (!overlay) return false;
      const st = overlay.st, r = overlay.el.querySelector('.mm-stage').getBoundingClientRect();
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) st.zoomAt(f, x - r.left, y - r.top);
      else st.zoomCenter(f);
      return true;
    },
    overlayFit() { if (overlay) overlay.st.fit(); },
    // Sayfa yakınlaştırması: imlecin altındaki metin yerinde kalsın
    zoomAnchor(x, y) {
      let range = null, rect = null;
      const c = document.caretRangeFromPoint && document.caretRangeFromPoint(x, y);
      if (c && c.startContainer.nodeType === Node.TEXT_NODE && c.startContainer.length > 0) {
        const n = c.startContainer, o = Math.min(c.startOffset, n.length - 1);
        range = document.createRange(); range.setStart(n, o); range.setEnd(n, o + 1);
        rect = range.getBoundingClientRect();
        if (!rect.width && !rect.height) { range = null; rect = null; }
      }
      let el = null;
      if (!range) {
        // Boşluktaysa: o yükseklikteki (ya da üstündeki en yakın) blok
        for (const b of content.querySelectorAll('[data-line]')) {
          if (b.tagName === 'BR' || b.classList.contains('sb')) continue;
          const r = b.getBoundingClientRect();
          if (r.top <= y) el = b; else break;
        }
        el = el || document.elementFromPoint(x, y) || content;
        rect = el.getBoundingClientRect();
      }
      zoomAnchorState = { range, el, dx: x - rect.left, dy: y - rect.top, x, y };
    },
    zoomRestore(ratio) {
      const a = zoomAnchorState;
      zoomAnchorState = null;
      if (!a) return;
      let r = a.range ? a.range.getBoundingClientRect() : a.el.getBoundingClientRect();
      if (a.range && !r.width && !r.height && a.range.startContainer.parentElement) r = a.range.startContainer.parentElement.getBoundingClientRect();
      window.scrollBy(r.left + a.dx - a.x * ratio, r.top + a.dy - a.y * ratio);
    },
    snapshotDone() { if (overlay) overlay.el.classList.remove('capturing'); },
    scrollToLine(line) {
      let best = null, next = null;
      for (const el of content.querySelectorAll('[data-line]')) {
        const l = Number(el.dataset.line);
        if (l <= line) { if (!best || l >= best.l) best = { l, el }; }
        else if (!next || l < next.l) next = { l, el };
      }
      if (!best) { window.scrollTo(0, 0); return; }
      const y = (el) => {
        const r = el.getBoundingClientRect();
        return (el.tagName === 'BR' || el.classList.contains('sb') ? r.bottom : r.top) + window.scrollY;
      };
      let target = y(best.el);
      if (next && next.l > best.l) target += (y(next.el) - target) * (line - best.l) / (next.l - best.l);
      window.scrollTo(0, Math.max(0, target - 12));
    },
    scrollToRatio(r) { window.scrollTo(0, r * Math.max(0, document.documentElement.scrollHeight - window.innerHeight)); },
    html() {   // HTML olarak dışa aktarma için çizilmiş içerik
      return { body: content.innerHTML, frontmatter: document.getElementById('frontmatter').hidden ? '' : document.getElementById('frontmatter').innerHTML, dark: isDark() };
    }
  };

  applyTheme();
  post({ type: 'ready' });
})();
