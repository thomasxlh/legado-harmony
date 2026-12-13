import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BookSource } from '../../model/data/Book';
import { HttpClient } from '../http/HttpClient';
import { ComicImageCacheStore } from './ComicImageCacheStore';
import { ReaderImageMarker } from './ReaderImageMarker';
import { isNetworkAvailable } from '../../utils/NetworkConnectivity';

export class ComicImageSpec {
  url: string = '';
  headers: Record<string, string> = {};
  hasOptions: boolean = false;
}

export class ChapterImageStat {
  total: number = 0;
  done: number = 0;
}

/**
 * Materializes protected comic images as app-owned cache files. Imported rules
 * never receive filesystem access; only bounded HTTP headers and allow-listed
 * symmetric decryption are exposed by this adapter.
 */
export class ComicImagePipeline {
  private static readonly MAX_IMAGE_BYTES: number = 20 * 1024 * 1024;
  private static readonly PREFETCH_CONCURRENCY: number = 3;
  private static readonly PREFETCH_FAILURE_LIMIT: number = 8;
  private static prefetchClient: HttpClient | null = null;
  private static prefetchQueue: string[] = [];
  private static prefetchQueued: Set<string> = new Set<string>();
  private static prefetchInFlight: Set<string> = new Set<string>();
  private static prefetchConsecutiveFailures: number = 0;
  private static prefetchDisabled: boolean = false;
  private static imageKitHosts: Set<string> = new Set<string>();
  /** 章节→图片完整性统计（key = `${bookUrl}#${chapterIndex}`），供目录徽标展示 x/y 进度。 */
  private static chapterStats: Map<string, ChapterImageStat> = new Map();
  /** 待下载 url→关注该 url 的章节 key 集合，下载成功后按章节回填 done。 */
  private static urlChapters: Map<string, Set<string>> = new Map();
  private static statListener: (() => void) | null = null;
  private static statNotifyScheduled: boolean = false;

  static chapterKey(bookUrl: string, chapterIndex: number): string {
    return `${bookUrl}#${chapterIndex}`;
  }

  static getChapterImageStat(key: string): ChapterImageStat | null {
    return this.chapterStats.get(key) || null;
  }

  static setStatListener(listener: (() => void) | null): void {
    this.statListener = listener;
  }

  private static notifyStatChange(): void {
    if (!this.statListener || this.statNotifyScheduled) return;
    this.statNotifyScheduled = true;
    setTimeout((): void => {
      this.statNotifyScheduled = false;
      const listener = this.statListener;
      if (listener) listener();
    }, 400);
  }

  private static noteChapterImageDone(url: string): void {
    const keys = this.urlChapters.get(url);
    this.urlChapters.delete(url);
    if (!keys || keys.size === 0) return;
    for (const key of keys) {
      const stat = this.chapterStats.get(key);
      if (stat) {
        stat.done = Math.min(stat.done + 1, stat.total);
      }
    }
    this.notifyStatChange();
  }

  /**
   * 从章节正文提取 LEGADO_EPUB_IMAGE 标记并后台预取漫画图片到本地缓存。
   * 正文内容本身保持远程 URL 不变，仅图片二进制提前落盘，供渲染层离线解析。
   */
  static queuePrefetchFromContent(content: string, chapterKey: string = ''): void {
    if (!content) return;
    if (!isNetworkAvailable()) {
      console.info('[ComicImagePrefetch] skip: network unavailable');
      return;
    }
    if (content.indexOf(ReaderImageMarker.PREFIX) < 0) {
      console.info(`[ComicImagePrefetch] skip: no markers in content ${content.length}`);
      return;
    }
    const pattern = new RegExp(`${this.escapeRegex(ReaderImageMarker.PREFIX)}([^\\]]+)` +
      `${this.escapeRegex(ReaderImageMarker.SUFFIX)}`, 'g');
    const urls: string[] = [];
    let match: RegExpExecArray | null = null;
    while ((match = pattern.exec(content)) !== null) {
      try {
        const url = decodeURIComponent(match[1]);
        if (ComicImageCacheStore.isHttpUrl(url)) {
          urls.push(url);
        }
      } catch (_) {
      }
    }
    console.info(`[ComicImagePrefetch] extracted urls=${urls.length} from content ${content.length}`);
    this.queuePrefetch(urls, chapterKey);
  }

