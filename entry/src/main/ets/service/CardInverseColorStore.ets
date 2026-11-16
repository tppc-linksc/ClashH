// CardInverseColorStore：缓存系统下发的卡片反色字体颜色
//
// 透明卡片的文字可读性靠系统按壁纸算出的反色值，通过
//   ohos.extra.param.key.host_bg_inverse_color（FormParam.HOST_BG_INVERSE_COLOR_KEY）
// 在 onAddForm / onUpdateForm 的 want 参数里下发，结构为 { mTextColor, mWallpaperType }。
// 卡片提供方与 UIAbility 进程内存不共享，且提供方 10 秒无操作被回收，
// 故落一个极小文件，供两侧刷新复用（与旧 CardMaterialStore 同理）。

import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'CardInverseColorStore';
const FILE_NAME = 'card_inverse_color.json';
/** 系统注入的反色颜色 key（FormParam 枚举在部分 SDK 未导出，按官方文档硬编码）。 */
export const CARD_INVERSE_COLOR_KEY = 'ohos.extra.param.key.host_bg_inverse_color';

interface InverseColorRecord {
  textColor: string;
}

/** 系统下发的反色颜色对象结构（HOST_BG_INVERSE_COLOR_KEY 的值）。 */
interface InverseColorValue {
  mTextColor?: string;
  mWallpaperType?: number;
}

export class CardInverseColorStore {
  private path: string;

  constructor(context: common.Context) {
    this.path = `${context.filesDir}/${FILE_NAME}`;
  }

  async write(textColor: string): Promise<void> {
    let file: fileIo.File | undefined = undefined;
    try {
      file = await fileIo.open(this.path,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, JSON.stringify({ textColor } as InverseColorRecord));
    } catch (error) {
      hilog.warn(0x0000, TAG, '写入反色颜色失败: %{public}s', (error as Error).message);
    } finally {
      if (file) {
        try {
          await fileIo.close(file);
        } catch (error) {
          hilog.warn(0x0000, TAG, '关闭反色文件失败: %{public}s', (error as Error).message);
        }
      }
    }
  }

  async read(): Promise<string> {
    try {
      if (!(await fileIo.access(this.path))) {
        return '';
      }
      const record = JSON.parse(await fileIo.readText(this.path)) as InverseColorRecord;
      return record.textColor ?? '';
    } catch (error) {
      hilog.warn(0x0000, TAG, '读取反色颜色失败: %{public}s', (error as Error).message);
      return '';
    }
  }
}

/**
 * 从 want 参数解析反色颜色。值可能是对象 { mTextColor }，也可能缺失。
 * 返回 mTextColor 字符串；拿不到返回空串（调用方回落到卡片默认色）。
 */
export function inverseColorFromWant(params: Record<string, Object> | undefined): string {
  if (params === undefined) {
    return '';
  }
  const raw = params[CARD_INVERSE_COLOR_KEY];
  if (raw === undefined || raw === null) {
    return '';
  }
  try {
    const obj = raw as InverseColorValue;
    const color = obj?.mTextColor;
    return typeof color === 'string' && color.length > 0 ? color : '';
  } catch (error) {
    hilog.warn(0x0000, TAG, '解析反色颜色失败: %{public}s', (error as Error).message);
    return '';
  }
}
