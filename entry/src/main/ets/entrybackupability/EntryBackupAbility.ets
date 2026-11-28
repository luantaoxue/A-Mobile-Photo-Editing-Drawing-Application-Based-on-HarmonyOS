/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/**
 * @file EntryBackupAbility.ets
 * @brief 应用备份 / 恢复扩展能力
 *
 * 本文件为 module.json5 中声明的 BackupExtensionAbility 扩展，
 * 在系统触发应用数据备份（backup）与恢复（restore）时被拉起。
 * 当前实现为空操作（仅记录日志），保持模板默认行为：
 * 应用不向云端备份任何本地数据，恢复时也不做额外处理。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-17
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { BackupExtensionAbility, BundleVersion } from '@kit.CoreFileKit';

/** hilog 日志 domain（0x0000 为模板默认值）。 */
const DOMAIN = 0x0000;

/**
 * 备份扩展能力类。
 *
 * 系统在设备备份、迁移场景下按以下时序回调：
 * - onBackup：执行应用数据备份（当前为空操作）；
 * - onRestore：设备迁移 / 数据恢复时回调，携带来源应用的版本信息。
 */
export default class EntryBackupAbility extends BackupExtensionAbility {
  /**
   * 备份回调：收集并写入需备份的应用数据。
   *
   * 当前应用无本地持久化数据，仅记录日志并立即完成。
   */
  async onBackup() {
    hilog.info(DOMAIN, 'testTag', 'onBackup ok');
    await Promise.resolve();
  }

  /**
   * 恢复回调：恢复此前备份的应用数据。
   *
   * @param bundleVersion 来源应用版本信息（应用名与版本号）
   */
  async onRestore(bundleVersion: BundleVersion) {
    hilog.info(DOMAIN, 'testTag', 'onRestore ok %{public}s', JSON.stringify(bundleVersion));
    await Promise.resolve();
  }
}
