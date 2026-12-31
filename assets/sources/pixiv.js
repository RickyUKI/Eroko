/* Pixiv — illustrations, manga and novels from the website's JSON endpoints. */
(function () {
  'use strict';
  const HOME = 'https://www.pixiv.net';
  const LOGIN = '请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限';
  const PARSE = 'Pixiv 返回的数据无效，请稍后重试';
  const contentOption = {
    key: 'content', label: '作品类型', default: '@setting', values: [
      { value: '@setting', label: '跟随设置' },
      { value: 'manga', label: '漫画' }, { value: 'illust', label: '插画' },
    ],
  };
  const ratingOption = {
    key: 'rating', label: '内容分级', default: 'all', values: [
      { value: 'all', label: '站点默认' }, { value: 'r18', label: 'R-18' },
    ],
  };
  const audienceOption = {
    key: 'audience', label: '作品来源', default: 'all', values: [
      { value: 'all', label: '全部用户' }, { value: 'following', label: '已关注' },
    ],
  };
  const imageOption = {
    key: 'content', label: '作品类型', default: 'all', values: [
      { value: 'all', label: '全部' }, { value: 'illust', label: '插画' }, { value: 'manga', label: '漫画' },
    ],
  };
  const novelKey = /^novel:([1-9]\d{0,11})$/;
  function idValue(value) {
    const id = String(value);
    if (!/^[1-9]\d{0,11}$/.test(id)) throw Park.error('NOT_FOUND', 'Pixiv 作品编号无效');
    return id;
  }
  function pageNumber(value) {
    const page = Number(value === undefined ? 1 : value);
    if (!Number.isSafeInteger(page) || page < 1) throw Park.error('CONFIG', 'Pixiv 筛选参数无效');
    return page;
  }
  function choice(value, values, fallback) {
    const result = value === undefined || value === '' ? fallback : String(value);
    if (!values.includes(result)) throw Park.error('CONFIG', 'Pixiv 筛选参数无效');
    return result;
  }
  function imageUrl(value) {
    try {
      const u = new URL(String(value));
      if (u.protocol === 'https:' && !u.username && !u.password && !u.hash &&
          (!u.port || u.port === '443') && (u.hostname === 'pximg.net' || u.hostname.endsWith('.pximg.net'))) return u.href;
    } catch (_) {}
    throw Park.error('PARSE', PARSE);
  }
  function workType(work) { return Number(work.illustType === undefined ? work.illust_type : work.illustType); }
  function ratingBadge(work) {
    // Ranking's sexual field is a sensitivity level, not the xRestrict enum.
    const tags = Array.isArray(work.tags) ? work.tags : [];
    const rating = work.xRestrict === undefined ? (tags.includes('R-18G') ? 2 : tags.includes('R-18') ? 1 : 0) : Number(work.xRestrict);
    return rating === 2 ? 'R-18G' : rating === 1 ? 'R-18' : undefined;
  }
  function isVisible(work, content) {
    return work && workType(work) === (content === 'manga' ? 1 : 0) && !work.isMasked && !work.is_masked &&
      !(work.isAdContainer) && /^\d+$/.test(String(work.id || work.illust_id || ''));
  }
  function thumbnailList(bucket) {
    if (Array.isArray(bucket)) return bucket;
    if (bucket && typeof bucket === 'object') return Object.values(bucket);
    return [];
  }
  function orderByIds(works, ids) {
    const byId = new Map();
    for (const w of works) {
      const id = String(w?.id || w?.illust_id || '');
      if (id && !byId.has(id)) byId.set(id, w);
    }
    const out = [], used = new Set();
    for (const rawId of ids) {
      const id = String(rawId || '');
      if (id && !used.has(id) && byId.has(id)) {
        used.add(id);
        out.push(byId.get(id));
      }
    }
    for (const [id, w] of byId.entries()) {
      if (!used.has(id)) out.push(w);
    }
    return out;
  }
  function toItem(work, ranking = false) {
    const square = !ranking;
    return {
      id: idValue(work.id || work.illust_id), title: String(work.title || ''), mediaKind: 'comic',
      subtitle: String(work.userName || work.user_name || ''), cover: imageUrl(work.url),
      authors: [String(work.userName || work.user_name || '')].filter(Boolean),
      coverAspect: square ? 1 : (Number(work.width) && Number(work.height) ? Number(work.width) / Number(work.height) : null),
      pages: Number(work.pageCount || work.illust_page_count) || 0,
      views: ranking ? Number(work.view_count) || 0 : undefined,
      category: workType(work) === 1 ? '漫画' : '插画',
      badge: ratingBadge(work),
      tags: Array.isArray(work.tags) ? work.tags.map(String) : [],
    };
  }
  function novelItem(work) {
    const cover = work.coverUrl || work.url;
    const description = Park.html.strip(String(work.description || '').replace(/<br\s*\/?\s*>/gi, '\n'));
    return {
      id: 'novel:' + idValue(work.id), title: String(work.title || ''), mediaKind: 'novel',
      language: String(work.language || ''), authors: [String(work.userName || '')].filter(Boolean),
      category: '小说', cover: cover ? imageUrl(cover) : '', subtitle: description,
      tags: Array.isArray(work.tags) ? work.tags.map(String) : [],
      uploaded: work.uploadDate || work.createDate || '', badge: ratingBadge(work),
    };
  }
  function novelParagraphs(content) {
    // Pixiv supplies plain text with its own page, heading, ruby and link syntax.
    const paragraphs = content.replace(/\r\n?/g, '\n')
      .replace(/\[newpage\]/gi, '\n\n')
      .replace(/\[chapter:([^\]]+)\]/gi, '\n$1\n')
      .replace(/\[\[rb:([^\]\n]+?)\s*>\s*([^\]\n]+)\]\]/gi, '$1（$2）')
      .replace(/\[\[jumpuri:([^\]\n]+?)\s*>\s*([^\]\n]+)\]\]/gi, '$1 ($2)')
      .replace(/\[(?:uploadedimage|pixivimage|jump):[0-9_-]+\]/gi, '\n')
      .split(/\n+/).map(s => s.trim()).filter(Boolean);
    if (!paragraphs.length) throw Park.error('PARSE', PARSE);
    return paragraphs;
  }
  function pageItems(works, kind) {
    const items = [], seen = new Set();
    for (const w of works) {
      if (!w || w.isAdContainer || w.isMasked || w.is_masked || !/^[1-9]\d{0,11}$/.test(String(w.id))) continue;
      if (kind !== 'novel' && !(kind === 'all' ? [0, 1].includes(workType(w)) : isVisible(w, kind))) continue;
      if (seen.has(String(w.id))) continue;
      seen.add(String(w.id));
      items.push(kind === 'novel' ? novelItem(w) : toItem(w));
    }
    return items;
  }
  function previousIds(cursor, page) {
    if (!cursor && page === 1) return [];
    let ids;
    try { ids = JSON.parse(String(cursor)); } catch (_) { throw Park.error('CONFIG', PARSE); }
    // Older homepage cursors used the manga tab's separate ranking page.
    if (Number.isSafeInteger(ids?.rankPage) && ids.rankPage >= 0 && ids.rankPage <= 10) ids = ids.seen;
    if (!Array.isArray(ids) || ids.length > 2048 ||
        ids.some(id => !/^(?:novel:)?[1-9]\d{0,11}$/.test(String(id)))) throw Park.error('CONFIG', PARSE);
    return ids.map(String);
  }
  Park.register({
    i18n: {
      "zh-Hant": {"Pixiv Cookie 格式无效":"Pixiv Cookie 格式無效","Pixiv 作品编号无效":"Pixiv 作品編號無效","Pixiv 动图暂不支持，请在站点查看":"Pixiv 動圖暫不支援，請在站點查看","Pixiv 筛选参数无效":"Pixiv 篩選參數無效","Pixiv 请求失败，请检查网络后重试":"Pixiv 請求失敗，請檢查網路後重試","Pixiv 账号":"Pixiv 帳號","Pixiv 返回的数据无效，请稍后重试":"Pixiv 傳回的資料無效，請稍後重試","作品类型":"作品類型","内容分级":"內容分級","匹配方式":"比對方式","插画":"插畫","标签完全匹配":"標籤完全比對","标签部分匹配":"標籤部分比對","标题与简介":"標題與簡介","每日":"每日","站点默认":"站點預設","粘贴 Pixiv 的 PHPSESSID 值":"貼上 Pixiv 的 PHPSESSID 值","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"請登入 Pixiv；Cookie 可能已過期，R-18 內容還需在站點開啟顯示權限","默认作品类型":"預設作品類型","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"登入可獲得個人化推薦、按讚與收藏；R-18 內容需開啟顯示權限。Cookie 僅儲存在本機。","作者其他作品":"作者其他作品","原站不支持取消点赞":"原站不支援取消按讚","首页":"首頁","推荐插画":"推薦插畫","推荐漫画":"推薦漫畫","推荐小说":"推薦小說","最新插画·漫画":"最新插畫·漫畫","最新小说":"最新小說","作品来源":"作品來源","全部用户":"全部使用者","已关注":"已追蹤","小说":"小說","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"插畫、漫畫與小說社群，支援個人化推薦、最新作品、排行和搜尋","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"輸入關鍵字或標籤，可篩選插畫、漫畫、小說與 R-18 內容"},
      "ja": {"Pixiv Cookie 格式无效":"Pixiv Cookie の形式が無効です","Pixiv 作品编号无效":"Pixiv の作品 ID が無効です","Pixiv 动图暂不支持，请在站点查看":"Pixiv のうごイラは未対応です。サイトでご覧ください","Pixiv 筛选参数无效":"Pixiv の絞り込み条件が無効です","Pixiv 请求失败，请检查网络后重试":"Pixiv へのリクエストに失敗しました。ネットワークを確認して再試行してください","Pixiv 账号":"Pixiv アカウント","Pixiv 返回的数据无效，请稍后重试":"Pixiv の応答データが無効です。後でもう一度お試しください","作品类型":"作品種別","内容分级":"対象年齢","匹配方式":"一致方式","插画":"イラスト","标签完全匹配":"タグの完全一致","标签部分匹配":"タグの部分一致","标题与简介":"タイトルと説明","每日":"毎日","站点默认":"サイトの既定値","粘贴 Pixiv 的 PHPSESSID 值":"Pixiv の PHPSESSID の値を貼り付け","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"Pixiv にログインしてください。Cookie の期限が切れた可能性があります。R-18 はサイト側でも表示を有効にしてください","默认作品类型":"既定の作品種別","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"ログインすると個別のおすすめ、いいね、ブックマークを利用できます。R-18 は表示設定が必要です。Cookie は端末のみに保存されます。","作者其他作品":"作者の他の作品","原站不支持取消点赞":"このサイトではいいねを取り消せません","首页":"ホーム","推荐插画":"おすすめイラスト","推荐漫画":"おすすめマンガ","推荐小说":"おすすめ小説","最新插画·漫画":"新着イラスト・マンガ","最新小说":"新着小説","作品来源":"作品の範囲","全部用户":"すべてのユーザー","已关注":"フォロー中","小说":"小説","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"イラスト・マンガ・小説のコミュニティ。おすすめ、新着、ランキング、検索に対応","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"キーワードやタグでイラスト、マンガ、小説、R-18作品を絞り込めます"},
      "ko": {"Pixiv Cookie 格式无效":"Pixiv Cookie 형식이 올바르지 않습니다","Pixiv 作品编号无效":"Pixiv 작품 번호가 올바르지 않습니다","Pixiv 动图暂不支持，请在站点查看":"Pixiv 움직이는 일러스트는 아직 지원하지 않습니다. 사이트에서 확인하세요","Pixiv 筛选参数无效":"Pixiv 필터 값이 올바르지 않습니다","Pixiv 请求失败，请检查网络后重试":"Pixiv 요청에 실패했습니다. 네트워크를 확인한 후 다시 시도하세요","Pixiv 账号":"Pixiv 계정","Pixiv 返回的数据无效，请稍后重试":"Pixiv 응답 데이터가 올바르지 않습니다. 나중에 다시 시도하세요","作品类型":"작품 유형","内容分级":"콘텐츠 등급","匹配方式":"검색 방식","插画":"일러스트","标签完全匹配":"태그 완전 일치","标签部分匹配":"태그 부분 일치","标题与简介":"제목과 소개","每日":"매일","站点默认":"사이트 기본값","粘贴 Pixiv 的 PHPSESSID 值":"Pixiv의 PHPSESSID 값을 붙여넣으세요","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"Pixiv에 로그인하세요. Cookie가 만료되었을 수 있으며 R-18 콘텐츠는 사이트에서 표시 권한도 켜야 합니다","默认作品类型":"기본 작품 유형","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"로그인하면 맞춤 추천, 좋아요, 북마크를 이용할 수 있습니다. R-18 표시를 설정에서 켜세요. Cookie는 이 기기에만 저장됩니다.","作者其他作品":"작가의 다른 작품","原站不支持取消点赞":"사이트에서 좋아요 취소를 지원하지 않음","首页":"홈","推荐插画":"추천 일러스트","推荐漫画":"추천 만화","推荐小说":"추천 소설","最新插画·漫画":"최신 일러스트·만화","最新小说":"최신 소설","作品来源":"작품 출처","全部用户":"모든 사용자","已关注":"팔로우 중","小说":"소설","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"일러스트, 만화, 소설 커뮤니티. 개인별 추천, 최신 작품, 랭킹과 검색 지원","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"키워드나 태그로 일러스트, 만화, 소설과 R-18 작품을 검색하세요"},
      "en": {"Pixiv Cookie 格式无效":"Invalid Pixiv cookie format","Pixiv 作品编号无效":"Invalid Pixiv artwork ID","Pixiv 动图暂不支持，请在站点查看":"Pixiv animations are not supported yet. View them on the site","Pixiv 筛选参数无效":"Invalid Pixiv filter parameters","Pixiv 请求失败，请检查网络后重试":"Pixiv request failed. Check your network and try again","Pixiv 账号":"Pixiv account","Pixiv 返回的数据无效，请稍后重试":"Invalid data returned by Pixiv. Try again later","作品类型":"Work type","内容分级":"Content rating","匹配方式":"Match mode","插画":"Illustration","标签完全匹配":"Exact tag match","标签部分匹配":"Partial tag match","标题与简介":"Title and description","每日":"Daily","站点默认":"Site default","粘贴 Pixiv 的 PHPSESSID 值":"Paste the Pixiv PHPSESSID value","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"Sign in to Pixiv. The cookie may have expired; enable R-18 display on the site as well","默认作品类型":"Default work type","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"Sign in for personalized recommendations, likes and bookmarks. Enable R-18 display in your account settings. Cookies stay on this device.","作者其他作品":"More by this creator","原站不支持取消点赞":"The site does not support undoing likes","首页":"Home","推荐插画":"Recommended illustrations","推荐漫画":"Recommended manga","推荐小说":"Recommended novels","最新插画·漫画":"New illustrations & manga","最新小说":"New novels","作品来源":"Show works by","全部用户":"Everyone","已关注":"Following","小说":"Novel","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"Illustrations, manga and novels with personalized recommendations, new works, rankings and search","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"Enter keywords or tags and filter by illustration, manga, novel or R-18"},
      "es": {"Pixiv Cookie 格式无效":"Formato de cookie de Pixiv no válido","Pixiv 作品编号无效":"ID de obra de Pixiv no válido","Pixiv 动图暂不支持，请在站点查看":"Las animaciones de Pixiv aún no son compatibles. Ábrelas en el sitio","Pixiv 筛选参数无效":"Parámetros de filtro de Pixiv no válidos","Pixiv 请求失败，请检查网络后重试":"La solicitud a Pixiv falló. Comprueba la red e inténtalo de nuevo","Pixiv 账号":"Cuenta de Pixiv","Pixiv 返回的数据无效，请稍后重试":"Pixiv devolvió datos no válidos. Inténtalo más tarde","作品类型":"Tipo de obra","内容分级":"Clasificación de contenido","匹配方式":"Modo de coincidencia","插画":"Ilustración","标签完全匹配":"Coincidencia exacta de etiqueta","标签部分匹配":"Coincidencia parcial de etiqueta","标题与简介":"Título y descripción","每日":"Diario","站点默认":"Predeterminado del sitio","粘贴 Pixiv 的 PHPSESSID 值":"Pega el valor PHPSESSID de Pixiv","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"Inicia sesión en Pixiv. La cookie puede haber caducado; activa también la visualización de R-18 en el sitio","默认作品类型":"Tipo de obra predeterminado","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"Inicia sesión para recomendaciones personalizadas, Me gusta y favoritos. Activa R-18 en los ajustes. Las cookies se guardan solo en este dispositivo.","作者其他作品":"Más del autor","原站不支持取消点赞":"El sitio no permite deshacer Me gusta","首页":"Inicio","推荐插画":"Ilustraciones recomendadas","推荐漫画":"Manga recomendado","推荐小说":"Novelas recomendadas","最新插画·漫画":"Nuevas ilustraciones y manga","最新小说":"Novelas nuevas","作品来源":"Obras de","全部用户":"Todos","已关注":"Siguiendo","小说":"Novela","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"Ilustraciones, manga y novelas con recomendaciones personalizadas, novedades, clasificaciones y búsqueda","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"Busca por palabra clave o etiqueta y filtra por ilustraciones, manga, novelas o R-18"},
      "ru": {"Pixiv Cookie 格式无效":"Некорректный формат Cookie Pixiv","Pixiv 作品编号无效":"Некорректный ID произведения Pixiv","Pixiv 动图暂不支持，请在站点查看":"Анимации Pixiv пока не поддерживаются. Смотрите их на сайте","Pixiv 筛选参数无效":"Некорректные параметры фильтра Pixiv","Pixiv 请求失败，请检查网络后重试":"Запрос Pixiv не удался. Проверьте сеть и повторите","Pixiv 账号":"Аккаунт Pixiv","Pixiv 返回的数据无效，请稍后重试":"Pixiv вернул некорректные данные. Повторите позже","作品类型":"Тип произведения","内容分级":"Возрастной рейтинг","匹配方式":"Режим совпадения","插画":"Иллюстрация","标签完全匹配":"Точное совпадение тега","标签部分匹配":"Частичное совпадение тега","标题与简介":"Название и описание","每日":"Ежедневно","站点默认":"По умолчанию на сайте","粘贴 Pixiv 的 PHPSESSID 值":"Вставьте значение PHPSESSID Pixiv","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"Войдите в Pixiv. Возможно, Cookie истёк; для R-18 также разрешите показ на сайте","默认作品类型":"Тип произведений по умолчанию","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"Войдите для персональных рекомендаций, отметок «Нравится» и закладок. Включите показ R-18 в настройках. Cookie хранятся только на устройстве.","作者其他作品":"Другие работы автора","原站不支持取消点赞":"Сайт не поддерживает отмену отметки «Нравится»","首页":"Главная","推荐插画":"Рекомендуемые иллюстрации","推荐漫画":"Рекомендуемая манга","推荐小说":"Рекомендуемые романы","最新插画·漫画":"Новые иллюстрации и манга","最新小说":"Новые романы","作品来源":"Авторы","全部用户":"Все пользователи","已关注":"Подписки","小说":"Роман","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"Иллюстрации, манга и романы с персональными рекомендациями, новинками, рейтингами и поиском","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"Ищите по ключевым словам или тегам, фильтруйте иллюстрации, мангу, романы и R-18"},
      "ar": {"Pixiv Cookie 格式无效":"تنسيق Cookie الخاص بـ Pixiv غير صالح","Pixiv 作品编号无效":"معرّف عمل Pixiv غير صالح","Pixiv 动图暂不支持，请在站点查看":"رسوم Pixiv المتحركة غير مدعومة حالياً. شاهدها في الموقع","Pixiv 筛选参数无效":"معلمات تصفية Pixiv غير صالحة","Pixiv 请求失败，请检查网络后重试":"فشل طلب Pixiv. تحقّق من الشبكة وحاول مجدداً","Pixiv 账号":"حساب Pixiv","Pixiv 返回的数据无效，请稍后重试":"أعاد Pixiv بيانات غير صالحة. حاول لاحقاً","作品类型":"نوع العمل","内容分级":"تصنيف المحتوى","匹配方式":"طريقة المطابقة","插画":"رسوم","标签完全匹配":"مطابقة تامة للوسم","标签部分匹配":"مطابقة جزئية للوسم","标题与简介":"العنوان والوصف","每日":"يومي","站点默认":"الإعداد الافتراضي للموقع","粘贴 Pixiv 的 PHPSESSID 值":"الصق قيمة PHPSESSID من Pixiv","请登录 Pixiv；Cookie 可能已过期，R-18 内容还需在站点开启显示权限":"سجّل الدخول إلى Pixiv. قد تكون صلاحية Cookie انتهت؛ يجب أيضاً تفعيل عرض R-18 في الموقع","默认作品类型":"نوع العمل الافتراضي","登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。":"سجّل الدخول للتوصيات الشخصية والإعجابات والمفضلة. فعّل عرض R-18 في إعدادات الحساب. تُحفظ ملفات Cookie على الجهاز فقط.","作者其他作品":"أعمال أخرى للمبدع","原站不支持取消点赞":"لا يدعم الموقع إلغاء الإعجاب","首页":"الرئيسية","推荐插画":"رسوم مقترحة","推荐漫画":"مانغا مقترحة","推荐小说":"روايات مقترحة","最新插画·漫画":"أحدث الرسوم والمانغا","最新小说":"أحدث الروايات","作品来源":"أعمال من","全部用户":"الجميع","已关注":"المتابَعون","小说":"رواية","插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索":"رسوم ومانغا وروايات مع توصيات مخصصة وأعمال جديدة وترتيب وبحث","输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容":"ابحث بكلمات أو وسوم وصفّ النتائج حسب الرسوم والمانغا والروايات ومحتوى R-18"},
    },
    key: 'pixiv', name: 'Pixiv', version: '0.0.18', minAppVersion: '0.9.2', type: 'comic', category: 'other',
    color: '#0096FA', icon: 'https://www.pixiv.net/favicon.ico',
    description: '插画、漫画与小说社区，支持个性化推荐、最新作品、排行和搜索',
    homepage: HOME, domains: ['pixiv.net'], language: 'multi',
    linkPatterns: ['pixiv\\.net/(?:[a-z]{2}/)?artworks/(\\d+)', 'pixiv\\.net/(?:member_illust|i)\\.php\\?[^#]*?illust_id=(\\d+)', 'pixiv\\.net/i/(\\d+)', 'pixiv\\.net/(?:[a-z]{2}/)?artworks\\?[^#]*?illust_id=(\\d+)'],
    idPattern: '^(?:pixiv)?((?:novel:)?[1-9]\\d{0,11})$', idExample: '150687026',
    // Mobile ranking pages ignore format=json; request the desktop representation.
    network: { vpnHint: true, headers: { Referer: HOME + '/', Accept: 'application/json',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
    } },
    imageHeaders: { Referer: HOME + '/' },
    settings: [{ key: 'content', type: 'select', label: '默认作品类型', default: 'manga', options: [
      { value: 'manga', label: '漫画' }, { value: 'illust', label: '插画' },
    ] }],
    account: {
      type: 'cookies', title: 'Pixiv 账号', required: false,
      hint: '登录可获得个性化推荐、点赞与收藏；R-18 内容需开启显示权限。Cookie 仅保存在本机。',
      loginUrl: 'https://accounts.pixiv.net/login?return_to=https%3A%2F%2Fwww.pixiv.net%2F',
      loginDomains: ['accounts.google.com', 'appleid.apple.com', 'account.apple.com', 'facebook.com', 'api.weibo.com', 'passport.weibo.com', 'passport.weibo.cn', 'login.sina.com.cn', 'x.com'],

      cookieUrl: HOME + '/', requiredCookies: ['PHPSESSID'],
      fields: [{ key: 'PHPSESSID', label: 'PHPSESSID', secret: true, hint: '粘贴 Pixiv 的 PHPSESSID 值' }],
      async login(values) {
        const session = String(values.PHPSESSID || '').trim();
        if (!session) throw Park.error('LOGIN_REQUIRED', LOGIN);
        if (!/^\d+_[A-Za-z0-9_-]+$/.test(session)) throw Park.error('CONFIG', 'Pixiv Cookie 格式无效');
        // Validate the candidate before replacing the current cookie jar.
        const headers = { Cookie: 'PHPSESSID=' + session };
        const extra = await this.request('/ajax/user/extra', { lang: 'zh' }, { auth: true, headers });
        if (!extra || typeof extra.following !== 'number' || !Number.isFinite(extra.following)) throw Park.error('LOGIN_REQUIRED', LOGIN);
        const userId = session.split('_')[0];
        const user = await this.request('/ajax/user/' + userId, { full: 0, lang: 'zh' }, { headers });
        if (!user || String(user.userId) !== userId) throw Park.error('LOGIN_REQUIRED', LOGIN);
        await this.cookies.set(HOME + '/', { PHPSESSID: session });
        this.store.set('account', { id: userId, name: String(user.name || 'Pixiv') });
        await this.store.flush();
        return { name: String(user.name || 'Pixiv') };
      },
      async logout() {
        await this.cookies.clear(HOME + '/');
        this.store.set('account', null);
        await this.store.flush();
      },
      async status() {
        const cookies = await this.cookies.get(HOME + '/');
        if (!/^\d+_[A-Za-z0-9_-]+$/.test(cookies.PHPSESSID || '')) return { loggedIn: false, configured: false, name: '' };
        const account = this.store.get('account') || {};
        try {
          const extra = await this.request('/ajax/user/extra', { lang: 'zh' }, { auth: true });
          if (!extra || typeof extra.following !== 'number' || !Number.isFinite(extra.following)) throw Park.error('LOGIN_REQUIRED', LOGIN);
          return { loggedIn: true, configured: true, name: account.name || 'Pixiv' };
        } catch (e) {
          if (e.code !== 'LOGIN_REQUIRED') throw e;
          return { loggedIn: false, configured: true, name: account.name || '' };
        }
      },
    },
    defaultFeed: 'recommended',
    rankings: [{key:'ranking',label:'排行榜',category:'other',metric:'站内热度',feed:'ranking'}],
    feeds: [
      { key: 'recommended', label: '首页', options: [imageOption, ratingOption] },
      { key: 'recommendedIllust', label: '推荐插画', options: [ratingOption] },
      { key: 'recommendedManga', label: '推荐漫画', options: [ratingOption] },
      { key: 'recommendedNovel', label: '推荐小说', album: false, options: [ratingOption] },
      { key: 'newIllustrations', label: '最新插画·漫画', options: [imageOption, audienceOption, ratingOption] },
      { key: 'newNovels', label: '最新小说', album: false, options: [audienceOption, ratingOption] },
      { key: 'ranking', label: '排行榜', options: [contentOption, ratingOption, {
        key: 'period', label: '周期', default: 'daily', values: [
          { value: 'daily', label: '每日' }, { value: 'weekly', label: '每周' },
        ],
      }] },
    ],
    searchHint: '输入关键词或标签，可筛选插画、漫画、小说与 R-18 内容',
    searchFilters: [{...contentOption, values: [...contentOption.values, {value: 'novel', label: '小说'}]}, ratingOption, {
      key: 'match', label: '匹配方式', default: 's_tag', values: [
        { value: 's_tag', label: '标签部分匹配' }, { value: 's_tag_full', label: '标签完全匹配' },
        { value: 's_tc', label: '标题与简介' },
      ],
    }, { key: 'sort', label: '排序', default: 'date_d', values: [
      { value: 'date_d', label: '新到旧' }, { value: 'date', label: '旧到新' },
    ] }],

    contentOf(options) {
      const selected = options && options.content;
      return choice(!selected || selected === '@setting' ? this.config.content : selected, ['manga', 'illust'], 'manga');
    },
    async requireLogin() {
      const cookies = await this.cookies.get(HOME + '/');
      if (!/^\d+_[A-Za-z0-9_-]+$/.test(cookies.PHPSESSID || '')) throw Park.error('LOGIN_REQUIRED', LOGIN);
      const extra = await this.request('/ajax/user/extra', { lang: 'zh' }, { auth: true });
      if (!extra || typeof extra.following !== 'number' || !Number.isFinite(extra.following)) throw Park.error('LOGIN_REQUIRED', LOGIN);
    },
    async searchSuggestions(keyword) {
      keyword = String(keyword || '').trim();
      if (!keyword) return [];
      const response = await this.http.get(HOME + '/rpc/cps.php', { params: { keyword, lang: 'zh' } });
      if (!response.ok) throw Park.error('HTTP', 'Pixiv 请求失败，请检查网络后重试', { status: response.status });
      let data;
      try { data = JSON.parse(response.body); } catch (_) { throw Park.error('PARSE', PARSE); }
      if (!Array.isArray(data?.candidates)) throw Park.error('PARSE', PARSE);
      return data.candidates.filter(c => typeof c.tag_name === 'string').slice(0, 10)
        .map(c => ({ keyword: c.tag_name, label: c.tag_name, subtitle: c.tag_translation || '' }));
    },
    async request(path, params = {}, { auth = false, headers = {} } = {}) {
      const response = await this.http.get(HOME + path, { params, headers });
      if (response.status === 401 || (auth && [400, 403].includes(response.status))) throw Park.error('LOGIN_REQUIRED', LOGIN);
      if (response.status === 404) throw Park.error('NOT_FOUND', '内容不存在或已被删除');
      if (!response.ok) throw Park.error('HTTP', 'Pixiv 请求失败，请检查网络后重试', { status: response.status });
      let data;
      try { data = JSON.parse(response.body); } catch (_) { throw Park.error('PARSE', PARSE); }
      if (!data || typeof data !== 'object') throw Park.error('PARSE', PARSE);
      if (data.error) {
        if (auth || /login|ログイン|登录|登入|age|年齢|年龄|閲覧|浏览|权限/i.test(String(data.message || ''))) throw Park.error('LOGIN_REQUIRED', LOGIN);
        if (/not found|見つか|不存在|已删除|削除/i.test(String(data.message || ''))) throw Park.error('NOT_FOUND', '内容不存在或已被删除');
        throw Park.error('PARSE', PARSE);
      }
      return path === '/ranking.php' ? data : data.body;
    },
    async recommendedManga(page, cursor, rating) {
      let previous = [], rankPage = 1;
      if (cursor) {
        let saved;
        try { saved = JSON.parse(String(cursor)); } catch (_) { throw Park.error('CONFIG', PARSE); }
        // 旧版游标只有已看编号，保留它以便升级后继续翻页。
        previous = Array.isArray(saved) ? saved : saved?.seen;
        if (!Array.isArray(saved)) rankPage = saved?.rankPage;
        if (!Array.isArray(previous) || previous.length > 2048 ||
            previous.some(id => !/^[1-9]\d{0,11}$/.test(String(id))) ||
            !Number.isSafeInteger(rankPage) || rankPage < 0 || rankPage > 10) throw Park.error('CONFIG', PARSE);
      } else if (page > 1) throw Park.error('CONFIG', PARSE);

      const seen = new Set(previous.map(String)), items = [];
      const add = (work, ranking = false) => {
        const id = String(work?.id || work?.illust_id || '');
        if (seen.has(id) || seen.size >= 2048 || !isVisible(work, 'manga')) return;
        items.push(toItem(work, ranking));
        seen.add(id);
      };
      // 仅补充请求可以降级，取消、登录和站点验证必须交给调用方。
      const optional = error => {
        if (!['NETWORK', 'TIMEOUT', 'HTTP', 'NOT_FOUND', 'PARSE'].includes(error?.code)) throw error;
      };
      if (page === 1 && rating === 'all') {
        try {
          const top = await this.request(
            '/ajax/top/manga',
            { mode: 'all', lang: 'zh' },
            { headers: { Referer: HOME + '/manga' } },
          );
          const rawThumbs = thumbnailList(top?.thumbnails?.illust);
          if (rawThumbs.length) {
            const recIds = Array.isArray(top?.page?.recommend?.ids)
              ? top.page.recommend.ids
              : (Array.isArray(top?.page?.recommend) ? top.page.recommend : []);
            const editorIds = Array.isArray(top?.page?.editorRecommend)
              ? top.page.editorRecommend.map(r => r && r.illustId).filter(Boolean)
              : [];
            const rankIds = Array.isArray(top?.page?.ranking?.items)
              ? top.page.ranking.items.map(r => r && r.id).filter(Boolean)
              : [];
            for (const work of orderByIds(rawThumbs, [...recIds, ...editorIds, ...rankIds])) {
              add(work);
              if (items.length >= 24) break;
            }
          }
        } catch (error) { optional(error); }
      }
      const auth = rating === 'r18';
      let exhausted = false;
      for (let batch = 0; batch < 2 && items.length < 18 && seen.size < 2048; batch++) {
        try {
          const data = await this.request('/ajax/illust/discovery', { mode: rating, limit: 60, lang: 'zh' }, { auth });
          if (!Array.isArray(data?.illusts)) throw Park.error('PARSE', PARSE);
          const before = items.length;
          for (const work of data.illusts) {
            add(work);
            if (items.length >= 24) break;
          }
          if (items.length === before) { exhausted = true; break; }
        } catch (error) {
          if (!items.length) throw error;
          optional(error);
          break;
        }
      }
      if (items.length < 18 && rankPage && seen.size < 2048) {
        try {
          const data = await this.request('/ranking.php',
            { mode: auth ? 'daily_r18' : 'daily', content: 'manga', format: 'json', p: rankPage }, { auth });
          if (!Array.isArray(data?.contents)) throw Park.error('PARSE', PARSE);
          // 未读完的榜单页下次继续取，由 seen 去重，避免跳过页尾。
          let offset = 0;
          while (offset < data.contents.length && items.length < 24) add(data.contents[offset++], true);
          if (offset === data.contents.length) {
            rankPage = Number(data.next) > rankPage && rankPage < 10 ? rankPage + 1 : 0;
          }
        } catch (error) {
          if (!items.length) throw error;
          optional(error);
        }
      }
      const hasNext = items.length > 0 && seen.size < 2048 && (!exhausted || rankPage > 0);
      return { items, page, hasNext, cursor: hasNext ? JSON.stringify({seen: [...seen], rankPage}) : null };
    },
    async discovery(kind, page, cursor, rating) {
      // Discovery returns fresh batches, not numbered pages. Stop when the site
      // repeats a batch. A novel and an artwork may have the same numeric ID.
      const seen = new Set(previousIds(cursor, page));
      const items = [], auth = rating === 'r18';
      const kinds = kind === 'all' ? ['illust', 'novel'] : [kind];
      if (kind === 'all' && page === 1 && !auth) kinds.push('manga');
      const batches = await Park.utils.mapLimit(kinds, 3, async type => {
        try {
          if (type === 'manga') {
            const top = await this.request('/ajax/top/manga', {mode: 'all', lang: 'zh'},
              {headers: {Referer: HOME + '/manga'}});
            // The manga homepage already contains both recommendation and
            // ranking thumbnails. Reuse two ranked entries without another call.
            const rec = top?.page?.recommend;
            const suggested = Array.isArray(rec?.ids) ? rec.ids : Array.isArray(rec) ? rec : [];
            const ranked = top?.page?.ranking?.items;
            const popular = Array.isArray(ranked) ? ranked.slice(0, 2).map(r => r?.id) : [];
            const ids = [...suggested.slice(0, 2), ...popular, ...suggested.slice(2)];
            return pageItems(orderByIds(thumbnailList(top?.thumbnails?.illust), ids), 'manga');
          }
          const data = await this.request('/ajax/' + type + '/discovery',
            {mode: rating, limit: 60, lang: 'zh'}, {auth});
          const works = data?.[type + 's'];
          if (!Array.isArray(works)) throw Park.error('PARSE', PARSE);
          return pageItems(works, type === 'illust' && kind === 'all' ? 'all' : type);
        } catch (error) {
          if (kind !== 'all' || !['HTTP','NETWORK','NOT_FOUND','TIMEOUT','PARSE'].includes(error?.code)) throw error;
          return {error};
        }
      });
      const available = batches.filter(Array.isArray);
      if (!available.some(b => b.length) && batches.some(b => b.error)) throw batches.find(b => b.error).error;
      const limit = kind === 'all' ? 30 : 60;
      for (let i = 0; i < limit && available.some(batch => i < batch.length); i++) {
        for (const batch of available) {
          const item = batch[i];
          if (!item || seen.has(item.id)) continue;
          if (seen.size >= 2048 || items.length >= limit) break;
          seen.add(item.id);
          items.push(item);
        }
        if (seen.size >= 2048 || items.length >= limit) break;
      }
      const hasNext = items.length > 0 && seen.size < 2048;
      return {items, page, hasNext, cursor: hasNext ? JSON.stringify([...seen]) : null};
    },
    async newest(kind, page, cursor, rating, audience) {
      await this.requireLogin();
      if (audience === 'following') {
        const type = kind === 'novel' ? 'novel' : 'illust';
        const data = await this.request('/ajax/follow_latest/' + type,
          {p: page, mode: rating, lang: 'zh'}, {auth: true});
        const ids = data?.page?.ids;
        const works = data?.thumbnails?.[type];
        if (!Array.isArray(ids) || !Array.isArray(works)) throw Park.error('PARSE', PARSE);
        const included = new Set(ids.map(String));
        const ordered = orderByIds(works.filter(w => included.has(String(w?.id))), ids);
        const hasNext = ids.length > 0 && data.page.hasNext !== false;
        return {items: pageItems(ordered, kind), page, hasNext};
      }
      // Illustration and manga IDs share one sequence. Only emit their common
      // time range so that the next request can safely continue below one ID.
      let lastId = '0';
      if (cursor && /^[1-9]\d{0,11}$/.test(String(cursor))) lastId = String(cursor);
      else if (cursor) throw Park.error('CONFIG', PARSE);
      else if (page > 1) throw Park.error('CONFIG', PARSE);
      const types = kind === 'all' ? ['illust', 'manga'] : [kind];
      const batches = await Park.utils.mapLimit(types, 2, async type => {
        const novel = type === 'novel';
        const params = {lastId, limit: 20, r18: String(rating === 'r18'), lang: 'zh'};
        if (!novel) params.type = type;
        const data = await this.request(novel ? '/ajax/novel/new' : '/ajax/illust/new', params, {auth: true});
        const works = novel ? data?.novels : data?.illusts;
        if (!Array.isArray(works)) throw Park.error('PARSE', PARSE);
        const rows = works.filter(w => /^[1-9]\d{0,11}$/.test(String(w?.id)) && (!Number(lastId) || Number(w.id) < Number(lastId)));
        const next = rows.length && data.hasNext !== false ? Math.min(...rows.map(w => Number(w.id))) : 0;
        return {rows, next};
      });
      const boundary = Math.max(...batches.map(b => b.next));
      const rows = batches.flatMap(b => b.rows).filter(w => Number(w.id) >= boundary)
        .sort((a, b) => Number(b.id) - Number(a.id));
      return {items: pageItems(rows, kind), page, hasNext: boundary > 0, cursor: boundary ? String(boundary) : null};
    },
    async feed(key, req = {}) {
      const page = pageNumber(req.page), options = req.options || {};
      const rating = choice(options.rating, ['all', 'r18'], 'all');
      // The previous recommended tab saved @setting or an explicit artwork type.
      const selected = () => choice(options.content === '@setting' ? undefined : options.content,
        ['all', 'illust', 'manga'], 'all');
      if (key === 'newIllustrations' || key === 'newNovels') {
        return this.newest(key === 'newNovels' ? 'novel' : selected(), page, req.cursor, rating,
          choice(options.audience, ['all', 'following'], 'all'));
      }
      if (['recommended', 'recommendedManga', 'recommendedIllust', 'recommendedNovel'].includes(key)) {
        const content = key === 'recommended' ? selected()
          : key === 'recommendedManga' ? 'manga' : key === 'recommendedNovel' ? 'novel' : 'illust';
        if (rating === 'r18') await this.requireLogin();
        if (content === 'manga') return this.recommendedManga(page, req.cursor, rating);
        return this.discovery(content, page, req.cursor, rating);
      }
      if (key !== 'ranking') throw Park.error('CONFIG', 'Pixiv 筛选参数无效');
      const content = this.contentOf(options);
      if (rating === 'r18') await this.requireLogin();
      const period = choice(options.period, ['daily', 'weekly'], 'daily');
      const params = { mode: period + (rating === 'r18' ? '_r18' : ''), content: content === 'manga' ? 'manga' : 'illust', format: 'json', p: page };
      if (req.cursor) {
        const cursor = /^(\d{8}):([1-9]\d*)$/.exec(String(req.cursor));
        if (!cursor || Number(cursor[2]) !== page) throw Park.error('CONFIG', 'Pixiv 筛选参数无效');
        params.date = cursor[1];
      }
      const data = await this.request('/ranking.php', params, { auth: rating === 'r18' });
      if (!data || !Array.isArray(data.contents)) throw Park.error('PARSE', PARSE);
      const items = data.contents.filter(w => isVisible(w, content)).map(w => toItem(w, true));
      const hasNext = Number(data.next) > page;
      const date = String(data.date || '');
      if (!/^\d{8}$/.test(date)) throw Park.error('PARSE', PARSE);
      return { items, page, hasNext, cursor: hasNext ? date + ':' + (page + 1) : null };
    },
    async search(req = {}) {
      const page = pageNumber(req.page), filters = req.filters || {};
      const keyword = String(req.keyword || '').trim();
      if (!keyword) return { items: [], page, hasNext: false };
      const content = filters.content === 'novel' ? 'novel' : this.contentOf(filters);
      const rating = choice(filters.rating, ['all', 'r18'], 'all');
      if (rating === 'r18') await this.requireLogin();
      const params = { word: keyword, order: choice(filters.sort, ['date_d', 'date'], 'date_d'), mode: rating,
        p: page, s_mode: choice(filters.match, ['s_tag', 's_tag_full', 's_tc'], 's_tag'), type: content, lang: 'zh' };
      const endpoint = {manga: 'manga', illust: 'illustrations', novel: 'novels'}[content];
      if (content === 'novel') delete params.type;
      const data = await this.request('/ajax/search/' + endpoint + '/' + encodeURIComponent(keyword), params, { auth: rating === 'r18' });
      const list = data && data[content];
      if (!list || !Array.isArray(list.data) || !Number.isSafeInteger(Number(list.lastPage)) || Number(list.lastPage) < 0) throw Park.error('PARSE', PARSE);
      return { items: pageItems(list.data, content), page,
        total: Number(list.total) || 0, totalPages: Number(list.lastPage), hasNext: page < Number(list.lastPage) };
    },
    async artwork(id) {
      const key = idValue(id);
      const data = await this.request('/ajax/illust/' + key, { lang: 'zh' });
      if (!data || String(data.id) !== key) throw Park.error('PARSE', PARSE);
      if (![0, 1].includes(Number(data.illustType))) throw Park.error('UNSUPPORTED', 'Pixiv 动图暂不支持，请在站点查看');
      if (data.isMasked || !data.urls || !data.urls.original) throw Park.error('LOGIN_REQUIRED', LOGIN);
      if (data.isLoginOnly || Number(data.xRestrict) > 0) await this.requireLogin();
      return data;
    },
    async novel(id) {
      const match = novelKey.exec(String(id));
      if (!match) throw Park.error('NOT_FOUND', 'Pixiv 作品编号无效');
      const data = await this.request('/ajax/novel/' + match[1], {lang: 'zh'});
      if (!data || String(data.id) !== match[1]) throw Park.error('PARSE', PARSE);
      if (data.isMasked || data.isPreview || data.isRestricted) throw Park.error('LOGIN_REQUIRED', LOGIN);
      if (data.isLoginOnly || Number(data.xRestrict) > 0) await this.requireLogin();
      if (typeof data.content !== 'string' || !data.content.trim()) throw Park.error('LOGIN_REQUIRED', LOGIN);
      return data;
    },
    async textChapter(id, chapterId) {
      if (chapterId && chapterId !== '_' && chapterId !== id) throw Park.error('NOT_FOUND', 'Pixiv 作品编号无效');
      const data = await this.novel(id);
      return {title: String(data.title || ''), paragraphs: novelParagraphs(data.content)};
    },
    async related(id, req = {}) {
      if (novelKey.test(id)) return {items: [], page: pageNumber(req.page), hasNext: false};
      id = idValue(id);
      const page = pageNumber(req.page);
      let data, remaining;
      if (page === 1) {
        data = await this.request('/ajax/illust/' + id + '/recommend/init', { limit: 18, lang: 'zh' });
        if (!data || !Array.isArray(data.nextIds)) throw Park.error('PARSE', PARSE);
        remaining = [...new Set(data.nextIds.map(idValue))];
      } else {
        try { remaining = JSON.parse(String(req.cursor)); } catch (_) { throw Park.error('CONFIG', PARSE); }
        if (!Array.isArray(remaining) || !remaining.length || remaining.length > 10000) throw Park.error('CONFIG', PARSE);
        remaining = remaining.map(idValue);
        const ids = remaining.slice(0, 18);
        data = await this.request('/ajax/illust/recommend/illusts?'+ids.map(value => 'illust_ids%5B%5D='+value).join('&'), { lang: 'zh' });
        remaining = remaining.slice(ids.length);
      }
      if (!data || !Array.isArray(data.illusts)) throw Park.error('PARSE', PARSE);
      const works = data.illusts.filter(w => [0, 1].includes(workType(w)) && !w.isMasked && String(w.id) !== id);
      const seen = new Set([id, ...works.map(w => String(w.id))]);
      remaining = remaining.filter(value => !seen.has(value));
      return {items: works.map(w => toItem(w)), page, hasNext: remaining.length > 0,
        cursor: remaining.length ? JSON.stringify(remaining) : null};
    },
    async interaction(id, req = {}) {
      if (novelKey.test(id)) {
        if (req.value !== undefined) throw Park.error('UNSUPPORTED', '原站互动数据无效');
        return [];
      }
      id = idValue(id);
      await this.requireLogin();
      let data = await this.artwork(id);
      if (req.value !== undefined) {
        if (!['like', 'favorite'].includes(req.type) || typeof req.value !== 'boolean') throw Park.error('CONFIG', '原站互动数据无效');
        if (req.type === 'like' && !req.value) throw Park.error('UNSUPPORTED', '原站不支持取消点赞');
        const current = req.type === 'like' ? data.likeData === true : !!data.bookmarkData;
        if (current !== req.value) {
          const page = await this.http.get(HOME + '/artworks/' + id);
          if (!page.ok) throw Park.error('LOGIN_REQUIRED', LOGIN);
          const node = Park.html.parse(page.body).querySelector('meta[name="global-data"], meta[id="meta-global-data"]');
          let token;
          try { token = JSON.parse(node && node.getAttribute('content')).token; } catch (_) {}
          if (typeof token !== 'string' || !token) throw Park.error('LOGIN_REQUIRED', LOGIN);
          const path = req.type === 'like' ? '/ajax/illusts/like' : req.value ? '/ajax/illusts/bookmarks/add' : '/ajax/illusts/bookmarks/delete';
          const json = req.type === 'like' ? {illust_id: id} : req.value ? {illust_id: id, restrict: 0, comment: '', tags: []} : {bookmarkIds: [String(data.bookmarkData.id)]};
          const res = await this.http.post(HOME + path, {json, headers: {'x-csrf-token': token, Referer: HOME + '/artworks/' + id}});
          if ([401, 403].includes(res.status)) throw Park.error('LOGIN_REQUIRED', LOGIN);
          let result; try { result = res.json(); } catch (_) { throw Park.error('PARSE', PARSE); }
          if (!res.ok || result.error) throw Park.error('AUTH', '原站操作未成功，请重试');
          data = await this.artwork(id);
          if ((req.type === 'like' ? data.likeData === true : !!data.bookmarkData) !== req.value) throw Park.error('AUTH', '原站操作未成功，请重试');
        }
      }
      if (typeof data.likeData !== 'boolean') throw Park.error('PARSE', '原站互动数据无效');
      return [{type: 'like', value: data.likeData, canUnset: false}, {type: 'favorite', value: !!data.bookmarkData}];
    },
    async comments(value, req = {}) {
      if (novelKey.test(value)) return {items: [], hasNext: false};
      const id = idValue(value), page = pageNumber(req.page);
      const parentId = req.parentId ? idValue(req.parentId) : null;
      const data = await this.request('/ajax/illusts/comments/' + (parentId ? 'replies' : 'roots'), parentId
        ? {comment_id: parentId, page} : {illust_id: id, offset: (page - 1) * 10, limit: 10});
      if (!Array.isArray(data.comments) || typeof data.hasNext !== 'boolean') throw Park.error('PARSE', '评论数据无效');
      const items = data.comments.map(c => {
        if (!c.id) throw Park.error('PARSE', '评论数据无效');
        const body = Park.comments.text(c.comment || '');
        if (c.stampId) {
          const stamp = c.stampLink || (/^\d+$/.test(String(c.stampId)) ? 'https://s.pximg.net/common/images/stamp/generated-stamps/' + c.stampId + '_s.jpg' : '');
          if (stamp) body.push(...Park.comments.html('<img src="' + String(stamp).replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;') + '">', HOME));
        }
        return {id: String(c.id), author: {name: String(c.userName || ''), avatar: c.img,
          url: /^\d+$/.test(String(c.userId)) ? HOME + '/users/' + c.userId : undefined}, body,
          date: c.commentDate, parentId: parentId || c.commentParentId || undefined,
          replyCount: c.hasReplies ? 1 : 0, repliesAvailable: !!c.hasReplies};
      }).filter(c => c.body.length);
      return {items, hasNext: data.hasNext};
    },
    async detail(id) {
      if (novelKey.test(id)) {
        const data = await this.novel(id);
        const item = novelItem(data);
        const tags = (data.tags?.tags || []).filter(t => t.tag).map(t => ({
          name: String(t.tag), keyword: String(t.tag), filters: {match: 's_tag_full', content: 'novel'},
        }));
        return {
          ...item, url: HOME + '/novel/show.php?id=' + data.id, description: item.subtitle,
          likes: Number(data.likeCount) || 0, views: Number(data.viewCount) || 0,
          tags: [{namespace: 'tag', label: '标签', tags}], chapters: null,
          commentsAvailable: false, relatedAvailable: false, interactionAvailable: false,
        };
      }
      const data = await this.artwork(id);
      const tags = (data.tags && data.tags.tags || []).map(t => ({ name: String(t.tag), keyword: String(t.tag), filters: { match: 's_tag_full' } }));
      return {
        id: String(data.id), title: String(data.title || data.illustTitle || ''),
        cover: imageUrl(data.urls.small || data.urls.regular || data.urls.original),
        coverAspect: Number(data.width) && Number(data.height) ? Number(data.width) / Number(data.height) : null,
        url: HOME + '/artworks/' + data.id, authors: [String(data.userName || '')].filter(Boolean),
        description: Park.html.strip(String(data.description || data.illustComment || '').replace(/<br\s*\/?\s*>/gi, '\n')),
        category: Number(data.illustType) === 1 ? '漫画' : '插画', pages: Number(data.pageCount) || 0,
        likes: Number(data.bookmarkCount) || 0, views: Number(data.viewCount) || 0,
        uploaded: data.uploadDate || data.createDate || '',
        badge: ratingBadge(data),
        relatedSections: [{title: '作者其他作品', items: Object.values(data.userIllusts || {})
          .filter(w => w && [0, 1].includes(workType(w)) && !w.isMasked && String(w.id) !== String(data.id))
          .map(w => toItem(w))}],
        tags: [{ namespace: 'tag', label: '标签', tags }], chapters: null,
      };
    },
    subscription: {
      async media(scope, options={}) {
        // 排行游标包含日期与页号；公共相册不依赖站点私有分页语义。
        let state={};
        if(options.cursor){try{state=JSON.parse(options.cursor);}catch(_){throw Park.error('CONFIG','Pixiv 筛选参数无效');}}
        const result=scope.search
          ?await this.search({...scope.search,page:options.page,cursor:state.token})
          :await this.feed(scope.feed,{page:options.page,cursor:state.token,options:scope.options});
        const works = result.items.filter(item => item.mediaKind !== 'novel');
        let firstError, fatal;
        const rows = await Park.utils.mapLimit(works, 3, async item => {
          if (fatal) return null;
          try {
            const data = await this.artwork(item.id);
            if (fatal) return null;
            const count = Number(data.pageCount);
            if (!Number.isSafeInteger(count) || count < 1) throw Park.error('PARSE', PARSE);
            const images = count === 1 ? [data]
              : await this.request('/ajax/illust/' + idValue(item.id) + '/pages', {lang: 'zh'});
            if (!Array.isArray(images) || images.length !== count) throw Park.error('PARSE', PARSE);
            return {...item, presentation: 'work', date: data.uploadDate || data.createDate || '',
              media: images.map((p, i) => ({id: String(i), type: 'image', url: imageUrl(p?.urls?.original),
                preview: imageUrl(p?.urls?.small || p?.urls?.regular || p?.urls?.original)}))};
          } catch (error) {
            // A removed or unavailable work does not invalidate its neighbors.
            // Network, cancellation, verification and rate-limit failures do.
            if (!['NOT_FOUND', 'UNSUPPORTED', 'LOGIN_REQUIRED', 'PARSE'].includes(error?.code) &&
                !(error?.code === 'HTTP' && [403, 404, 410].includes(error.status))) {
              if (!fatal || error?.code === 'CANCELLED') fatal = error;
              return null;
            }
            if (!firstError || error.code === 'LOGIN_REQUIRED') firstError = error;
            return null;
          }
        });
        if (fatal) throw fatal;
        const items = rows.filter(Boolean);
        if (!items.length && firstError) throw firstError;
        const hasNext=result.hasNext;
        return {...result,items,hasNext,cursor:hasNext?JSON.stringify({page:Number(options.page)||1,token:result.cursor}):null};
      },
    },
    async chapter(id) {
      const data = await this.artwork(id);
      const images = await this.request('/ajax/illust/' + idValue(id) + '/pages', { lang: 'zh' });
      if (!Array.isArray(images) || !images.length || images.length !== Number(data.pageCount)) throw Park.error('PARSE', PARSE);
      return { pages: images.map(p => ({ url: imageUrl(p.urls && p.urls.original), width: Number(p.width) || 0, height: Number(p.height) || 0 })) };
    },
  });
})();

// 更新订阅维度由本站插件声明，保留原有浏览入口。
Park.enableUpdateSubscriptions(Park.__pending, {"dimensions":[{"key":"search","label":"搜索关键词","hint":"输入作品、作者或话题关键词"},{"key":"filter","label":"标签或作者筛选","hint":"从详情页标签菜单添加"}]});
