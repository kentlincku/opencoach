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

## 本機語音模型（0.7.0）

Apple Silicon、macOS 13.4 以上可選。按側欄「本機語音與模型」可分別下載。已有辨識引擎時，新下載的辨識模型需手動開啟，切換到 INT8 會改用 CPU。關閉個別開關可立即切回系統服務，已安裝的模型仍保留。只有發起下載才需連網。系統服務可用性依裝置而異。

| 模型 | 下載量 | 安裝內容 | 使用方式 |
|---|---:|---|---|
| Whisper Tiny.en INT8 | 113 MiB | 英文編碼器、解碼器和詞表 | 整段辨識，最長 30 秒 |
| Whisper Base.en INT8 | 199 MiB | 英文編碼器、解碼器和詞表 | CPU |
| Whisper Small.en INT8 | 606 MiB | 英文編碼器、解碼器和詞表 | CPU |
| Whisper Large V3 Turbo INT8 | 538 MiB | 多語編碼器、解碼器和詞表 | CPU，固定辨識英文 |
| Kokoro v1.0 INT8 | 126 MiB | 模型、音色表、詞表和英文發音資料 | 聽示範或自動朗讀，按教練選音色與速度 |

安裝目錄在使用者資源庫的 `Application Support/OpenCoach Native/Models`。切勿混用舊版 MLX 或 FP16 檔案。安裝時檢查封存檔大小與 SHA-256，僅解出清單內檔案，再核對每個檔案。啟動服務前重新驗證。驗證失敗時不會啟動該模型。Kokoro 推論失敗可改由系統朗讀，Whisper 失敗則提示改用文字或切換引擎，錄音不重送。

辨識和朗讀程序各自按需啟動。宿主在預熱後 15 秒、首個推論後 30 秒、多次推論後 55 秒閒置時釋放，子程序另有 60 秒保護逾時。透過本機管線傳遞有大小上限的 PCM 與文字，不寫對話音檔。每次推論限時 45 秒。語音程序使用系統沙箱限制存取，無法套用時停止。此預覽版使用已棄用的 sandbox_init，公開發布前須評估替換及上游第三方授權。音色對應取自模型 metadata。系統聲音與 Kokoro 的音高、語調不保證相同。

### 重現與驗證

建置會下載固定 SHA-256 的 sherpa-onnx 1.12.29 靜態元件、對應原始碼與 ONNX Runtime 1.23.2。可透過 SHERPA_STATIC_ARCHIVE、SHERPA_SOURCE_ARCHIVE、ORT_ARCHIVE 指向三份已下載的封存檔。舊的 SHERPA_ARCHIVE 共用函式庫封存檔無法替代靜態元件。來源與授權見 Licenses 及 models.json。以下無頭檢查不會詢問麥克風權限。Tiny.en 與 Kokoro 是必備測試檔，另外三種辨識檔若缺少會顯示 SKIP。準備 models.json 的封存檔，以各自 folder 加 .tbz 命名，另取 Whisper 封存檔內 test_wavs/0.wav。

```sh
exe=".build/mac-native/OpenCoach Native.app/Contents/MacOS/OpenCoach"
"$exe" --self-test
"$exe" --check-voice /path/to/archives /path/to/test_wavs/0.wav
```

檢查會在臨時目錄驗證解壓、辨識已知句、用八種音色合成並辨識回文字、確認音色表損壞會遭拒絕。往返單字命中率只用於偵測重大退化。

## 範圍

Rust v1 已承接輪次有效性、英文過濾與跟讀計分。Swift 仍持有課程狀態及對話歷史。舊資料搬移與其他 Whisper 尺寸尚未移植。請保留原版。設計與完整驗收見 [原生架構](../../docs/proposals/native-core-architecture.md)。

## 0.3.0 原生加速預覽版

Apple Silicon macOS 13.4 起，側欄「推論模式」可切換以下選項。加速版內附固定版本的 Tiny.en 權重，可直接使用，不必先下載舊 INT8 模型。使用者若曾明確選用舊引擎或關閉舊模型，更新時保留原選擇。切換不會刪除既有下載或複製舊模型。

