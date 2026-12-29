/**
 * @file ShareHelper.ets
 * @brief 一键分享工具：把编辑结果导出为图片文件并拉起系统分享面板
 *
 * 流程：
 * 1. 引擎导出当前编辑结果像素图（含旋转 / 翻转 / 调节 / 裁剪 / 覆盖物）；
 * 2. ImagePacker 打包为 JPEG 写入应用沙箱 filesDir；
 * 3. 构造 systemShare.SharedData（utd=IMAGE，file:// uri）并 show 系统分享面板，
 *    由用户选择微信 / 微博 / 邮件等目标完成分享。
 *
 * 说明：鸿蒙不提供直跳第三方应用的公开 API，
 * 系统分享面板（Share Kit）即官方推荐的统一分享路径。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-28
 */

import { image } from '@kit.ImageKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** hilog 日志 domain。 */
const HH_DOMAIN: number = 0x0A01;
/** hilog 日志 tag。 */
const HH_TAG: string = 'HongHui';

/**
 * 分享工具类（静态方法集合）。
 */
export class ShareHelper {
  /**
   * 导出像素图为 JPEG 文件并拉起系统分享面板。
   *
   * @param context 应用上下文（UIAbilityContext）
   * @param pm      待分享的像素图（调用方负责释放）
   * @param title   分享标题
   * @throws Error 文件打包失败时抛出（面板拉起由系统异步完成，不在此等待）
   */
  static async sharePixelMap(context: common.UIAbilityContext, pm: image.PixelMap, title: string): Promise<void> {
    // 1. 打包为 JPEG 写入应用沙箱
    const filePath: string = context.filesDir + '/honghui_share_' + Date.now().toString() + '.jpg';
    const file: fileIo.File = await fileIo.open(filePath,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      const packer: image.ImagePacker = image.createImagePacker();
      try {
        await packer.packToFile(pm, file.fd, { format: 'image/jpeg', quality: 92 });
        hilog.info(HH_DOMAIN, HH_TAG, 'share packed: %{public}s', filePath);
      } catch (err) {
        const e: BusinessError = err as BusinessError;
        hilog.error(HH_DOMAIN, HH_TAG, 'packToFile fail: %{public}s', e.message);
        throw new Error('导出分享图片失败：' + e.message);
      } finally {
        await packer.release();
      }
    } finally {
      await fileIo.close(file);
    }
    // 2. 构造分享数据并拉起系统分享面板
    // 沙箱文件必须用 fileUri.getUriFromPath 生成合法跨应用 URI（手拼 file:// 会导致 1003703001 解析失败）
    const utdTypeId: string = utd.getUniformDataTypeByFilenameExtension('.jpg', utd.UniformDataType.IMAGE);
    const data: systemShare.SharedData = new systemShare.SharedData({
      utd: utdTypeId,
      uri: fileUri.getUriFromPath(filePath),
      title: title,
      description: '由鸿绘图片编辑器导出'
    });
    const controller: systemShare.ShareController = new systemShare.ShareController(data);
    controller.on('dismiss', () => {
      hilog.info(HH_DOMAIN, HH_TAG, 'share panel dismissed');
    });
    controller.show(context, {
      previewMode: systemShare.SharePreviewMode.DETAIL,
      selectionMode: systemShare.SelectionMode.SINGLE
    }).then(() => {
      hilog.info(HH_DOMAIN, HH_TAG, 'share panel shown');
    }).catch((error: BusinessError) => {
      hilog.error(HH_DOMAIN, HH_TAG, 'share show fail: %{public}d %{public}s', error.code, error.message);
    });
  }
}