  static queuePrefetch(urls: string[], chapterKey: string = ''): void {
    if (urls.length === 0 || this.prefetchDisabled) return;
    let stat: ChapterImageStat | null = null;
    if (chapterKey) {
      stat = this.chapterStats.get(chapterKey) || null;
      if (!stat) {
        stat = new ChapterImageStat();
        this.chapterStats.set(chapterKey, stat);
      }
      // 重复提取同一章节时以最新一次为准：done 从 0 重新累计（已落盘的会立即计入 skipCached）。
      stat.total = urls.length;
      stat.done = 0;
    }
    let queued = 0;
    let skipQueued = 0;
    let skipInflight = 0;
    let skipCached = 0;
    let sampleCachedPath = '';
    for (const url of urls) {
      if (this.prefetchQueued.has(url)) {
        skipQueued++;
        if (stat) this.addUrlChapter(url, chapterKey);
        continue;
      }
      if (this.prefetchInFlight.has(url)) {
        skipInflight++;
        if (stat) this.addUrlChapter(url, chapterKey);
        continue;
      }
      const cachedPath = ComicImageCacheStore.getCachedFilePath(url);
      if (cachedPath) {
        skipCached++;
        if (stat) stat.done++;
        if (!sampleCachedPath) sampleCachedPath = cachedPath;
        continue;
      }
      this.prefetchQueued.add(url);
      this.prefetchQueue.push(url);
      if (stat) this.addUrlChapter(url, chapterKey);
      queued++;
    }
    console.info(`[ComicImagePrefetch] queue urls=${urls.length} enqueued=${queued} inflight=${this.prefetchInFlight.size}` +
      ` skip(queued=${skipQueued},inflight=${skipInflight},cached=${skipCached}) sample=${sampleCachedPath}` +
      ` dir=${ComicImageCacheStore.cacheDirectory()}`);
    if (stat) this.notifyStatChange();
    this.drainPrefetch();
  }

  private static addUrlChapter(url: string, chapterKey: string): void {
    let keys = this.urlChapters.get(url);
    if (!keys) {
      keys = new Set<string>();
      this.urlChapters.set(url, keys);
    }
    keys.add(chapterKey);
  }

  private static drainPrefetch(): void {
    while (this.prefetchInFlight.size < this.PREFETCH_CONCURRENCY && this.prefetchQueue.length > 0) {
      const url = this.prefetchQueue.shift() || '';
      this.prefetchQueued.delete(url);
      if (!url || !!ComicImageCacheStore.getCachedFilePath(url)) continue;
      this.prefetchInFlight.add(url);
      const release = (): void => {
        this.prefetchInFlight.delete(url);
        if (this.prefetchQueue.length === 0 && this.prefetchInFlight.size === 0) {
          ComicImageCacheStore.enforceCacheCap();
        }
        this.drainPrefetch();
      };
      this.downloadPrefetch(url).then(release, release);
    }
  }

  private static async downloadPrefetch(url: string): Promise<void> {
    const bytes = await this.fetchImageBytes(url);
    if (!bytes) {
      this.notePrefetchFailure();
      return;
    }
    if (!this.looksLikeImage(bytes)) {
      console.warn(`[ComicImagePrefetch] not image len=${bytes.length} url=${url}`);
      this.notePrefetchFailure();
      return;
    }
    this.prefetchConsecutiveFailures = 0;
    ComicImageCacheStore.writeImageFile(url, bytes, this.imageExtension(bytes, url));
    this.noteChapterImageDone(url);
  }