| 選項 | 編碼 | 解碼 |
|---|---|---|
| Core ML + CPU | Core ML，系統自動安排硬體 | CPU |
| Metal | whisper.cpp 的 Metal 後端 | Metal 後端 |
| Core ML + Metal | Core ML | Metal 後端 |
| CPU · Q8 | CPU | CPU |
| 系統或已下載的 INT8 | 原 Apple 或 ONNX 辨識流程 | 沿用原設定 |

Metal 模式允許運算圖內部分操作留在 CPU。Core ML 的編碼器使用獨立的浮點權重，不能由啟用 Core ML 推論出一定使用 Neural Engine。其他路徑與解碼器共用一份 Q8_0 GGML 資料。第一次使用可能有數秒的模型準備時間。錄音授權後才預熱，不會在 App 開啟時載入。

獨立的 WhisperAccelerator.app 使用 macOS App Sandbox，未要求網路與個人檔案存取權。模型隨程式碼簽署，外部不能指定模型路徑。只接受最長 30 秒的單聲道 16 kHz PCM。無法啟用選定後端時，宿主在同輪仍有效時最多改用內附的 CPU Q8 模型重試一次，並在側欄顯示變更。取消過的工作不重送。Kokoro 與舊版 Whisper INT8 仍使用既有隔離程序。

### 加速版建置與效能重測

另需 CMake 3.31，建置會核對 whisper.cpp、GGML 權重和 Core ML 封存檔的 SHA-256。可用 WHISPER_ARCHIVES 指定包含固定檔名的來源快取，詳見 accelerator/build.sh。以 OPENCOACH_ACCELERATED=0 在全新輸出目錄建置可略過加速包。

下列腳本只需 Python 標準函式庫作量測，不屬於 App 執行依賴。使用 models.json 中 Whisper 封存檔的 test_wavs 目錄，先量一次含啟動的請求，再交替重播兩段錄音，分別啟動每種模式，避免共用程序的峰值互相污染。

```sh
app=".build/mac-native/OpenCoach Native.app"
for mode in cpu coreml metal both; do
  python3 apps/macos/accelerator/benchmark.py "$app" /path/to/test_wavs "$mode"
done
python3 apps/macos/accelerator/benchmark.py "$app" /path/to/test_wavs int8 --int8-dir /path/to/verified-int8
```

## 0.4.0 Kokoro 分句播放

啟用 Kokoro 後，教練回答和「聽示範」共用同一條分句播放路徑，無須重新下載音色或權重。完整回覆仍須通過語言檢查。模型回傳逐句 PCM，首段就緒即送進播放器，後續句子和目前播放的句子可同時處理。這是句段層級串流，單一句子內仍須等該段合成完畢。

- 以英文句尾、引號和空白判斷邊界，處理常見稱謂、縮寫、小數和時間。超過 14 個以空白分隔的詞時優先在附近子句分段。規則可能未涵蓋所有英文縮寫。
- 只使用一個 Kokoro 程序、一條播放管線。播放中、已排程和正在合成的片段合計最多兩段。收到最後一段的播放完成通知後才結束這次朗讀。合成趕不上播放時仍可能有間隙。
- 取消、切換教練、重新開始都會停止目前工作並清空佇列。若中途合成失敗，等排入播放器的片段播完後，才以系統語音朗讀未排入的剩餘文字。

### 驗證

```sh
exe=".build/mac-native/OpenCoach Native.app/Contents/MacOS/OpenCoach"
"$exe" --self-test
"$exe" --check-stream /path/to/kokoro-int8-multi-lang-v1_0.tbz
```

