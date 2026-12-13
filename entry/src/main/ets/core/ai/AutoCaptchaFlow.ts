import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BookSource } from '../../model/data/Book';
import { HttpClient, HttpBinaryResponse, HttpRequest, HttpResponse } from '../http/HttpClient';
import { VerificationSupport } from '../http/VerificationSupport';
import { CaptchaSolver } from './CaptchaSolver';

const TAG = 'AutoCaptcha';
const CAPTCHA_HINT = /captcha|vcode|verifycode|checkcode|seccode|authcode|imgcode|validcode|validate|yanzheng|verif|captcha/i;
const MAX_IMAGE_BYTES = 2 * 1024 * 1024;
const MAX_SOLVE_ATTEMPTS = 2;

class CaptchaFormInfo {
  action: string = '';
  method: string = 'GET';
  codeFieldName: string = '';
  imageUrl: string = '';
  fields: Record<string, string> = {};
}

/**
 * 图片验证码全自动处理：从挑战页 HTML 中定位验证码表单，下载验证码图片，
 * 用端侧 ddddocr 模型识别，提交表单换回会话 Cookie。仅处理"标准验证码
 * 闸门页"（img + input + form），Cloudflare JS 挑战等仍走 VerifyWeb 兜底。
 */
export class AutoCaptchaFlow {
  /**
   * 尝试自动完成验证码。成功返回 true（调用方重新发起原请求）。
   */
  static async trySolve(source: BookSource, pageBody: string, pageUrl: string): Promise<boolean> {
    const solver = CaptchaSolver.get();
    const form = AutoCaptchaFlow.findCaptchaForm(pageBody, pageUrl);
    if (!form) return false;
    if (!solver.isReady()) return false;
    if (!form.action || !form.codeFieldName || !form.imageUrl) return false;
    hilog.info(0x0000, TAG, 'captcha form found: action=%{public}s codeField=%{public}s',
      form.action, form.codeFieldName);
    const client = new HttpClient(10000);
    const userAgent = AutoCaptchaFlow.sourceUserAgent(source);
    for (let attempt = 1; attempt <= MAX_SOLVE_ATTEMPTS; attempt++) {
      const imageBytes = await AutoCaptchaFlow.fetchCaptchaImage(client, form.imageUrl, pageUrl, userAgent);
      if (imageBytes.byteLength === 0) return false;
      const code = await solver.solve(imageBytes);
      if (!code) {
        hilog.info(0x0000, TAG, 'solve attempt %{public}d returned empty', attempt);
        continue;
      }
      hilog.info(0x0000, TAG, 'solve attempt %{public}d code=%{public}s', attempt, code);
      const submitted = await AutoCaptchaFlow.submitForm(client, form, code, pageUrl, userAgent);
      if (submitted) {
        hilog.info(0x0000, TAG, 'captcha submitted ok on attempt %{public}d', attempt);
        return true;
      }
    }
    return false;
  }

  private static findCaptchaForm(body: string, pageUrl: string): CaptchaFormInfo | null {
    if (!body) return null;
    const formRe = /<form\b([^>]*)>([\s\S]*?)<\/form\s*>/gi;
    let match: RegExpExecArray | null;
    while ((match = formRe.exec(body)) !== null) {
      const formTag = match[1];
      const inner = match[2];
      const info = AutoCaptchaFlow.parseForm(formTag, inner, pageUrl, body);
      if (info) return info;
    }
    return null;
  }

