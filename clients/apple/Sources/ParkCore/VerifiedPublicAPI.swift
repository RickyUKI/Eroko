import Foundation

/// Only catalogue fields from a completed JSON response. In particular,
/// HTML login or challenge pages, embedded JSON and account fields are excluded.
enum VerifiedPublicAPI {
  // Only the fields consumed by the public post list, detail and image viewer.
  // WebKit can render a JSON array as a JavaScript or plain-text document.
  // Accept only an inert text document and parse data, never execute script.
  static let posts = #"""
    if (location.href !== expected || document.readyState !== 'complete' ||
        !document.body || document.contentType === 'text/html' ||
        document.querySelector('form,input,iframe,script,object,embed') ||
        [...document.body.querySelectorAll('*')].some(node => node.tagName !== 'PRE')) return null;
    const raw = document.body?.textContent;
    if (!raw || raw.length > 2097152) return null;
    let data;
    try { data = JSON.parse(raw.trim()); } catch { return null; }
    if (!Array.isArray(data) || data.length > maximumRows) return null;
    function image(path) {
      if (typeof path !== 'string' || path.length > 4096 || !/^(?:https:\/\/|\/)/.test(path)) return;
      try {
        const u = new URL(path, location.origin);
        if (u.protocol === 'https:' && !u.port && !u.username && !u.password && !u.search && !u.hash &&
            (u.hostname === 'konachan.com' || u.hostname.endsWith('.konachan.com')) &&
            /^\/(?:data\/)?(?:preview|sample|jpeg|image)\//.test(u.pathname)) return u.href;
      } catch {}
    }
    // Keep the server's page length for hasNext, but never pass fields from
    // a private or unusable post to the plugin. An entirely malformed result
    // must not look like a successful empty search.
    let usable = 0, skipped = 0;
    const rows = [];
    for (const post of data) {
      if (!Number.isSafeInteger(post?.id) || post.id <= 0 || post.id > 999999999999 ||
          (requestedID !== null && requestedID !== post.id)) return null;
      if (post.status === 'deleted') {
        rows.push({id: post.id, status: 'deleted'});
        continue;
      }
      if (typeof post.tags !== 'string' || post.tags.length > 16384 ||
          !['s','q','e'].includes(post.rating) || post.private === true || post.status === 'private') {
        rows.push({id: post.id, status: 'deleted'});
        skipped++;
        continue;
      }
      const row = {id: post.id, tags: post.tags, rating: post.rating};
      for (const field of ['created_at','score','width','height','preview_width','preview_height','jpeg_width','jpeg_height']) {
        if (Number.isSafeInteger(post[field])) row[field] = post[field];
      }
      for (const field of ['preview_url','sample_url','jpeg_url','file_url']) row[field] = image(post[field]);
      if (!row.preview_url && !row.sample_url && !row.jpeg_url && !row.file_url) {
        rows.push({id: post.id, status: 'deleted'});
        skipped++;
        continue;
      }
      usable++;
      rows.push(row);
    }
    if (skipped && !usable) return null;
    return JSON.stringify(rows);
    """#

  static func script(source: String, detail: Bool) -> String {
    guard source == "iwara" || (source == "hentaihaven" && !detail) else { return "return null" }
    return """
      const detail=\(detail), iwara=\(source == "iwara");
      """ + "\n" + fields
  }

  private static let fields = #"""
    if (location.href!==expected || document.readyState!=='complete' ||
        !['application/json','text/plain'].includes(document.contentType) ||
        document.querySelector('form,input,iframe,script')) return null;
    const raw=document.body?.innerText;
    if (!raw || raw.length>2097152) return null;
    let data;
    try { data=JSON.parse(raw); } catch { return null; }
    const field=(s,n=2048)=>typeof s==='string' && s.length<=n ? s : '';
    const positive=n=>Number.isSafeInteger(n) && n>=0 ? n : undefined;
    if (!iwara) {
      if (!Array.isArray(data?.data) || data.data.length>100) return null;
      const rows=[];
      for (const v of data.data) {
        const slug=field(v?.slug,240), title=field(v?.title?.rendered || v?.title);
        if (!/^[a-z0-9-]+$/.test(slug) || !title) continue;
        const path=field(v.meta?.vraven_remote_thumbnail);
        rows.push({slug,title:{rendered:title},meta:{vraven_remote_thumbnail:/^[a-z0-9_./%-]+$/i.test(path) ? path : ''}});
      }
      return rows.length || !data.data.length ? JSON.stringify({data:rows}) : null;
    }
    function item(v) {
      const id=field(v?.id,32), title=field(v?.title), file=field(v?.file?.id,128);
      if (!/^[a-zA-Z0-9]{8,32}$/.test(id) || !title || !/^[\w-]+$/.test(file) || v.private || v.isPrivate) return null;
      const tags=Array.isArray(v.tags) ? v.tags.slice(0,64).map(t=>({id:field(t?.id,128)})) : [];
      return {id,title,file:{id:file,duration:positive(v.file.duration)},user:{name:field(v.user?.name || v.user?.username,256)},
        createdAt:field(v.createdAt,64),slug:field(v.slug,256),rating:field(v.rating,32),body:field(v.body,8192),tags};
    }
    if (!detail) {
      if (!Array.isArray(data?.results) || data.results.length>100) return null;
      const results=data.results.map(item).filter(Boolean);
      return results.length || !data.results.length ? JSON.stringify({results,count:positive(data.count),limit:positive(data.limit)}) : null;
    }
    const work=item(data);
    if (!work || location.pathname!=='/video/'+work.id) return null;
    let playback=null;
    const file=field(data.fileUrl,4096);
    if (/^https:\/\/files\.iwara\.tv\/file\/[a-zA-Z0-9_-]+(?:\?[^#\s]*)?$/.test(file))
      playback=JSON.stringify({fileUrl:file});
    if (choicesOnly) return playback;
    return JSON.stringify({html:JSON.stringify(work),playback});
    """#
}