第一項不需要模型，測分句、佇列上限、重複回呼、取消和錯誤回退。第二項先用 AVAudioEngine 離線渲染檢查相鄰緩衝區，再使用現有模型驗證流程與真實 Kokoro 比較三輪整段及分句合成，不會播放出聲。WHOLE 為整段就緒時間與音訊時長。STREAM 的 ready 是各段就緒時間，duration 是片段時長，predictedGap 依就緒時間及 24 kHz 播放時鐘估計供應不及的空檔。時間單位為秒，沒有計入 LLM、模型下載、裝置啟動及喇叭延遲。

## 0.5.0 Kokoro 自適應預取

同一個 CPU 程序依序合成。每次朗讀重新估計合成耗時與音訊長度的比值、每詞音訊秒數，後續以本段 60% 和歷史 40% 更新。首段就緒時，單段直接播放。多段則依首段比值增加 0 至 250 毫秒起播緩衝，使用播放器時鐘排程，同時繼續合成。停止會清除已排程的音訊。

播放及預取合計通常兩段。已有兩段時，若剩餘音訊低於下一段預估合成時間的 1.5 倍加 80 毫秒（門檻至多 4 秒），可提前合成第三段。含合成中的工作最多三段。這些參數是經驗值，4 秒是判斷門檻，實際音訊長度仍依句子而異。若合成持續慢於播放，仍可能有空檔。

沿用上述兩條驗證指令。0.5.0 的 --check-stream 改為交替執行 FIXED（0.4 的兩段上限、立即起播）及 ADAPT（自適應），各三輪。ready 為各段 PCM 就緒時間，onset 是首段就緒加上排程緩衝，predictedGap 是依音訊長度估計的空檔。peakBytes 統計已排程且模擬播放尚未結束的 Float32 單聲道完整緩衝區，未計入工作程序、IPC、裝置或整個 App 記憶體。另有獨立離線渲染銜接測試。這些數據不含實際喇叭延遲。

## 0.6.0 Kokoro CPU 與工作階段

- VoiceWorker 啟動時讀取線上邏輯 CPU 數。Kokoro 使用其一半（向上取整，上限 8，查詢失敗用 3）。8 是本機測試後的上限，其他硬體仍需個別驗證。Whisper 維持原來的 3。ORT 實際排程可能不同於設定值。
- 只修改 Kokoro 的桌面模型載入路徑。由 ORT 直接開啟沙箱內已驗證的模型，工作階段建立後才讀音色。保留 CPU arena 與 memory pattern 預設值，停用算子內執行緒忙等。未變更權重、音色、IPC、下載雜湊或沙箱。
- 上游 C API 未提供這些工作階段設定。建置用 kokoro-session.patch 修改固定版上游的一個 C++ 檔，先連結該物件再連結其餘靜態元件，仍共用一份動態 ORT。初次建置需要約 454 MiB 的語音相依封存檔。建議使用全新建置目錄，避免舊共用函式庫殘留。使用本機預覽版前無須重抓模型。
- 比較時以相同已驗證的解壓縮模型目錄，交替呼叫兩版簽署後的 worker。每次啟動新程序。第一句含程序及模型初始化，接著測四句。cpu 是五句與程序啟停累積的使用者及核心 CPU 秒數，peakMiB 是 macOS wait4 記錄的單一子程序峰值 RSS。PCM 雜湊供觀察，跨執行不保證相同。避免在推論比較時同步建置。

```sh
python3 apps/macos/benchmark-kokoro.py "OpenCoach Native.app/Contents/MacOS/VoiceWorker" /path/to/kokoro-int8-multi-lang-v1_0
```

## 0.7.0 本機練習流程