  private static parseForm(formTag: string, inner: string, pageUrl: string, pageBody: string): CaptchaFormInfo | null {
    const info = new CaptchaFormInfo();
    info.method = (AutoCaptchaFlow.attribute(formTag, 'method') || 'GET').toUpperCase();
    if (info.method !== 'GET' && info.method !== 'POST') info.method = 'GET';
    const action = AutoCaptchaFlow.attribute(formTag, 'action') || pageUrl;
    info.action = AutoCaptchaFlow.resolveUrl(action, pageUrl);
    if (!/^https?:\/\//i.test(info.action)) return null;

    const captchaImage = AutoCaptchaFlow.findCaptchaImage(inner);
    const codeFieldName = AutoCaptchaFlow.findCodeFieldName(inner);
    if (!codeFieldName) return null;
    info.codeFieldName = codeFieldName;
    if (captchaImage) {
      info.imageUrl = AutoCaptchaFlow.resolveUrl(captchaImage, pageUrl);
    } else {
      // 验证码图片可能游离在表单外（如页面顶部提示区）：退化为整页搜索。
      const pageImage = AutoCaptchaFlow.findCaptchaImage(pageBody);
      info.imageUrl = pageImage ? AutoCaptchaFlow.resolveUrl(pageImage, pageUrl) : '';
    }
    if (!info.imageUrl) return null;

    AutoCaptchaFlow.collectFields(inner, info);
    return info;
  }

  private static findCaptchaImage(html: string): string {
    const imgRe = /<img\b([^>]*?)\/?>/gi;
    let match: RegExpExecArray | null;
    while ((match = imgRe.exec(html)) !== null) {
      const tag = match[1];
      const src = AutoCaptchaFlow.attribute(tag, 'src');
      if (!src) continue;
      const hintText = [AutoCaptchaFlow.attribute(tag, 'id'), AutoCaptchaFlow.attribute(tag, 'class'),
        AutoCaptchaFlow.attribute(tag, 'name'), AutoCaptchaFlow.attribute(tag, 'alt'), src].join(' ');
      if (CAPTCHA_HINT.test(hintText)) {
        return src.trim();
      }
    }
    return '';
  }

  private static findCodeFieldName(inner: string): string {
    const inputRe = /<input\b([^>]*?)\/?>/gi;
    let match: RegExpExecArray | null;
    let fallbackTextName = '';
    let textCount = 0;
    while ((match = inputRe.exec(inner)) !== null) {
      const tag = match[1];
      const type = (AutoCaptchaFlow.attribute(tag, 'type') || 'text').toLowerCase();
      if (type !== 'text') continue;
      textCount++;
      const name = AutoCaptchaFlow.attribute(tag, 'name');
      const id = AutoCaptchaFlow.attribute(tag, 'id');
      const hintText = `${name} ${id} ${AutoCaptchaFlow.attribute(tag, 'class')}`;
      if (name && CAPTCHA_HINT.test(hintText)) return name;
      if (!fallbackTextName && name) fallbackTextName = name;
    }
    if (textCount === 1 && fallbackTextName) return fallbackTextName;
    return '';
  }

  private static collectFields(inner: string, info: CaptchaFormInfo): void {
    const inputRe = /<input\b([^>]*?)\/?>/gi;
    let match: RegExpExecArray | null;
    let submitAdded = false;
    while ((match = inputRe.exec(inner)) !== null) {
      const tag = match[1];
      const name = AutoCaptchaFlow.attribute(tag, 'name');
      const rawType = AutoCaptchaFlow.attribute(tag, 'type').toLowerCase();
      const type = rawType || 'text';
      if (!name) continue;
      if (type === 'hidden') {
        info.fields[name] = AutoCaptchaFlow.decodeEntities(AutoCaptchaFlow.attribute(tag, 'value'));
      } else if (type === 'text') {
        if (name === info.codeFieldName) continue;
        info.fields[name] = AutoCaptchaFlow.decodeEntities(AutoCaptchaFlow.attribute(tag, 'value'));
      } else if ((type === 'submit' || type === 'image') && !submitAdded) {
        submitAdded = true;
        const value = AutoCaptchaFlow.attribute(tag, 'value');
        if (value) info.fields[name] = AutoCaptchaFlow.decodeEntities(value);
      }
    }
    const selectRe = /<select\b([^>]*)>([\s\S]*?)<\/select\s*>/gi;
    while ((match = selectRe.exec(inner)) !== null) {
      const name = AutoCaptchaFlow.attribute(match[1], 'name');
      if (!name) continue;
      const optionMatch = match[2].match(/<option\b[^>]*value\s*=\s*("([^"]*)"|'([^']*)')/i);
      const optionValue = optionMatch ? (optionMatch[2] !== undefined ? optionMatch[2] : optionMatch[3]) : '';
      info.fields[name] = AutoCaptchaFlow.decodeEntities(optionValue);
    }
    const textareaRe = /<textarea\b([^>]*)>([\s\S]*?)<\/textarea\s*>/gi;
    while ((match = textareaRe.exec(inner)) !== null) {
      const name = AutoCaptchaFlow.attribute(match[1], 'name');
      if (!name || name === info.codeFieldName) continue;
      info.fields[name] = '';
    }
  }

  private static async fetchCaptchaImage(client: HttpClient, imageUrl: string, pageUrl: string,
    userAgent: string): Promise<Uint8Array> {
    try {
      if (imageUrl.startsWith('data:')) {
        const commaIndex = imageUrl.indexOf(',');
        if (commaIndex < 0) return new Uint8Array(0);
        const meta = imageUrl.substring(0, commaIndex);
        const payload = imageUrl.substring(commaIndex + 1);
        if (!/image\/(png|jpeg|jpg|gif|webp|bmp)/i.test(meta)) return new Uint8Array(0);
        const isBase64 = /;base64/i.test(meta);
        if (!isBase64) return new Uint8Array(0);
        const decoder = new util.Base64Helper();
        const decoded = decoder.decodeSync(payload);
        return new Uint8Array(decoded);
      }
      const headers: Record<string, string> = { 'Referer': pageUrl };
      if (userAgent) headers['User-Agent'] = userAgent;
      const request: HttpRequest = { url: imageUrl, method: 'GET', headers: headers };
      const response: HttpBinaryResponse = await client.executeBinary(request, MAX_IMAGE_BYTES);
      if (!response.success) {
        hilog.info(0x0000, TAG, 'captcha image fetch failed: %{public}d %{public}s',
          response.statusCode, response.error || '');
        return new Uint8Array(0);
      }
      if (!AutoCaptchaFlow.looksLikeImage(response.data)) {
        hilog.info(0x0000, TAG, 'captcha image payload not an image, size=%{public}d', response.data.byteLength);
        return new Uint8Array(0);
      }
      return response.data;
    } catch (e) {
      hilog.warn(0x0000, TAG, 'captcha image fetch error: %{public}s', JSON.stringify(e));
      return new Uint8Array(0);
    }
  }

  private static looksLikeImage(data: Uint8Array): boolean {
    if (data.byteLength < 8) return false;
    if (data[0] === 0x89 && data[1] === 0x50 && data[2] === 0x4E && data[3] === 0x47) return true;
    if (data[0] === 0xFF && data[1] === 0xD8 && data[2] === 0xFF) return true;
    if (data[0] === 0x47 && data[1] === 0x49 && data[2] === 0x46) return true;
    if (data[0] === 0x42 && data[1] === 0x4D) return true;
    if (data[0] === 0x52 && data[1] === 0x49 && data[2] === 0x46 && data[3] === 0x46 &&
      data[8] === 0x57 && data[9] === 0x45 && data[10] === 0x42 && data[11] === 0x50) return true;
    return false;
  }

  private static async submitForm(client: HttpClient, form: CaptchaFormInfo, code: string,
    pageUrl: string, userAgent: string): Promise<boolean> {
    try {
      const fields: Record<string, string> = {};
      for (const name of Object.keys(form.fields)) {
        fields[name] = form.fields[name];
      }
      fields[form.codeFieldName] = code;
      const query = Object.keys(fields)
        .map((name: string): string => `${encodeURIComponent(name)}=${encodeURIComponent(fields[name])}`)
        .join('&');
      const headers: Record<string, string> = { 'Referer': pageUrl };
      if (userAgent) headers['User-Agent'] = userAgent;
      let request: HttpRequest;
      if (form.method === 'GET') {
        const separator = form.action.includes('?') ? '&' : '?';
        request = { url: `${form.action}${separator}${query}`, method: 'GET', headers: headers };
      } else {
        headers['Content-Type'] = 'application/x-www-form-urlencoded';
        request = { url: form.action, method: 'POST', headers: headers, body: query };
      }
      const response: HttpResponse = await client.execute(request);
      const accepted = response.statusCode >= 200 && response.statusCode < 400 &&
        !VerificationSupport.isChallengeResponse(response.body);
      if (!accepted) {
        hilog.info(0x0000, TAG, 'captcha submit rejected: status=%{public}d', response.statusCode);
        return false;
      }
      return true;
    } catch (e) {
      hilog.warn(0x0000, TAG, 'captcha submit error: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  private static sourceUserAgent(source: BookSource): string {
    const raw = (source.header || '').trim();
    if (!raw) return '';
    try {
      const parsed = JSON.parse(raw) as Record<string, string>;
      for (const key of Object.keys(parsed)) {
        if (key.toLowerCase() === 'user-agent') return parsed[key] || '';
      }
    } catch (_) {
      const match = raw.match(/User-Agent\s*:\s*(.+)/i);
      if (match && match[1]) return match[1].trim();
    }
    return '';
  }

  private static attribute(tag: string, name: string): string {
    const re = new RegExp(`\\b${name}\\s*=\\s*("([^"]*)"|'([^']*)'|([^\\s>]+))`, 'i');
    const match = tag.match(re);
    if (!match) return '';
    if (match[2] !== undefined) return match[2];
    if (match[3] !== undefined) return match[3];
    return match[4] || '';
  }

  private static decodeEntities(value: string): string {
    return (value || '')
      .replace(/&lt;/g, '<')
      .replace(/&gt;/g, '>')
      .replace(/&quot;/g, '"')
      .replace(/&#0?39;/g, '\'')
      .replace(/&apos;/g, '\'')
      .replace(/&nbsp;/g, ' ')
      .replace(/&#(\d+);/g, (full: string, digits: string): string => {
        const code = Number(digits);
        return code > 0 && code < 0x110000 ? String.fromCharCode(code) : full;
      })
      .replace(/&amp;/g, '&');
  }

  private static resolveUrl(url: string, base: string): string {
    const clean = (url || '').trim().replace(/&amp;/g, '&');
    if (!clean) return '';
    if (/^(https?:|data:)/i.test(clean)) return clean;
    if (clean.startsWith('//')) return `https:${clean}`;
    const baseUrl = (base || '').trim();
    const originMatch = baseUrl.match(/^https?:\/\/[^\/]+/i);
    const origin = originMatch ? originMatch[0] : '';
    if (clean.startsWith('/')) return origin ? origin + clean : clean;
    const pathPart = baseUrl.split('#')[0].split('?')[0];
    const slash = pathPart.lastIndexOf('/');
    const dir = slash >= 0 ? pathPart.substring(0, slash + 1) : (origin ? `${origin}/` : '');
    return dir + clean;
  }
}
