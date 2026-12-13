import fs from '@ohos.file.fs';

/**
 * 漫画图片本地缓存存取：http(s) URL → cache/comic_images/plain_<hash64>.<ext>。
 *
 * - 正文与 book_contents 中保存的始终是远程 URL 标记，仅在渲染/预取时解析为本地文件，
 *   云同步与跨设备恢复不受本地路径污染。
 * - 只管理 plain_* 前缀的预取产物；ComicImagePipeline.materialize 产物（带防盗链头/解密参数，
 *   内容里直接引用其本地路径）不参与容量淘汰，避免直引文件被回收后正文永久失效。
 */
export class ComicImageCacheStore {
  private static readonly PLAIN_PREFIX: string = 'plain_';
  private static readonly MAX_CACHE_BYTES: number = 1024 * 1024 * 1024;
  private static readonly EXTENSIONS: string[] = ['.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.avif'];
  private static readonly URL_PATTERN: RegExp = /^https?:\/\//i;
  private static resolved: Map<string, string> = new Map<string, string>();
  private static cacheDir: string = '';

  static isHttpUrl(url: string): boolean {
    return this.URL_PATTERN.test(url || '');
  }

  static cacheDirectory(): string {
    if (this.cacheDir) return this.cacheDir;
    const base = AppStorage.get<string>('appCacheDir') || '';
    this.cacheDir = base ? `${base}/comic_images` : '';
    if (this.cacheDir) {
      try {
        fs.mkdirSync(this.cacheDir, true);
      } catch (_) {
      }
    }
    return this.cacheDir;
  }

  /** 已缓存则返回文件绝对路径，否则空串。内存映射优先，未命中按 hash 落盘查找一次并记住结果。 */
  static getCachedFilePath(url: string): string {
    if (!this.isHttpUrl(url)) return '';
    const remembered = this.resolved.get(url);
    if (remembered) return remembered;
    const existing = this.findExisting(this.basePathFor(url));
    if (existing) {
      this.resolved.set(url, existing);
    }
    return existing;
  }

  static writeImageFile(url: string, bytes: Uint8Array, extension: string): string {
    if (!this.isHttpUrl(url) || bytes.length < 12) return '';
    const dir = this.cacheDirectory();
    if (!dir) return '';
    const normalized = extension.toLowerCase();
    const safeExtension = this.EXTENSIONS.includes(normalized) ? normalized : '.jpg';
    const path = `${this.basePathFor(url)}${safeExtension}`;
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes.buffer);
    } finally {
      fs.closeSync(file);
    }
    this.resolved.set(url, path);
    return path;
  }

  /** plain_* 文件总量超限后按 mtime 从旧到新删除，直至回到限额内。 */
  static enforceCacheCap(): void {
    const dir = this.cacheDirectory();
    if (!dir) return;
    const entries: PlainCacheEntry[] = [];
    let total = 0;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (_) {
      return;
    }
    for (const name of names) {
      if (!name.startsWith(this.PLAIN_PREFIX)) continue;
      const path = `${dir}/${name}`;
      try {
        const stat = fs.statSync(path);
        const entry = new PlainCacheEntry(path, stat.size, stat.mtime);
        entries.push(entry);
        total += entry.size;
      } catch (_) {
      }
    }
    if (total <= this.MAX_CACHE_BYTES || entries.length === 0) return;
    entries.sort((a: PlainCacheEntry, b: PlainCacheEntry): number => a.mtime - b.mtime);
    for (const entry of entries) {
      if (total <= this.MAX_CACHE_BYTES) break;
      try {
        fs.unlinkSync(entry.path);
        total -= entry.size;
      } catch (_) {
      }
      this.forgetPath(entry.path);
    }
  }

  private static forgetPath(path: string): void {
    this.resolved.forEach((value: string, key: string): void => {
      if (value === path) {
        this.resolved.delete(key);
      }
    });
  }

  private static basePathFor(url: string): string {
    const dir = this.cacheDirectory();
    return dir ? `${dir}/${this.PLAIN_PREFIX}${this.hash64(url)}` : '';
  }

  private static findExisting(basePath: string): string {
    if (!basePath) return '';
    for (const extension of this.EXTENSIONS) {
      const path = `${basePath}${extension}`;
      try {
        if (fs.accessSync(path)) return path;
      } catch (_) {
      }
    }
    return '';
  }

  /** 双通道 FNV 组合出 64 位散列：万级图片规模下碰撞概率可忽略。 */
  private static hash64(value: string): string {
    let h1 = 2166136261;
    let h2 = 16777619;
    for (let index = 0; index < value.length; index++) {
      const code = value.charCodeAt(index);
      h1 = Math.imul(h1 ^ code, 16777619);
      h2 = Math.imul(h2 ^ code, 2166136261);
    }
    return (h1 >>> 0).toString(16).padStart(8, '0') + (h2 >>> 0).toString(16).padStart(8, '0');
  }
}

class PlainCacheEntry {
  readonly path: string;
  readonly size: number;
  readonly mtime: number;

  constructor(path: string, size: number, mtime: number) {
    this.path = path;
    this.size = size;
    this.mtime = mtime;
  }
}
