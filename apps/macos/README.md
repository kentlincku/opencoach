# OpenCoach Native · macOS Preview

此目標與 Electron App 分開建置。使用 SwiftUI、Rust 靜態函式庫及 Apple 系統服務。預覽版使用獨立的偏好設定，僅儲存教練選擇和課程完成狀態。切換課程、模式、教練或重新開始會清空當前對話。

## 本機建置

在 Apple Silicon Mac 安裝含 macOS 26 或更新 SDK 的 Xcode、Rust/Cargo、Node.js 22。在專案根目錄執行：

```sh
bash apps/macos/build.sh
```

預設產物在 `.build/mac-native/`。有受管環境時使用 `AAF_BUILD_DIR` 和 `CARGO_TARGET_DIR`。Node 只在建置階段讀取現有教練及課程資料。Rust 無外部相依。輸出為 ad-hoc 簽署的本機預覽版，未公證。建置腳本執行 Rust 測試、簽章驗證與打包後的無頭自測。

## 試用

1. 開啟 OpenCoach Native，點「聽示範」。跟讀模式可輸入原句按「比對」，也可以按「錄音」後說出原句，再按「結束錄音」。比對的是單字命中率，未評估音素或語調。
2. 按「完成本課」解鎖下一課。關閉並重開以檢查進度。切換教練可以更改語速、音高、聲音偏好及對話提示詞。
3. 若 macOS 26 以上的 Apple Intelligence 已就緒，可切到「Apple 本機對話」。在生成中取消或換課，舊回答不應顯示或播放。無系統模型時可使用跟讀。
4. 語音需要麥克風、語音辨識權限及可用的裝置端美式英文辨識服務。拒絕權限時改用文字，沒有雲端備援。

## 範圍

Rust v1 已承接輪次有效性、英文過濾與跟讀計分。Swift 仍持有課程狀態及對話歷史。教練編輯、課程匯入匯出、舊資料搬移、外部 LLM、Whisper、Kokoro 與連續免按鍵收音尚未移植。請保留原版。設計與完整驗收見 [原生架構](../../docs/proposals/native-core-architecture.md)。
