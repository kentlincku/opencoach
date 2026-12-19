# OpenCoach Native · macOS Preview

此目標與 Electron App 分開建置。使用 SwiftUI、Rust 靜態函式庫及 C++ 推論程序。預覽版使用獨立的偏好設定，儲存教練選擇、課程完成狀態及語音引擎偏好。切換課程、模式、教練或重新開始會清空當前對話。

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
4. 錄音需要麥克風權限。Apple 辨識另需語音辨識權限與裝置端美式英文支援。拒絕權限時改用文字，沒有雲端備援。

## 本機語音模型（0.2.0）

Apple Silicon、macOS 13.4 以上可選。側欄的兩個下載鍵各自獨立，安裝後自動選用。關閉個別開關可立即切回系統服務，已安裝的模型仍保留。只有發起下載才需連網。系統服務可用性依裝置而異。

| 模型 | 下載量 | 安裝內容 | 使用方式 |
|---|---:|---|---|
| Whisper Tiny.en INT8 | 113 MiB | 英文編碼器、解碼器和詞表 | 按錄音再按結束，或達 30 秒自動結束，整段辨識 |
| Kokoro v1.0 INT8 | 126 MiB | 模型、音色表、詞表和英文發音資料 | 聽示範或自動朗讀，按教練選音色與速度 |

安裝目錄在使用者資源庫的 `Application Support/OpenCoach Native/Models`。切勿混用舊版 MLX 或 FP16 檔案。安裝時檢查封存檔大小與 SHA-256，僅解出清單內檔案，再核對每個檔案。啟動服務前重新驗證。驗證失敗時不會啟動該模型。Kokoro 推論失敗可改由系統朗讀，Whisper 失敗則提示改用文字或切換引擎，錄音不重送。

兩個 VoiceWorker 各自按需啟動，60 秒閒置後退出。透過本機管線傳遞有大小上限的 PCM 與文字，不寫對話音檔。每次推論限時 45 秒。語音程序使用系統沙箱限制存取，無法套用時停止。此預覽版使用已棄用的 sandbox_init，公開發布前須評估替換及上游第三方授權。音色對應取自模型 metadata。系統聲音與 Kokoro 的音高、語調不保證相同。

### 重現與驗證

建置會下載固定 SHA-256 的 sherpa-onnx 1.12.29，僅保留 arm64 的 C API 與 ONNX Runtime 1.23.2。可透過 SHERPA_ARCHIVE 指向已下載的封存檔。來源與授權見 Licenses 及 models.json。以下無頭檢查不會詢問麥克風權限。準備 models.json 的兩個封存檔，以各自 folder 加 .tbz 命名，另取 Whisper 封存檔內 test_wavs/0.wav。

```sh
exe=".build/mac-native/OpenCoach Native.app/Contents/MacOS/OpenCoach"
"$exe" --self-test
"$exe" --check-voice /path/to/archives /path/to/test_wavs/0.wav
```

檢查會在臨時目錄驗證解壓、辨識已知句、用八種音色合成並辨識回文字、確認音色表損壞會遭拒絕。往返單字命中率只用於偵測重大退化。

## 範圍

Rust v1 已承接輪次有效性、英文過濾與跟讀計分。Swift 仍持有課程狀態及對話歷史。教練編輯、課程匯入匯出、舊資料搬移、外部 LLM、其他 Whisper 尺寸與連續免按鍵收音尚未移植。請保留原版。設計與完整驗收見 [原生架構](../../docs/proposals/native-core-architecture.md)。
