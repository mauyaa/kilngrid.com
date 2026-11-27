/* Kilngrid client: questions, votes and photos, stored in Supabase. */
(() => {
  const SB_URL = 'https://kakkvgmpyrlrpcrlxwxp.supabase.co';
  const SB_KEY = 'sb_publishable_EbLzVs-yeG-b2ukNvejjSg_OW0vZhRK'; // publishable key — safe in the browser
  const BUCKET = 'options';
  const base = { apikey: SB_KEY };

  const fail = async r => {
    let msg = String(r.status);
    try { const j = await r.json(); msg = j.message || j.error || msg; } catch (_) {}
    const e = new Error(msg); e.status = r.status; throw e;
  };
  const withTimeout = (p, ms = 15000) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error('timeout')), ms))]);

  const rpc = async (fn, args = {}) => {
    const r = await withTimeout(fetch(`${SB_URL}/rest/v1/rpc/${fn}`, {
      method: 'POST', headers: { ...base, 'Content-Type': 'application/json' }, body: JSON.stringify(args)
    }));
    if (!r.ok) await fail(r);
    return r.json();
  };

  /* small, forgiving local storage */
  const store = {
    get(k) { try { return JSON.parse(localStorage.getItem('kg:' + k)); } catch (_) { return null; } },
    set(k, v) { try { localStorage.setItem('kg:' + k, JSON.stringify(v)); } catch (_) {} }
  };
  const voter = () => {
    let v = store.get('voter');
    if (!v) {
      v = (self.crypto && crypto.randomUUID) ? crypto.randomUUID() : Date.now().toString(36) + Math.random().toString(36).slice(2, 12);
      store.set('voter', v);
    }
    return v;
  };

  /* photos: shrink on the device, then upload */
  const shrink = src => new Promise((res, rej) => {
    const img = new Image();
    img.onload = () => {
      const s = Math.min(1, 1600 / Math.max(img.naturalWidth, img.naturalHeight));
      const c = document.createElement('canvas');
      c.width = Math.max(1, Math.round(img.naturalWidth * s));
      c.height = Math.max(1, Math.round(img.naturalHeight * s));
      const g = c.getContext('2d');
      g.fillStyle = '#fff'; g.fillRect(0, 0, c.width, c.height);
      g.drawImage(img, 0, 0, c.width, c.height);
      c.toBlob(b => b ? res(b) : rej(new Error('image')), 'image/jpeg', .86);
    };
    img.onerror = () => rej(new Error('image'));
    img.src = src;
  });
  const rand = () => Math.random().toString(36).slice(2, 10) + Date.now().toString(36).slice(-4);
  const upload = async src => {
    const blob = await shrink(src);
    const path = `${new Date().toISOString().slice(0, 7)}/${rand()}.jpg`;
    const r = await withTimeout(fetch(`${SB_URL}/storage/v1/object/${BUCKET}/${path}`, {
      method: 'POST', headers: { ...base, 'Content-Type': 'image/jpeg', 'x-upsert': 'false' }, body: blob
    }), 30000);
    if (!r.ok) await fail(r);
    return path;
  };
  const imageUrl = path => path ? `${SB_URL}/storage/v1/object/public/${BUCKET}/${path.split('/').map(encodeURIComponent).join('/')}` : '';

  /* questions */
  const create = async (title, options) => {
    const prepared = [];
    for (const o of options) prepared.push({ label: o.label || '', tone: o.tone || 0, image_path: o.image ? await upload(o.image) : null });
    const slug = await rpc('create_question', { p_title: title, p_options: prepared });
    const mine = store.get('mine') || [];
    if (!mine.includes(slug)) { mine.unshift(slug); store.set('mine', mine.slice(0, 50)); }
    return slug;
  };
  const get = slug => rpc('get_question', { p_slug: slug });
  const vote = async (slug, optionId) => {
    const q = await rpc('cast_vote', { p_slug: slug, p_option: optionId, p_voter: voter() });
    const votes = store.get('votes') || {}; votes[slug] = optionId; store.set('votes', votes);
    return q;
  };
  const myVote = slug => (store.get('votes') || {})[slug] || null;
  const isMine = slug => (store.get('mine') || []).includes(slug);
  const daily = () => rpc('get_daily');

  /* links */
  const siteRoot = () => {
    const p = location.pathname.replace(/\/q\/?(index\.html)?$/, '/').replace(/[^/]*$/, '');
    return location.origin + p;
  };
  const shareUrl = slug => `${siteRoot()}q/?k=${encodeURIComponent(slug)}`;
  const prettyUrl = slug => shareUrl(slug).replace(/^https?:\/\//, '');

  const friendly = e => {
    if (!navigator.onLine) return 'You’re offline. Check your connection and try again.';
    if (e && e.message === 'timeout') return 'That took too long. Try again.';
    if (e && e.message === 'image') return 'One of the images couldn’t be read. Try a JPG or PNG.';
    if (e && /payload|size|large/i.test(e.message)) return 'One image is too big. Try one under 5 MB.';
    return 'Something went wrong on our side. Try again.';
  };

  window.KG = { create, get, vote, daily, myVote, isMine, imageUrl, shareUrl, prettyUrl, friendly, store };
})();