  /**
   * 图片下载传输策略：原生 Network Kit 优先（快），单 host 首次失败即降级为
   * ImageKit 图片框架栈（部分 CDN 对 netstack 挂死 operation timeout，而图片框架
   * 的网络下载路径可达——与阅读器 Image 组件同栈），会话内记忆。
   */
  private static async fetchImageBytes(url: string): Promise<Uint8Array | null> {
    const host = this.hostOf(url);
    if (host && this.imageKitHosts.has(host)) {
      return await this.fetchImageBytesViaImageKit(url);
    }
    const nativeBytes = await this.fetchImageBytesNative(url, host);
    if (nativeBytes && nativeBytes.length > 0) return nativeBytes;
    if (!host) return null;
    this.imageKitHosts.add(host);
    console.info(`[ComicImagePrefetch] host ${host} degraded to imagekit transport`);
    return await this.fetchImageBytesViaImageKit(url);
  }

  private static async fetchImageBytesNative(url: string, host: string): Promise<Uint8Array | null> {
    if (!this.prefetchClient) {
      this.prefetchClient = new HttpClient(15000);
    }
    try {
      const response = await this.prefetchClient.executeBinary({
        url: url,
        method: 'GET',
        headers: {
          'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8'
        },
        forceHttp1: true,
        connectTimeout: 8000,
        readTimeout: 15000
      }, this.MAX_IMAGE_BYTES);
      if (response.success && response.data.length > 0) return response.data;
      console.warn(`[ComicImagePrefetch] native fail code=${response.statusCode} err=${response.error || ''} host=${host}`);
    } catch (e) {
      console.warn(`[ComicImagePrefetch] native error host=${host}`, e);
    }
    return null;
  }

  /**
   * ImageKit 传输：走图片框架自己的网络下载路径（与 Image 组件同栈，
   * 实测可达 netstack 挂死的 CDN），下载后解码为 PixelMap 再编码回 JPEG 字节。
   */
  private static async fetchImageBytesViaImageKit(url: string): Promise<Uint8Array | null> {
    let source: image.ImageSource | null = null;
    try {
      source = image.createImageSource(url);
      const pixelMap = await this.withTimeout(source.createPixelMap(), 45000);
      try {
        const packer = image.createImagePacker();
        try {
          const data = await this.withTimeout(packer.packToData(pixelMap, { format: 'image/jpeg', quality: 95 }), 30000);
          if (data && data.byteLength > 0) {
            return new Uint8Array(data);
          }
          return null;
        } finally {
          packer.release();
        }
      } finally {
        pixelMap.release();
      }
    } catch (e) {
      console.warn(`[ComicImagePrefetch] imagekit fail url=${url}`, e);
      return null;
    } finally {
      if (source) {
        source.release().catch((): void => {});
      }
    }
  }

  private static async withTimeout<T>(promise: Promise<T>, timeoutMs: number): Promise<T> {
    return await new Promise<T>((resolve, reject) => {
      const timer = setTimeout((): void => reject(new Error(`timeout ${timeoutMs}ms`)), timeoutMs);
      promise.then((value: T): void => {
        clearTimeout(timer);
        resolve(value);
      }, (error: Error): void => {
        clearTimeout(timer);
        reject(error);
      });
    });
  }

