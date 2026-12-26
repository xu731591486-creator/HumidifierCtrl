# HumidifierCtrl — 普通加湿器智能恒湿升级方案

基于 **ESP32 + SHT30 温湿度传感器 + 1路 5V 光耦继电器**（ESPHome 固件）与 **iOS 原生 SwiftUI 控制端**（TrollStore 免签 IPA）的智能恒湿加湿器方案，支持**局域网直连**与**巴法云（Bemfa）免费外网远程控制**双模式切换。

---

## 1. 硬件接线参考（ESP32 30-Pin，USB 口朝下）

| 模块 | 引脚 / 线色 | ESP32 引脚 | 说明 |
| :--- | :--- | :--- | :--- |
| **SHT30 传感器** | 红（VCC） | `3V3`（右下第 1 脚） | 务必接 3.3V，勿接 VIN |
| | 黑（GND） | `GND`（右下倒数第 2 脚） | 共地 |
| | 白（SDA） | `D21`（GPIO21） | I2C 数据线（地址 `0x44`） |
| | 黄（SCL） | `D22`（GPIO22） | I2C 时钟线 |
| **1路 5V 继电器** | `IN`（控制） | `D23`（右上第 1 脚） | 底部 `L/H` 跳线帽插 **`H`**（高电平触发） |
| | `DC-` | `GND`（左下倒数第 2 脚） | 电源负 |
| | `DC+` | `VIN`（左下第 1 脚） | 5V 供电 |
| **加湿器电源线** | 串接火线 / 正极 | 继电器 `NO` + `COM` | `NC` 空置不接；务必先断电接线并绝缘 |

---

## 2. 巴法云（Bemfa Cloud）外网远程配置（免费）

1. 前往 [巴法云控制台](https://cloud.bemfa.com/) 注册/登录，切换到 **MQTT 设备云**（端口 `9501`）。
2. 新建以下 **2 个主题**：
   - `humctrl001`（用于接收手机远程控制指令）
   - `humstat004`（用于上报室内温湿度与设备状态）
3. 复制控制台顶部的 **私钥 UID**：
   - 填入本地 `firmware/secrets.yaml` 中的 `bemfa_uid` 字段（已被 `.gitignore` 忽略，不会上传 Git）后烧录/OTA 固件；
   - 打开 iOS App 点击右上角齿轮 → 在“巴法云外网远程设置”中粘贴同一个私钥 UID，即可在顶部切换 **局域网直连 / 外网远程 (巴法云)**。

---

## 3. 固件配置与烧录 / 无线 OTA（ESPHome）

1. 复制凭据模板为本地文件（不会提交到 Git）：
   ```powershell
   Copy-Item firmware\secrets.yaml.example firmware\secrets.yaml
   ```
2. 编辑 `firmware/secrets.yaml`，填入你的 2.4GHz Wi-Fi 名称、密码、OTA 密码以及巴法云私钥 `bemfa_uid`。
3. 编译并上传（首次用 USB 串口，后续可直接通过静态 IP `192.168.1.222` 无线 OTA）：
   ```powershell
   $env:ESPHOME_ESP_IDF_PREFIX="D:\idf"
   $env:ESPHOME_DATA_DIR="D:\AI_Cache\esphome"
   $env:PLATFORMIO_CORE_DIR="D:\AI_Cache\platformio"
   .\.venv\Scripts\esphome.exe run firmware\humidifier.yaml --device 192.168.1.222
   ```

---

## 4. 编译 iOS 控制端（TrollStore IPA）

- **Codemagic（推荐，约 1 分钟出包）**：项目根目录已配置 `codemagic.yaml`，在 Codemagic 选择 `main` 分支运行 `Build HumidifierCtrl IPA (TrollStore)`，下载 `HumidifierCtrl.ipa` 用 TrollStore 安装即可。
- **GitHub Actions**：仓库内亦保留 `.github/workflows/build-ipa.yml`，推送到 `main` 会自动触发。
- **网页快捷控制**：在家连路由器 2.4G 或 5G Wi-Fi 时，Safari 直接打开 `http://192.168.1.222` 也可直接中文控制。
