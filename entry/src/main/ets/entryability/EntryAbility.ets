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
 * @file EntryAbility.ets
 * @brief 应用入口 UIAbility：负责应用生命周期管理与主窗口加载
 *
 * 本文件为 module.json5 中声明的入口能力（EntryAbility），承担以下职责：
 * 1. 应用创建 / 销毁、前后台切换等生命周期钩子的日志埋点；
 * 2. 创建主窗口并加载主页面 pages/Index（鸿绘图片编辑器主页面）。
 *
 * 注意：loadContent 的页面路径必须与 resources/base/profile/main_pages.json
 * 中注册的页面路径一致，否则应用启动后为白屏。
 *
 * @author 鸿绘开发团队
 * @date 2026-11-17
 */

import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

/** hilog 日志 domain（0x0000 为模板默认值）。 */
const DOMAIN = 0x0000;

/**
 * 应用入口 UIAbility。
 *
 * 生命周期回调时序：
 * onCreate → onWindowStageCreate（加载主页面）→ onForeground
 *          → onBackground → onWindowStageDestroy → onDestroy
 */
export default class EntryAbility extends UIAbility {
  /**
   * 应用创建回调：初始化应用级配置。
   *
   * 将应用级颜色模式设为「不设置」（跟随系统深浅色），
   * 设置失败时仅记录日志，不中断应用启动。
   *
   * @param want        启动 Want，携带启动参数
   * @param launchParam 启动模式相关参数（如冷启动 / 热启动）
   */
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
  }

  /** 应用销毁回调：可在此释放应用级资源。 */
  onDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  /**
   * 主窗口创建回调：加载主页面。
   *
   * 通过 windowStage.loadContent 加载 pages/Index 页面；
   * 加载失败时记录错误日志并保持当前状态（不触发崩溃）。
   *
   * @param windowStage 主窗口舞台实例
   */
  onWindowStageCreate(windowStage: window.WindowStage): void {
    // 主窗口已创建，为当前 Ability 设置主页面
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
    });
  }

  /** 主窗口销毁回调：释放与 UI 相关的资源。 */
  onWindowStageDestroy(): void {
    // 主窗口已销毁，释放 UI 相关资源
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
  }

  /** 应用切入前台回调。 */
  onForeground(): void {
    // 应用已切换至前台
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
  }

  /** 应用退至后台回调。 */
  onBackground(): void {
    // 应用已退至后台
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
  }
}
