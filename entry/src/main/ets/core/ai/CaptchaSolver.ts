import { image } from '@kit.ImageKit';
import { mindSporeLite } from '@kit.MindSporeLiteKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'CaptchaSolver';
const MODEL_RAWFILE = 'captcha/common_w200.ms';
const CHARSET_RAWFILE = 'captcha/charset_beta.json';
const MODEL_WIDTH = 200;
const MODEL_HEIGHT = 64;
const MODEL_CLASS_COUNT = 8210;

/**
 * ddddocr beta 模型（common.onnx，MindSpore Lite 固定宽 200 转换版）端侧推理封装。
 * 预处理与 ddddocr 默认引擎一致：灰度（ITU-R 601 luma）→ 高 64 等比缩放 → /255。
 * 固定宽模型差异：宽不足 200 时右侧补白（CTC 输出 blank），超宽时压到 200。
 */
export class CaptchaSolver {
  private static instance: CaptchaSolver | null = null;
  private model: mindSporeLite.Model | null = null;
  private charset: string[] = [];
  private initPromise: Promise<boolean> | null = null;
  /** MindSpore 单 Model 实例并发 predict 线程安全性未知，推理串行化。 */
  private inferenceChain: Promise<string> = Promise.resolve('');

  static get(): CaptchaSolver {
    if (!CaptchaSolver.instance) {
      CaptchaSolver.instance = new CaptchaSolver();
    }
    return CaptchaSolver.instance;
  }

  isReady(): boolean {
    return this.model !== null && this.charset.length === MODEL_CLASS_COUNT;
  }

  ensureInitialized(context: common.Context): Promise<boolean> {
    if (!this.initPromise) {
      this.initPromise = this.initialize(context);
    }
    return this.initPromise;
  }