1. 跟讀可以輸入文字，或手動錄音並結束。勾選「停頓 1.2 秒後送出」後，必須先偵測到持續說話，靜音才會結束錄音。此判斷使用音量門檻，背景聲或思考停頓可能誤判。可改用手動模式。
2. 在 Apple 本機對話中按「開始連續對話」才會進入連續收音。每輪教練回覆經檢查並播放完畢後才再錄音。按 Esc、停止、切換教練或課程、離開 App、收音或生成失敗即停止連續模式。切換其他 App 時不會自動恢復麥克風。可用「跟讀回覆」改練上一段教練文字。
3. 啟用 Kokoro 和自動朗讀時，生成回覆期間可預先載入模型。預熱不提交任何文字。收到記憶體警告時，序列佇列會在當前呼叫完成後釋放程序，壓力持續時不做預熱。朗讀中的 PCM 由播放佇列保存。已下載模型不會因此刪除。
4. 在「本機語音與模型」下載、取消、切換或移至垃圾桶。只有內建 Tiny.en Q8 支援 Core ML 和 Metal。其他 INT8 模型各自有固定下載雜湊與檔案清單，啟動前重新核對。下載取消若已進入解壓或校驗階段，會在下次取消檢查時結束。先以內建辨識搭配系統朗讀使用，可免下載模型。
5. 在「教練、課程與備份」可改教練、調整聲音及編輯或新增課程。匯入原生版 JSON 後可先檢視，套用前驗證版本、教練識別碼、課程、進度關聯、字串和資料量。套用會開始新對話。備份不含錄音、對話、憑證或模型，無法讀取 Electron 的快照。
6. 原生版不會取代舊版或自動移轉帳號。請先保留原 App。若需要回退，先匯出新版練習資料，再開啟原 App。較早版本不會顯示自訂課程與教練。

## 0.8.0 本機 Qwen4 與數位端到端測試

先啟動自己信任的本機推論服務，再選「Qwen4 本機」。預設使用 Splash 的 8001 埠，亦可手動選 oMLX 的 8000 埠。兩者均限定 127.0.0.1 的 /v1/chat/completions。請確認該埠由自己的服務占用。請求含教練指示、課程目標、最近八則對話和這次回答的文字。語音留在 App 的本機語音管線。App 不啟動伺服器、不保存金鑰、不跟隨轉址。服務失敗或回傳模型不符時停止連續模式，保留輸入供重試。更換服務會重設對話。

Splash 請用 Qwen4-35B-A3B-SC117-UD-Q4_K_M 作為 served-model-name，oMLX 請用 Qwen4-35B-A3B-abliterated-UD-Q4_K_M。亦接受服務回報 SC117/Qwen4-35B-A3B-abliterated-UD-GGUF:UD-Q4_K_M。名稱核對無法獨立驗證伺服器實際載入的權重。

在包含解壓後 App 與 Kokoro 原始模型封存檔的目錄，啟動上述 Splash 後執行以下指令。最後一個參數必須是尚未存在的目錄。

```sh
"./OpenCoach Native.app/Contents/MacOS/OpenCoach" --self-test
"./OpenCoach Native.app/Contents/MacOS/OpenCoach" --e2e-qwen kokoro-int8-multi-lang-v1_0.tbz ./conversation-01
```

測試會在暫存區安裝並驗證 Kokoro，以兩段合成 WAV 走停頓偵測、內建 Whisper CPU、Qwen4 和 Kokoro 分句，再由 AVAudioEngine 離線輸出。第二輪須回想第一輪的運動。驗收也包含回聽辨識、下一輪收音順序、獨立進度還原與取消。成功才寫入 report.json。保留四個 WAV 供檢查。模型回答有變異，單字命中率只檢查詞彙覆蓋。此測試不開視窗、不開麥克風、不播出聲音，不衡量硬體延遲或實時播放緩衝。

在輸出目錄後加上 `--omlx` 可單獨指定 oMLX。另一次測試可在 Splash 已停止且 8001 埠空置時加上 `--expect-unavailable`，確認生成失敗會保留轉錄、停止連續收音且不播放。此負向測試以結束碼與 PASS 訊息驗收。

### 使用相同 WAV 比較 Qwen4 語音對話的 Whisper 後端

在上述數位測試的輸出目錄參數之後，可選擇加上 `--whisper cpu`、`--whisper coreml`、`--whisper metal` 或 `--whisper both`。可再指定先前輸出的目錄，以重用 student-1.wav 和 student-2.wav。數位測試拒絕回退，若指定後端未能啟動便失敗。一般 App 的 CPU 回退政策不變。

