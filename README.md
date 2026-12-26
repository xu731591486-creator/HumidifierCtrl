# HumidifierCtrl — 普通加湿器智能恒湿升级方案

基于 **ESP32 + SHT3x 温湿度传感器 + 继电器模块**（ESPHome 固件）与 **iOS 原生 SwiftUI 控制端**（TrollStore 免签 IPA）的局域网智能恒湿加湿器改造方案。

---

## 1. 硬件接线参考

| 模块 | 引脚 | ESP32 引脚 | 说明 |
| :--- | :--- | :--- | :--- |
| **SHT30 / SHT31 / SHT35** | VCC | 3.3V | 建议 3.3V 供电 |
| | GND | GND | 共地 |
| | SDA | GPIO21 | I2C 数据线（默认地址 `0x44`） |
| | SCL | GPIO22 | I2C 时钟线 |
| **继电器模块** | IN / S | GPIO23 | 非 Strapping 引脚，上电无抖动 |
| | VCC / GND | 5V（或 3.3V）/ GND | 视继电器模块规格决定 |

> **安全提示**：
> - 若继电器串联 220V 市电火线，务必做好绝缘与外壳防护，先低压空载测试开关逻辑正常后再接入市电。
> - 常见淘宝光耦继电器模块多为 **低电平触发**，若实测发现开关状态反相（通电即开），请将 `firmware/humidifier.yaml` 中 `relay_switch` 的 `inverted: false` 改为 `inverted: true`。

---

## 2. 固件配置与烧录（ESPHome）

1. 复制凭据模板为本地文件（已被 `.gitignore` 忽略，不会上传到 Git）：
   ```powershell
   Copy-Item firmware\secrets.yaml.example firmware\secrets.yaml
   ```
2. 编辑 `firmware/secrets.yaml`，填入你的 **2.4GHz Wi-Fi** 名称、密码以及 OTA 密码。
3. 使用 ESPHome 编译并首次通过 USB 串口烧录（后续可直接无线 OTA）：
   ```powershell
   $env:ESPHOME_ESP_IDF_PREFIX="D:\idf"
   $env:ESPHOME_DATA_DIR="D:\AI_Cache\esphome"
   $env:PLATFORMIO_CORE_DIR="D:\AI_Cache\platformio"
   .\.venv\Scripts\esphome.exe run firmware\humidifier.yaml
   ```
4. 烧录完成后，设备会在局域网广播 `humidifier-ctrl.local`，也可在路由器后台查看其局域网 IP。

---

## 3. 编译 iOS 控制端（TrollStore IPA）

1. 将本仓库推送到 GitHub（支持私有或公开仓库；因为 `firmware/secrets.yaml` 已被忽略，不会泄露 Wi-Fi 密码）。
2. 在 GitHub 仓库的 **Actions** 页面运行 `Build Unsigned IPA (TrollStore)`（推送到 `main`/`master` 分支会自动触发）。
3. 构建完成后下载 Artifact 中的 `HumidifierCtrl-IPA` 并解压出 `HumidifierCtrl.ipa`。
4. 将 `.ipa` 发送到 iPhone，使用 **TrollStore** 打开并安装。
5. 打开 App 后默认连接 `humidifier-ctrl.local`，如局域网 mDNS 不可用，点击右上角齿轮改为设备 IP 即可。