  private async initialize(context: common.Context): Promise<boolean> {
    try {
      const startedAt = Date.now();
      const manager = context.resourceManager;
      const modelBytes = await manager.getRawFileContent(MODEL_RAWFILE);
      const modelBuffer = modelBytes.buffer.slice(
        modelBytes.byteOffset, modelBytes.byteOffset + modelBytes.byteLength);
      const msContext: mindSporeLite.Context = { target: ['cpu'] };
      this.model = await mindSporeLite.loadModelFromBuffer(modelBuffer, msContext);
      const charsetBytes = await manager.getRawFileContent(CHARSET_RAWFILE);
      const charsetText = util.TextDecoder.create('utf-8')
        .decodeWithStream(new Uint8Array(charsetBytes), { stream: false });
      const parsed = JSON.parse(charsetText) as string[];
      this.charset = parsed;
      const ok = this.isReady();
      hilog.info(0x0000, TAG, 'init %{public}s in %{public}dms, charset=%{public}d',
        ok ? 'ok' : 'failed', Date.now() - startedAt, this.charset.length);
      return ok;
    } catch (e) {
      hilog.warn(0x0000, TAG, 'init failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 识别图片验证码。串行执行；模型不可用或解码失败返回空串。
   */
  solve(imageBytes: Uint8Array): Promise<string> {
    const task = this.inferenceChain.then(async (): Promise<string> => {
      if (!this.isReady() || imageBytes.byteLength === 0) return '';
      try {
        const input = await this.preprocess(imageBytes);
        const code = await this.runInference(input);
        return code;
      } catch (e) {
        hilog.warn(0x0000, TAG, 'solve failed: %{public}s', JSON.stringify(e));
        return '';
      }
    });
    this.inferenceChain = task.then((): string => '').catch((): string => '');
    return task;
  }

  private async preprocess(imageBytes: Uint8Array): Promise<Float32Array> {
    const buffer = imageBytes.buffer.slice(
      imageBytes.byteOffset, imageBytes.byteOffset + imageBytes.byteLength);
    const source = image.createImageSource(buffer);
    let pixelMap: image.PixelMap | null = null;
    try {
      pixelMap = await source.createPixelMap();
      const info = await pixelMap.getImageInfo();
      const srcWidth = info.size.width;
      const srcHeight = info.size.height;
      if (srcWidth <= 0 || srcHeight <= 0) return new Float32Array(0);
      const pixelBuffer = new ArrayBuffer(srcWidth * srcHeight * 4);
      await pixelMap.readPixelsToBuffer(pixelBuffer);
      const pixels = new Uint8Array(pixelBuffer);
      // 默认解码为 RGBA_8888：data[i]=R, i+1=G, i+2=B。PIL convert('L') 同款 luma 权重。
      const gray = new Float32Array(srcWidth * srcHeight);
      for (let i = 0, p = 0; p < gray.length; i += 4, p++) {
        gray[p] = 0.299 * pixels[i] + 0.587 * pixels[i + 1] + 0.114 * pixels[i + 2];
      }
      let targetWidth = Math.round(srcWidth * MODEL_HEIGHT / srcHeight);
      if (targetWidth < 1) targetWidth = 1;
      if (targetWidth > MODEL_WIDTH) targetWidth = MODEL_WIDTH;
      const resized = CaptchaSolver.bilinearResize(gray, srcWidth, srcHeight, targetWidth, MODEL_HEIGHT);
      // 归一化 + 右侧补白（白=1.0，CTC 对补白输出 blank）。
      const input = new Float32Array(MODEL_HEIGHT * MODEL_WIDTH).fill(1.0);
      for (let y = 0; y < MODEL_HEIGHT; y++) {
        for (let x = 0; x < targetWidth; x++) {
          input[y * MODEL_WIDTH + x] = resized[y * targetWidth + x] / 255.0;
        }
      }
      return input;
    } finally {
      try {
        if (pixelMap) pixelMap.release();
      } catch (_) {
      }
      try {
        source.release();
      } catch (_) {
      }
    }
  }

  private async runInference(input: Float32Array): Promise<string> {
    const model = this.model;
    if (!model || input.length === 0) return '';
    const inputs = model.getInputs();
    if (!inputs || inputs.length === 0) return '';
    inputs[0].setData(input.buffer);
    const outputs = await model.predict(inputs);
    if (!outputs || outputs.length === 0) return '';
    const outputTensor = outputs[0];
    const shape = outputTensor.shape;
    if (shape.length !== 3) return '';
    const seqLen = shape[0];
    const classCount = shape[2];
    if (classCount !== MODEL_CLASS_COUNT || this.charset.length !== MODEL_CLASS_COUNT) return '';
    const data = new Float32Array(outputTensor.getData());
    if (data.length < seqLen * classCount) return '';
    let result = '';
    let prevIndex = -1;
    for (let t = 0; t < seqLen; t++) {
      const base = t * classCount;
      let bestIndex = 0;
      let bestValue = -Infinity;
      for (let c = 0; c < classCount; c++) {
        const value = data[base + c];
        if (value > bestValue) {
          bestValue = value;
          bestIndex = c;
        }
      }
      if (bestIndex !== prevIndex) {
        if (bestIndex !== 0) {
          result += this.charset[bestIndex] || '';
        }
        prevIndex = bestIndex;
      }
    }
    return result;
  }

  private static bilinearResize(src: Float32Array, srcWidth: number, srcHeight: number,
    dstWidth: number, dstHeight: number): Float32Array {
    const dst = new Float32Array(dstWidth * dstHeight);
    const xRatio = dstWidth > 1 ? (srcWidth - 1) / (dstWidth - 1) : 0;
    const yRatio = dstHeight > 1 ? (srcHeight - 1) / (dstHeight - 1) : 0;
    for (let y = 0; y < dstHeight; y++) {
      const srcY = Math.min(srcHeight - 1, y * yRatio);
      const y0 = Math.floor(srcY);
      const y1 = Math.min(srcHeight - 1, y0 + 1);
      const fy = srcY - y0;
      for (let x = 0; x < dstWidth; x++) {
        const srcX = Math.min(srcWidth - 1, x * xRatio);
        const x0 = Math.floor(srcX);
        const x1 = Math.min(srcWidth - 1, x0 + 1);
        const fx = srcX - x0;
        const p00 = src[y0 * srcWidth + x0];
        const p10 = src[y0 * srcWidth + x1];
        const p01 = src[y1 * srcWidth + x0];
        const p11 = src[y1 * srcWidth + x1];
        dst[y * dstWidth + x] =
          p00 * (1 - fx) * (1 - fy) + p10 * fx * (1 - fy) +
          p01 * (1 - fx) * fy + p11 * fx * fy;
      }
    }
    return dst;
  }
}