在專案根目錄執行下列指令。需有已載入 Qwen4 的本機 Splash，並先確認 8001 埠由自己啟動的服務使用。輸出需為新目錄。Python 僅使用標準函式庫，記憶體取樣使用 macOS libproc。

```sh
server_pid="$(/usr/sbin/lsof -nP -t -iTCP:8001 -sTCP:LISTEN)"
python3 apps/macos/benchmark-qwen.py "$exe" kokoro-int8-multi-lang-v1_0.tbz ./comparison-01 "$server_pid"
```

fixtures 先產生一組 WAV 並暖機，排除於統計。四組順序交錯，每個後端各占一次第一至第四順位。每個 App 程序完成兩輪、回聽、進度與取消測試。程式核對後端啟動訊息和測試音檔。記憶體原始資料每列是系統 uptime、App 程序樹、Splash 程序樹。各 PID 依序記錄名稱、RSS 位元組與 physical footprint 位元組。以 report.json 的 uptimeOrigin 加上第一輪 listen 至第二輪 reopened 界定對話區間。先在每個取樣點加總各程序，再對時間取峰值。RSS 可能重複計入共享頁，footprint 也不代表整機或獨立 GPU 的用量。

## 0.9.0 Qwen4 串流與 Kokoro 分句預合成

選擇 Splash 的「Qwen4 本機」並啟用 Kokoro 與自動朗讀時，App 會要求 SSE 串流回覆。偵測到下一個單字並確認句界後，可按順序預合成最多兩段。縮寫、小數及尚無後文的片段等待更多文字。若回答只有一句，仍可在全文驗證後正常合成。oMLX、系統語音或純文字沿用完整回答流程。

串流每個事件都核對請求識別碼和模型，須有 stop 與 [DONE]。所有預合成音訊均留在記憶體。全文通過英文檢查、輪次確認、音色和語速以及分段文字比對後，才可送往原有播放佇列。中斷、生成錯誤或語言修正會丟棄未確認的音訊。串流失敗時不自動改用其他模型或重送。

將上一節 benchmark-qwen.py 指令最後加上 `--compare-stream`，並指定全新量測目錄。固定 Whisper Metal 和同一組 WAV，先以一般設定暖機，再以溫度 0 交錯測試四組，每組兩次各含兩輪。測試用 CLI 可在 `--whisper metal` 和選用的音檔目錄後加上 `--serial` 或 `--stream`。一般使用維持溫度 0.2。串流組在原有取消測試之外也會在預合成啟動後取消一次。

report.json 的時間以秒表示。previewStart 為開始預合成，previewPCM 為首段預合成傳回，previewAccepted 表示最終分段與預合成相符，previewUsed 表示實際採用首段預合成音訊。llm 是完整回答通過檢查後進入播放管線，firstPCM 是第一段可交給離線播放器的時間。以 firstPCM 減 endpoint 比較可送播延遲，另加 plannedLead 可估計播放排程等待。完整渲染耗時以 rendered 減 endpoint 計算。此數據不含實體輸出。測量時亦應核對兩流程的回答和分句，生成內容不同會影響比較。

## 0.10.0 重聽加速與記憶體回收

實測提早用問號與驚嘆號判斷句界未能穩定改善新回答的延遲，保留 0.9 版本的後文確認與全文驗證。

Kokoro 合成成功並通過驗證的 PCM 片段限本次練習使用，依模型版本、文字 UTF-8、音色、實際語速查找。只留在記憶體，最多 24 段及 2 MiB 的 PCM，容量不含索引。優先淘汰最久沒用的片段。60 秒未寫入或命中時，或換課、重設練習、切換 Kokoro、釋放模型或記憶體壓力升高時清除。壓力回復正常後才重新收錄。不快取學生錄音、模型回答請求或未確認的預合成片段。