  private static hostOf(url: string): string {
    const match = (url || '').match(/^https?:\/\/([^\/:?#]+)/i);
    return match && match[1] ? match[1].toLowerCase() : '';
  }

  /**
   * 连续失败熔断：CDN 不可达/被拦截时避免几百张队列以 90s/张的速度空转数小时。
   * 任一次成功下载即复位；熔断为会话级，进程重启后自动恢复。
   */
  private static notePrefetchFailure(): void {
    this.prefetchConsecutiveFailures++;
    if (this.prefetchConsecutiveFailures >= this.PREFETCH_FAILURE_LIMIT && !this.prefetchDisabled) {
      this.prefetchDisabled = true;
      this.prefetchQueue = [];
      this.prefetchQueued.clear();
      console.warn(`[ComicImagePrefetch] circuit breaker open after ${this.prefetchConsecutiveFailures} consecutive failures, prefetch disabled this session`);
    }
  }

  private static escapeRegex(value: string): string {
    return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  }

  static parse(raw: string): ComicImageSpec {
    const spec = new ComicImageSpec();
    const value = this.decodeEntities(raw || '').trim().replace(/^['"]|['"]$/g, '');
    if (!value) return spec;
    const optionIndex = this.findOptionIndex(value);
    spec.url = (optionIndex >= 0 ? value.substring(0, optionIndex) : value).trim();
    if (optionIndex < 0) return spec;
    const rawOptions = value.substring(optionIndex + 1).trim();
    try {
      const options = JSON.parse(rawOptions) as Record<string, Object>;
      const headerObject = options['headers'];
      if (headerObject && typeof headerObject === 'object' && !Array.isArray(headerObject)) {
        const record = headerObject as Record<string, Object>;
        for (const key in record) {
          const headerValue = String(record[key] || '').trim();
          if (this.allowedHeader(key) && headerValue) spec.headers[key] = headerValue;
        }
      }
      spec.hasOptions = true;
    } catch (_) {
    }
    return spec;
  }

  static async materialize(http: HttpClient, source: BookSource, raw: string): Promise<string> {
    const spec = this.parse(raw);
    if (!/^https?:\/\//i.test(spec.url)) return spec.url || raw;
    const decodeRule = source.contentRule?.imageDecode || '';
    if (!spec.hasOptions && !decodeRule) return spec.url;
    const cacheDir = AppStorage.get<string>('appCacheDir') || '';
    if (!cacheDir) return spec.url;
    const dir = `${cacheDir}/comic_images`;
    this.ensureDir(dir);
    const basePath = `${dir}/${this.hashText(`${source.bookSourceUrl}\n${spec.url}\n${decodeRule}`)}`;
    const existing = this.findExisting(basePath);
    if (existing) return existing;

    const response = await http.executeBinary({
      url: spec.url,
      method: 'GET',
      headers: {
        'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
        ...spec.headers
      },
      connectTimeout: 15000,
      readTimeout: 30000
    }, this.MAX_IMAGE_BYTES);
    if (!response.success || response.data.length === 0) return spec.url;

    let bytes = response.data;
    if (decodeRule && !this.looksLikeImage(bytes)) {
      const decoded = await this.decodeImage(bytes, decodeRule);
      if (decoded.length > 0) bytes = decoded;
    }
    if (!this.looksLikeImage(bytes)) return spec.url;
    const path = `${basePath}${this.imageExtension(bytes, spec.url)}`;
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes.buffer);
    } finally {
      fs.closeSync(file);
    }
    return path;
  }

  private static async decodeImage(input: Uint8Array, rule: string): Promise<Uint8Array> {
    if (!/createSymmetricCrypto\s*\(/.test(rule || '')) return new Uint8Array();
    const algorithm = this.readCryptoAlgorithm(rule);
    if (!/^aes\/cbc\/pkcs(?:5|7)padding$/i.test(algorithm)) return new Uint8Array();
    const key = this.readCryptoKey(rule);
    const keyBytes = new util.TextEncoder().encodeInto(key);
    if (![16, 24, 32].includes(keyBytes.length)) return new Uint8Array();
    const bits = keyBytes.length * 8;
    const generator = cryptoFramework.createSymKeyGenerator(`AES${bits}`);
    const symKey = await generator.convertKey({ data: keyBytes });
    try {
      const cipher = cryptoFramework.createCipher(`AES${bits}|CBC|PKCS7`);
      const iv = this.readCryptoIv(rule, key);
      const ivBytes = new util.TextEncoder().encodeInto(iv);
      if (ivBytes.length !== 16) return new Uint8Array();
      const params: cryptoFramework.IvParamsSpec = {
        algName: 'IvParamsSpec',
        iv: { data: ivBytes }
      };
      await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, symKey, params);
      const output = await cipher.doFinal({ data: input });
      return output && output.data ? output.data : new Uint8Array();
    } catch (e) {
      console.warn('[ComicImagePipeline] imageDecode failed:', e);
      return new Uint8Array();
    } finally {
      symKey.clearMem();
      keyBytes.fill(0);
    }
  }

  private static readCryptoAlgorithm(rule: string): string {
    const match = (rule || '').match(/createSymmetricCrypto\s*\(\s*(['"])(.*?)\1/i);
    return match ? match[2].trim() : '';
  }

  private static readCryptoKey(rule: string): string {
    const fallback = (rule || '').match(/cache\.get\(\s*(['"])[^'"]+\1\s*\)\s*\|\|\s*(['"])(.*?)\2/);
    if (fallback && fallback[3]) return fallback[3];
    const direct = (rule || '').match(/(?:var|let|const)?\s*key\s*=\s*(['"])(.*?)\1/);
    if (direct && direct[2]) return direct[2];
    const call = (rule || '').match(/createSymmetricCrypto\s*\(\s*(['"])[^'"]+\1\s*,\s*(['"])(.*?)\2/);
    return call && call[3] ? call[3] : '';
  }

  private static readCryptoIv(rule: string, fallback: string): string {
    const call = (rule || '').match(
      /createSymmetricCrypto\s*\(\s*(['"])[^'"]+\1\s*,\s*[^,]+,\s*(['"])(.*?)\2/);
    return call && call[3] ? call[3] : fallback;
  }

  private static findOptionIndex(value: string): number {
    for (let index = value.length - 1; index >= 0; index--) {
      if (value.charAt(index) !== ',') continue;
      const tail = value.substring(index + 1).trim();
      if (tail.startsWith('{') && tail.endsWith('}')) return index;
    }
    return -1;
  }

  private static allowedHeader(name: string): boolean {
    return /^(?:referer|origin|user-agent|accept|accept-language|authorization|cookie|range)$/i.test(name || '');
  }

  private static looksLikeImage(bytes: Uint8Array): boolean {
    if (bytes.length < 12) return false;
    if (bytes[0] === 0xFF && bytes[1] === 0xD8) return true;
    if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4E && bytes[3] === 0x47) return true;
    if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46) return true;
    if (bytes[0] === 0x42 && bytes[1] === 0x4D) return true;
    const ascii = String.fromCharCode(...Array.from(bytes.subarray(0, 16)));
    return ascii.startsWith('RIFF') && ascii.substring(8, 12) === 'WEBP' ||
      ascii.substring(4, 12).includes('ftypavif') || ascii.substring(4, 12).includes('ftypavis');
  }

  private static imageExtension(bytes: Uint8Array, url: string): string {
    if (bytes[0] === 0x89 && bytes[1] === 0x50) return '.png';
    if (bytes[0] === 0x47 && bytes[1] === 0x49) return '.gif';
    if (bytes[0] === 0x42 && bytes[1] === 0x4D) return '.bmp';
    const ascii = String.fromCharCode(...Array.from(bytes.subarray(0, 16)));
    if (ascii.startsWith('RIFF')) return '.webp';
    if (ascii.substring(4, 12).includes('ftypavi')) return '.avif';
    const match = (url || '').match(/\.(jpe?g|png|gif|webp|bmp|avif)(?:[?#]|$)/i);
    return match ? `.${match[1].toLowerCase().replace('jpeg', 'jpg')}` : '.jpg';
  }

  private static findExisting(basePath: string): string {
    for (const ext of ['.jpg', '.png', '.gif', '.webp', '.bmp', '.avif']) {
      const path = `${basePath}${ext}`;
      try {
        if (fs.accessSync(path)) return path;
      } catch (_) {
      }
    }
    return '';
  }

  private static ensureDir(path: string): void {
    try {
      fs.mkdirSync(path, true);
    } catch (_) {
    }
  }

  private static hashText(value: string): string {
    let hash = 2166136261;
    for (let index = 0; index < value.length; index++) {
      hash ^= value.charCodeAt(index);
      hash = Math.imul(hash, 16777619);
    }
    return (hash >>> 0).toString(16).padStart(8, '0');
  }

  private static decodeEntities(value: string): string {
    return (value || '').replace(/&quot;/gi, '"').replace(/&amp;/gi, '&')
      .replace(/&#39;/g, "'").replace(/&lt;/gi, '<').replace(/&gt;/gi, '>');
  }
}
