# Android Auto Reboot Tool

一個用於 Android 設備自動化重啟測試的 PowerShell GUI 工具。

## 功能特色

- **ADB 自動重啟測試** - 自動執行多次設備重啟循環
- **多設備支援** - 同時測試多個 ADB 設備（USB / Wi-Fi）
- **Fastboot 壓力測試** - bootloader 模式下的循環重啟測試
- **自動截圖** - 每次重啟後自動擷取設備畫面
- **Logcat 關鍵字搜尋** - 自動檢查重啟後的 log 內容
- **Ping 測試** - 驗證設備網路連線狀態
- **Wi-Fi ADB 連接** - 支援無線 ADB 連接與自動重連

## 系統需求

- Windows 10/11
- PowerShell 5.1 或更高版本
- ADB (Android Debug Bridge) 已安裝並加入 PATH
- **需要以系統管理員身分執行**

## 快速開始

### 方法一：直接執行
```powershell
# 以系統管理員身分開啟 PowerShell
.\reboot_tool_gui.ps1
```

### 方法二：使用批次檔
雙擊 `launcher_gui.bat` 自動以管理員權限啟動。

## 使用說明

### ADB Reboot 標籤頁

1. **Device Selection** - 選擇要測試的設備
   - 點擊 `Refresh` 掃描已連接的 ADB 設備
   - 勾選 `Use` 欄位選擇要測試的設備
   - `Per-Device` 欄位可為個別設備設定重啟次數

2. **Test Configuration** - 測試設定
   - `Default Reboots` - 預設重啟次數
   - `Enable Ping` - 啟用 ping 測試（需填入 Target IP）
   - `Auto Shot` - 每次重啟後自動截圖
   - `Monitor Delay(s)` - 每次重啟前的等待時間
   - `Logcat` - 搜尋的 log 關鍵字（逗號分隔）

3. **Execution** - 執行控制
   - `Start Test` - 開始測試
   - `Stop Test` - 停止測試
   - `Screenshot` - 手動截圖

### Fastboot Stress 標籤頁

用於 bootloader 模式下的壓力測試：
1. 設定 `Fastboot Delay` 間隔時間
2. 點擊 `START` 開始
3. 如設備不在 fastboot 模式，會自動透過 ADB 重啟到 bootloader

## 配置常數

可在腳本開頭的 `$script:CONFIG` 區塊調整：

```powershell
$script:CONFIG = @{
    JobTimerIntervalMs = 5000        # Timer 間隔 (ms)
    WifiReconnectTimeoutSec = 90     # WiFi 重連超時 (秒)
    UsbReconnectTimeoutSec = 120     # USB 重連超時 (秒)
    AdbConnectTimeoutSec = 60        # ADB WiFi 連接超時 (秒)
    PostWifiDelaySec = 60            # 非 NW_ WiFi 延遲 (秒)
    MaxPingAttempts = 10             # Ping 最大嘗試次數
    LogcatMaxLines = 2000            # Logcat 最大讀取行數
    MinScreenshotBytes = 1024        # 截圖最小有效大小 (bytes)
}
```

## 輸出檔案

所有輸出檔案儲存於 `logs/` 目錄：
- `reboot_gui_YYYYMMDD_HHmmss.txt` - ADB 測試日誌
- `fastboot_gui_YYYYMMDD_HHmmss.txt` - Fastboot 測試日誌
- `auto_screencap_*.png` - 自動截圖
- `screencap_*.png` - 手動截圖

## 常見問題

### Q: 找不到 ADB 設備？
確認：
1. 設備已開啟 USB 偵錯
2. 已安裝設備驅動程式
3. ADB 已加入系統 PATH

### Q: Wi-Fi ADB 連接失敗？
1. 確認設備與電腦在同一網路
2. 設備需先透過 USB 執行 `adb tcpip 5555` 或 `adb tcpip 8888`
3. 使用工具內建的 Wi-Fi 連接功能

### Q: 腳本無法執行？
以系統管理員身分執行：
```powershell
Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
.\reboot_tool_gui.ps1
```

## 授權

內部工具，僅供測試使用。