將 benchmark-qwen.py 的最後一個選項換為 `--compare-cache`，以四組交錯順序測量。固定同一組輸入 WAV、Whisper Metal、Qwen4 和 Kokoro。測試用 `--previous` 採 0.9 的等候後文策略並停用快取，`--tuned` 啟用快取。兩者均走串流生成，並重播第二輪教練回答。新版額外關閉快取再合成完全相同的文字，供同句比較。重播不重新呼叫 Qwen4，計時起點是教練文字交給播放管線。重播、回聽與取消均排除於雙輪對話的記憶體峰值。

report.json 中 replay 記錄重播，sameTextControl 記錄額外的同句對照。cacheHits 為命中片段數，缺少即零。identicalPCM 比較每個送入播放器的原始 Float32 片段，identicalRender 另比較 AVAudioEngine 無聲渲染輸出。match 為 Whisper 回聽單字命中率。首次新句與重複句的效益需分開解讀。

數位測試在每一段音訊完全排空後使用新的離線渲染引擎。這可避免接續極快的重播片段時，已排空的節點因預讀插入靜音。每段輸出與原始 PCM 必須逐位元組相等，快取全部命中時也會核對重播與首次渲染的完整輸出相等。實體播放仍使用同一個持續運作的佇列，連續緩衝的離線驗證另見 `--check-stream`。

## 0.11.0 Kokoro 原生推論

使用 Qwen4、Whisper 和 Kokoro 自動朗讀時，結束收音後就開始準備 Kokoro，與轉錄重疊。尚未產生文字時只啟動工作階段。若轉錄取消或失敗，停止這次準備。原有模型逐檔驗證、沙箱、記憶體壓力控制及回覆驗證仍適用。手動結束錄音時也會啟動準備。

僅 Kokoro 的桌面工作階段採用 ORT_ENABLE_BASIC 並停用權重預打包，維持停用忙等。執行緒採線上 CPU 數的一半向上取整，上限由 8 改為 5，查詢失敗採 3。對測試機測得的取捨未必適用其他機器。ORT 版本及模型權重未變。新的 C++ 介接在準備時開啟 voices.bin，核對長度及 54 × 510 × 256 的模型配置。每段只取該音色及長度所需的 256 個 Float32 數值，串行推論結束前保持有效。檔案仍須先通過全檔驗證，資料不符時拒絕載入。不同模型布局須先調整介接。

在專案根目錄使用 0.11 與 0.10 解壓後的主程式，啟動本機 Splash，設定下列路徑後重測。請指定尚未存在的輸出目錄。

```sh
server_pid="$(/usr/sbin/lsof -nP -t -iTCP:8001 -sTCP:LISTEN)"
python3 apps/macos/benchmark-qwen.py "$new_exe" kokoro-int8-multi-lang-v1_0.tbz ./engine-01 "$server_pid" --compare-engine "$old_exe"
```

每版四次，每次兩輪，交錯順序為 AB、BA、AB、BA，使用同一對輸入 WAV。測試選擇 Whisper Metal 和 Splash 串流，驗證實際取用預合成音訊，遇到重播快取命中即失敗。以 previewPCM 減 previewStart 量測首次合成等待，以 firstPCM 減 endpoint 表示判停後至可送播。新版日誌列出模型目錄校驗時間。另可直接啟動已簽署的 VoiceWorker 進行相同短句比較，使用 kokoro-timing 代替 kokoro 可在 stderr 讀到 ready 訊號，stdin 與 stdout 不變。程序初始化時間不包含 App 的模型目錄驗證。

固定短句驗證可在兩版已簽署且完整的 App 中執行。使用已核對 models.json 的 Kokoro 解壓目錄，各啟動六個新程序，每次第一句包含程序與模型啟動，第二和第三句測量同一程序後續推論。程序啟動前未清除系統檔案快取，沒有使用 App 的片段快取或重播。

```sh
python3 apps/macos/benchmark-kokoro.py --compare-first "$old_worker" "$new_worker" "$model_dir"
```
