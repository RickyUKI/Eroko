(function(){
 'use strict';
 const HOME='https://myfans.jp',BASE='https://api.myfans.jp/api';
 function normalize(input){let s=String(input||'').trim();if(/^https?:\/\//i.test(s)){const u=new URL(s);if(u.protocol!=='https:'||!['myfans.jp','www.myfans.jp'].includes(u.hostname)||u.username||u.password)throw Park.error('CONFIG','订阅目标无效');const p=u.pathname.split('/').filter(Boolean);if(p.length!==1)throw Park.error('CONFIG','订阅目标无效');s=p[0];}s=s.replace(/^@/,'');if(!/^[a-zA-Z0-9_-]{1,64}$/.test(s))throw Park.error('CONFIG','订阅目标无效');return {id:s,label:s};}
 // 官网 General=全年龄、Woman=一般成人；统一应用到列表、搜索和详情。
 async function api(source,path,params) {
   const r=await source.http.get(BASE+path,{params:{...params,sexual_orientation:'woman'},
     headers:{'Content-Type':'application/json','google-ga-data':'event328','x-vercel-env':'production',
       'X-Mf-Locale':'ja',Origin:HOME,Referer:HOME+'/'}});
   if(r.status===404)throw Park.error('NOT_FOUND','内容不存在或已被删除');
   if(r.status===401)throw Park.error('LOGIN_REQUIRED','这个站点需要登录后才能浏览');
   if(r.status===403)throw Park.error('BLOCKED','访问受限，请在原站检查权限');
   if(!r.ok)throw Park.error('HTTP','站点加载失败，请重试',{status:r.status});
   return r.json();
 }
 const postIdPattern=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
 function comment(row,workId,parentId){
   if(!postIdPattern.test(String(row?.id||''))||typeof row.body!=='string')throw Park.error('PARSE','站点接口已变化，请稍后重试');
   const user=row.user||{},replyCount=Math.max(0,Number(row.replies_count)||0);
   return {id:workId+'/'+row.id,author:{name:typeof user.name==='string'?user.name:'',
     avatar:Park.comments.url(user.avatar_url,HOME)||undefined,
     url:/^[a-zA-Z0-9_-]{1,64}$/.test(user.username||'')?HOME+'/'+user.username:undefined},
     body:Park.comments.text(row.body),date:row.created_at||undefined,
     likes:Number.isFinite(row.likes_count)?Math.max(0,row.likes_count):undefined,
     parentId:parentId||undefined,replyCount,repliesAvailable:!parentId&&replyCount>0};
 }
 function mediaUrl(value) {
   if(typeof value!=='string'||!/^https:\/\//i.test(value))return '';
   const u=Park.url.parse(value);
   return u&&u.pathname!=='/'?u.href:'';
 }
 async function postData(source,id) {
   if(typeof id!=='string'||!postIdPattern.test(id))throw Park.error('CONFIG','作品编号无效');
   const row=await api(source,'/v2/posts/'+encodeURIComponent(id));
   if(row?.id!==id||typeof row.visible!=='boolean'||
      (row.images!=null&&!Array.isArray(row.images))||
      (row.videos!=null&&(typeof row.videos!=='object'||Array.isArray(row.videos)))||
      (row.body!=null&&typeof row.body!=='string')) {
     throw Park.error('PARSE','站点接口已变化，请稍后重试');
   }
   return row;
 }
 function post(p) {
   const visible=p.visible===true, poster=mediaUrl(p.thumbnail_url);
   const media=[];
   // 不复用旧列表中的授权。不可见的正文媒体只能使用原站公开的 trial 或缩略图。
   function videos(items,previewOnly) {
     for(const v of Array.isArray(items)?items:[]) {
       const url=mediaUrl(v?.url);
       if(!url)continue;
       media.push({type:'video',url,preview:mediaUrl(v.image_url)||poster,
         format:/\.m3u8$/i.test(new URL(url).pathname)?'hls':'mp4',previewOnly});
     }
   }
   if(visible)videos(p.videos?.main,false);
   if(!media.length)videos(p.videos?.trial,true);
   const hasVideo=media.length>0;
   // 视频帖的 images 是封面。受限图片只传递明确提供的预览，不保留原图地址。
   if(!hasVideo||(visible&&p.kind!=='video')) {
     for(const image of Array.isArray(p.images)?p.images:[]) {
       const preview=mediaUrl(image?.square_thumbnail_url);
       const url=visible?mediaUrl(image?.url):preview;
       if(url)media.push({type:'image',url,preview:preview||url,previewOnly:!visible,blurred:!visible});
     }
   }
   const text=typeof p.body==='string'?p.body:'';
   const title=[p.user?.name,p.user?.username,p.title].find(s=>typeof s==='string'&&s.trim())||String(p.id);
   return {
     id:String(p.id),title,text,presentation:'post',url:HOME+'/posts/'+p.id,
     date:typeof p.published_at==='string'?p.published_at:'',
     locked:!visible&&!hasVideo,media:media.map((m,i)=>({...m,id:String(i)})),
     cover:media[0]?.preview||poster,coverBlurred:!visible&&!hasVideo,
     mediaKind:hasVideo?'video':media.length?'comic':'article'
   };
 }
 async function workPage(source,d,req){
   if(!Array.isArray(d.data))throw Park.error('PARSE','站点接口已变化，请稍后重试');
   const page=Math.max(1,Number(req.page)||1);
   // 排行与推荐接口可能只给摘要；补全真实媒体，不能拿封面冒充写真。
   const posts=await Park.utils.mapLimit(d.data,3,async p=>{
     if(Array.isArray(p.images)||(p.videos&&typeof p.videos==='object'))return p;
     const detail=await postData(source,p.id);
     return {...detail,user:detail.user||p.user};
   });
   const items=posts.map(post).map(p=>({...p,subtitle:p.text}));
   const next=d.pagination?.next;
   const hasNext=next!=null||(d.pagination?.next===undefined&&d.data.length===10&&(d.pagination?.total_pages==null||page<d.pagination.total_pages));
   return {items,page,cursor:hasNext?String(next||page+1):null,hasNext};
 }
 Park.register({
  previewContent: true,
 i18n:{"zh-Hant": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "創作者訂閱，公開圖片、影片及影片預覽；會員內容需在原站授權", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "支援在應用程式內查看公開圖片、影片及影片預覽；完整會員內容取決於原站權限。", "精选": "精選"}, "ja": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "クリエイターの購読、公開画像・動画・動画プレビュー。会員向けコンテンツにはサイトの権限が必要です", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "公開画像、動画、動画プレビューをアプリ内で閲覧できます。会員向け完全版の閲覧はサイトの権限によります。", "精选": "ピックアップ"}, "ko": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "크리에이터 구독, 공개 이미지·동영상·미리보기. 회원 콘텐츠는 원본 사이트의 권한이 필요합니다", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "공개 이미지, 동영상 및 동영상 미리보기를 앱 내에서 볼 수 있습니다. 회원 전용 전체 콘텐츠는 원본 사이트의 권한에 따라 달라집니다.", "精选": "엄선"}, "en": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "Creator subscriptions with public images, videos and video previews; member content requires site authorization", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "View public images, videos and video previews in the app. Full member content depends on site permissions.", "精选": "Pickup"}, "es": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "Suscripciones a creadores, imágenes, vídeos y vistas previas públicas; el contenido para miembros requiere autorización del sitio", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "Puedes ver imágenes, vídeos y vistas previas públicas en la aplicación. El contenido completo para miembros depende de los permisos del sitio.", "精选": "Selección"}, "ru": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "Подписки на авторов, общедоступные изображения, видео и предпросмотры; контент для участников требует разрешения сайта", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "Общедоступные изображения, видео и предпросмотры доступны в приложении. Полный контент для участников зависит от прав на сайте.", "精选": "Подборка"}, "ar": {"创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权": "اشتراكات المبدعين والصور والفيديوهات والمعاينات العامة؛ يتطلب محتوى الأعضاء تفويض الموقع", "支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。": "يمكن عرض الصور والفيديوهات والمعاينات العامة داخل التطبيق. يعتمد محتوى الأعضاء الكامل على صلاحيات الموقع.", "精选": "مختارات"}},key:'myfans',name:'myfans.jp',version: '0.0.16', minAppVersion: '0.13.6',postShortVideos:true,type:'comic',category:'other',homepage:HOME,domains:['myfans.jp','api.myfans.jp','mfcdn.jp'],network:{vpnHint:true},media:{mode:'native',scope:'session',origin:HOME},description:'创作者订阅，公开图片、视频及视频预览；会员内容需在原站授权',idExample:'haruni',
  defaultFeed:'ranking',
  feeds:[
   {key:'ranking',label:'排行榜',directory:{option:'category', mode:'shortcut'},options:[
    {key:'category',label:'分类',default:'all',dynamic:true,values:[]},
    {key:'term',label:'周期',default:'daily',values:[{value:'daily',label:'每天'},{value:'weekly',label:'每周'}]},
   ]},
   {key:'recommend',label:'精选'},
  ],
  async categories(){
   if(this.categoryCache&&Date.now()-this.categoryCache.time<300000)return this.categoryCache.values;
   const data=await api(this,'/genres');
   if(!Array.isArray(data))throw Park.error('PARSE','分类列表解析失败');
   const values=[{value:'all',label:'全部'}],seen=new Set(['all']);
   for(const row of data){
    if(!/^f-[a-z0-9-]{1,100}$/.test(row?.key||'')||typeof row.name!=='string'||!row.name.trim()||seen.has(row.key))continue;
    seen.add(row.key);values.push({value:row.key,label:row.name.trim()});
   }
   if(values.length<2||values.length>500)throw Park.error('PARSE','分类列表解析失败');
   this.categoryCache={time:Date.now(),values};return values;
  },
  async filterOptions(req){
   if(req.scope!=='feed'||req.feed!=='ranking'||req.filter!=='category')return [];
   return this.categories();
  },
  rankings:[{key:'ranking',label:'排行榜',category:'other',metric:'站内热度',feed:'ranking'}],
  async detail(id) {
    // 收藏、历史、榜单均可能只传作品编号。始终重新核对原站的可见性。
    const item=post(await postData(this,id));
    const blocks=item.text.trim()?[{type:'text',text:item.text}]:[];
    for(const m of item.media) {
      if(m.type==='video')blocks.push({type:'video',id:m.id,preview:m.preview,previewOnly:m.previewOnly});
      else blocks.push({type:'image',url:m.url,previewOnly:m.previewOnly,blurred:m.blurred});
    }
    if(!blocks.length&&!item.locked)throw Park.error('PARSE','站点接口已变化，请稍后重试');
    return {...item,blocks};
  },
  async videos(id,episodeId='_') {
    if(typeof episodeId!=='string'||!/^(_|0|[1-9]\d{0,8})$/.test(episodeId))throw Park.error('CONFIG','媒体数据无效');
    const item=post(await postData(this,id));
    if(item.locked)throw Park.error('BLOCKED','访问受限，请在原站检查权限');
    const video=item.media.find(m=>m.type==='video'&&(episodeId==='_'||m.id===episodeId));
    if(!video)throw Park.error('UNSUPPORTED','此影片暂无可用播放地址');
    return [{url:video.url,format:video.format,preferred:true}];
  },
  async comments(value,req={}){
   const workId=String(value||''),page=Number(req.cursor||req.page||1);
   if(!postIdPattern.test(workId)||!Number.isInteger(page)||page<1||page>100000||
      !['default',''].includes(req.sort||'default'))throw Park.error('CONFIG','分页参数无效');
   const parentId=String(req.parentId||'');
   if(parentId){
    const parts=parentId.split('/');
    if(parts.length!==2||parts[0]!==workId||!postIdPattern.test(parts[1]))throw Park.error('CONFIG','分页参数无效');
    if(page>1)return {items:[],page,hasNext:false};
    // 官网楼中楼接口直接返回完整数组，不接受主评论的页码分页。
    const rows=await api(this,'/v1/comments/'+encodeURIComponent(parts[1])+'/replies');
    if(!Array.isArray(rows))throw Park.error('PARSE','站点接口已变化，请稍后重试');
    const items=rows.map(row=>comment(row,workId,parentId));
    return {items,page,hasNext:false,total:items.length};
   }
   const data=await api(this,'/v2/posts/'+encodeURIComponent(workId)+'/comments',{page,per_page:20});
   if(!Array.isArray(data?.data)||!data.pagination||Number(data.pagination.current)!==page)
    throw Park.error('PARSE','站点接口已变化，请稍后重试');
   const next=data.pagination.next;
   if(next!=null&&(!Number.isInteger(next)||next<=page))throw Park.error('PARSE','站点接口已变化，请稍后重试');
   const seen=new Set(),items=data.data.map(row=>comment(row,workId)).filter(row=>!seen.has(row.id)&&seen.add(row.id));
   const hasNext=items.length>0&&next!=null;
   return {items,page,hasNext,cursor:hasNext?String(next):undefined};
  },
  async search(req={}){
   const keyword=String(req.keyword||'').trim();
   if(!keyword)return {items:[],page:1,hasNext:false};
   if(Number(req.page)>1&&!req.cursor)throw Park.error('CONFIG','分页参数无效');
   const d=await api(this,'/stream/posts',{query:keyword,sort_key:'publish_start_at',per_page:10,...(req.cursor?{cursor:req.cursor}:{page:1})});
   const result=await workPage(this,d,req);
   const cursor=d.cursor?.next;
   return {...result,cursor,hasNext:!!cursor&&cursor!==req.cursor};
  },
  async feed(key,req={}){
   if(!['recommend','ranking'].includes(key))throw Park.error('CONFIG','分页参数无效');
   const page=Number(req.cursor||req.page||1);
   if(!Number.isInteger(page)||page<1||page>100000)throw Park.error('CONFIG','分页参数无效');
   const term=req.options?.term||'daily';
   if(!['daily','weekly'].includes(term))throw Park.error('CONFIG','分页参数无效');
   const category=String(req.options?.category||'all');
   if(key==='ranking'&&category!=='all'&&!(await this.categories()).some(x=>x.value===category))throw Park.error('CONFIG','分类无效');
   let d;
   if(key==='ranking'&&page===1&&category==='all'){
    // /zh-CN/ranking/posts 默认日榜；只取综合榜，分类榜不能混入总名次。
    const groups=await api(this,'/ranking/posts',{term,all_posts_limit:10});
    const all=Array.isArray(groups)?groups.find(g=>g.genre?.key==='all'):null;
    if(!all||!Array.isArray(all.data))throw Park.error('PARSE','站点接口已变化，请稍后重试');
    d={data:all.data};
   }else{
    // 官网总览的“全部”入口提供同一榜单的后续分页。
    d=await api(this,key==='ranking'?'/ranking/posts/'+encodeURIComponent(category):'/stream/posts/pick',{page,per_page:10,...(key==='ranking'?{term}:{})});
   }
   return workPage(this,d,{page});
  },
  subscription:{hint:'支持应用内查看公开图片、视频及视频预览；完整会员内容取决于原站权限。',normalize,
   async resolve(input){const t=normalize(input),u=await api(this,'/v2/users/show_by_username',{username:t.id});if(!u.id)throw Park.error('NOT_FOUND','内容不存在或已被删除');return {id:t.id,label:u.name||t.label};},
   async posts(input,options){const t=normalize(input),u=await api(this,'/v2/users/show_by_username',{username:t.id});if(!u.id)throw Park.error('NOT_FOUND','内容不存在或已被删除');const page=Number(options?.cursor||1);if(!Number.isInteger(page)||page<1||page>100000)throw Park.error('CONFIG','分页参数无效');const d=await api(this,'/stream/users/'+encodeURIComponent(u.id)+'/posts',{page,per_page:10});return workPage(this,d,{page});},
   async media(scope,options={}){
    if(scope.search)return this.search({...options,...scope.search});
    return scope.target?this.subscription.posts.call(this,scope.target,options):this.feed(scope.feed,{...options,options:scope.options});
   }
  }
 });
})();

// 更新订阅维度由本站插件声明，保留原有浏览入口。
Park.enableUpdateSubscriptions(Park.__pending, {"dimensions":[{"key":"posts","label":"频道或博主","hint":"用户名、频道名或主页链接"},{"key":"search","label":"搜索关键词","hint":"输入作品、作者或话题关键词"}]});
