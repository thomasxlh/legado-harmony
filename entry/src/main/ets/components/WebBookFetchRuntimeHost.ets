import { webview } from '@kit.ArkWeb';
import { WebBookFetchRuntime } from '../core/book/WebBookFetchRuntime';
import { WebRuntimeAvailability } from '../utils/WebRuntimeAvailability';

/** 1x1 透明 GIF：被拦截的图片请求返回它而不是空体，保证 <img> 正常 load 完成，
 *  页面 onerror 重试逻辑不会触发，DOM 快照稳定性判定不受干扰。 */
const EMPTY_GIF_BYTES: Uint8Array = new Uint8Array([
  0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
  0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x00,
  0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02,
  0x44, 0x01, 0x00, 0x3B
]);

/** 命中即拦截的统计/广告/追踪域名片段（脚本、信标、iframe 一律短路）。 */
const TRACKER_HOST_FRAGMENTS: string[] = [
  'google-analytics.com', 'googletagmanager.com', 'googlesyndication.com',
  'doubleclick.net', 'googleadservices.com', 'adservice.google.com',
  'hm.baidu.com', 'cnzz.com', 'umeng.com', 'hotjar.com', 'sentry.io'
];

/** 隐藏抓取 WebView 只需要最终 HTML（outerHTML 提取），图片/字体/媒体子资源纯属拖慢整页
 *  load（漫画章节页一页可挂 50+ 张图，占 2.5-7s 的大头）。在 onInterceptRequest 里短路这些
 *  请求后，onPageEnd 只等 HTML/CSS/JS，单页抓取从 ~2.5s 降到 ~1s 量级。
 *  规则提取读的是 DOM 属性（如 amp-img@src），不依赖图片真实加载完成。 */
@Component
export struct WebBookFetchRuntimeHost {
  private controller: webview.WebviewController = new webview.WebviewController();
  private readonly webRuntimeAvailable: boolean = WebRuntimeAvailability.isAvailable();
  private attachRetryId: number = -1;
  private disappearing: boolean = false;

  aboutToAppear(): void {
    this.disappearing = false;
    if (this.webRuntimeAvailable) {
      this.scheduleAttachFallback(0);
    }
  }

  aboutToDisappear(): void {
    this.disappearing = true;
    if (this.attachRetryId >= 0) clearTimeout(this.attachRetryId);
    this.attachRetryId = -1;
    WebBookFetchRuntime.get().detach(this.controller);
  }

  private attachRuntime(): void {
    if (this.disappearing) return;
    if (this.attachRetryId >= 0) clearTimeout(this.attachRetryId);
    this.attachRetryId = -1;
    WebBookFetchRuntime.get().attach(this.controller);
  }

  private scheduleAttachFallback(attempt: number): void {
    if (this.disappearing) return;
    this.attachRetryId = setTimeout((): void => {
      if (this.disappearing) return;
      try {
        // A successful getWebId proves the controller is associated with a Web component. On
        // some routed/hidden Web nodes ArkWeb omits onControllerAttached, so use this as fallback.
        this.controller.getWebId();
        this.attachRuntime();
        return;
      } catch (_) {}
      if (attempt < 100) this.scheduleAttachFallback(attempt + 1);
    }, attempt === 0 ? 0 : 100);
  }

  private isTrackerUrl(url: string): boolean {
    const lower = url.toLowerCase();
    for (const fragment of TRACKER_HOST_FRAGMENTS) {
      if (lower.indexOf(fragment) >= 0) return true;
    }
    return false;
  }

  private buildBlockedResponse(request: WebResourceRequest): WebResourceResponse | null {
    const url = request.getRequestUrl();
    if (!url || !/^https?:\/\//i.test(url)) return null;
    // 主文档导航永不拦截：拦掉它等于抓取失败。
    if (request.isMainFrame()) return null;
    const isImage = /\.(jpe?g|png|gif|webp|bmp|avif|svg|ico)([?#]|$)/i.test(url);
    const isFontOrMedia = /\.(woff2?|ttf|otf|eot|mp4|webm|m3u8|mpd|ts|mp3|m4a)([?#]|$)/i.test(url);
    const isTracker = this.isTrackerUrl(url);
    if (!isImage && !isFontOrMedia && !isTracker) return null;
    const response = new WebResourceResponse();
    if (isImage) {
      response.setResponseData(EMPTY_GIF_BYTES.buffer);
      response.setResponseMimeType('image/gif');
    } else {
      response.setResponseData('');
      response.setResponseMimeType('text/plain');
    }
    response.setResponseEncoding('utf-8');
    response.setResponseCode(200);
    response.setReasonMessage('OK');
    response.setResponseHeader([{ headerKey: 'Cache-Control', headerValue: 'no-store' }]);
    return response;
  }

  build() {
    if (this.webRuntimeAvailable) {
      Web({ src: 'about:blank', controller: this.controller })
        .width(1)
        .height(1)
        .opacity(0.01)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .mixedMode(MixedMode.All)
        .onlineImageAccess(true)
        .onControllerAttached((): void => { this.attachRuntime(); })
        .onPageBegin((): void => { WebBookFetchRuntime.get().onPageBegin(this.controller); })
        .onPageEnd((): void => { WebBookFetchRuntime.get().onPageEnd(this.controller); })
        .onInterceptRequest((event?: OnInterceptRequestEvent): WebResourceResponse | null => {
          if (!event?.request) return null;
          return this.buildBlockedResponse(event.request);
        })
    }
  }
}
