# 規格草案：原生語音的朗讀模型（TTS）改為選配

狀態：**方案 1 已實作（2026-11-10），待 kent 決定打包與發版**

決策紀錄：D1 方案 1（兩段式）；D2 新增 `sttReady`／`ttsReady`；D3 維持傳 `VOICE_TTS_BACKEND`，由辨識程式因檔案缺席自行降級；D4 維持重啟生效；D5 只改 macOS；D7 只 commit，不 push、不打包；D8 已由獨立 reviewer 審，無 blocker。
實作補充：來源綁定回報（`asset-source-observation.cjs`）原本固定 4 個資產，已改為另外接受 macOS 的 `[runtime, sttRoot]` 兩個資產形式，其他形狀仍拒絕。
已知既有行為（非本次引入）：沒有可用系統語音時，`playFallbackWebSpeech` 會 `resolve(false)` 後直接開始聆聽。
分支：`fix/native-voice-model-gating`（基於 `release/v0.3.0-beta.3`）
相關：同分支已完成的 A（失敗原因分開顯示）、B（開始前提示）見 `apps/web/runtime/native-voice-readiness.js`。

## 1. 問題

macOS 版在 `~/Library/Application Support/<app>/models/` 只裝了辨識模型（`whisper-small-en-mlx`），
朗讀模型（`kokoro-v1-fp16`）沒裝好時，**原生語音整個不啟動**，辨識也不能用。
畫面只顯示「未辨識到聲音」（A、B 已修正這個誤導，但「辨識被朗讀卡住」本身仍在）。

## 2. 現況：四層都把 TTS 當必要

| 層 | 位置 | 現在的行為 |
|---|---|---|
| 啟動檢查 | `apps/desktop/main.cjs` `launchPackagedRuntime()`：`required` 取 `effective` 全部 binding（STT + TTS） | 任一模型不是 `installed` 就丟 `NATIVE_MODELS_NOT_INSTALLED`，sidecar 不啟動 |
| 模型快照／租用 | `apps/desktop/managed-asset-lease.cjs` `prepareHybridVoiceAssets()`：逐 role 驗證並複製；`trustedVoice` 由 `profile.paths` 對應 `bindings[role]` 產生 | 缺任一 role 的 binding 會在 `bindings[role]` 取值時出錯；快照與預期環境變數都含 TTS 路徑 |
| 目錄與信任 | `apps/desktop/macos-model-catalog.cjs`、`bundled-voice-assets.cjs`：`modelBindings` 與 `sttChoices` 以 digest 釘住 | TTS 的 `onnxModel`、`onnxVoices` 是信任檔裡的必要欄位 |
| Sidecar | `native/python/voice_runtime/backend_registry.py` `capabilities()`：`ready = selected_stt is not None and selected_tts is not None` | 沒有 `VOICE_KOKORO_ONNX_*` 檔案 → `selectedTts: null` → `ready: false`、`degradedReason: BACKEND_UNAVAILABLE` |
| 前端 | `apps/web/runtime/electron-runtime.js` `_run()`：`native = capabilities.ready && selectedStt（或 selectedTts）` | `ready: false` 時辨識也走 fallback，Electron 下瀏覽器辨識被停用 → `STT_BACKEND_UNAVAILABLE` |

前端的朗讀 fallback 已存在：非 native 時回 `{ useSystemSpeech: true }`。所以只要上面前四層放行，**朗讀退回系統語音不需要新程式**。

## 3. 目標與非目標

目標
- G1：辨識模型就緒時，辨識可用；朗讀模型缺席時退回系統語音，並讓使用者看得到原因（沿用 A、B）。
- G2：朗讀模型裝好後，下次啟動升級為 Kokoro，不改使用者資料。

非目標
- 不改 Electron 安全設定（`contextIsolation`、`nodeIntegration`、`sandbox`）、IPC 白名單、音訊 0600 暫存目錄。
- 不放寬 digest 比對、不讓 sidecar 讀未驗證的路徑。
- 不改下載來源與安裝流程（`models:install`）。
- 不動 Windows 流程，除非 D5 決定同步。

## 4. 方案

**方案 1（建議）：兩段式啟動（STT-only tier）**
- 啟動時依已安裝狀態決定要綁哪些 role：STT 必備；TTS 兩個 role（`onnxModel`、`onnxVoices`）只在 Kokoro 已安裝時才綁。
- 只綁 STT 時：快照只含 STT 模型；`trustedVoice` 與預期環境變數省略 `VOICE_KOKORO_ONNX_*`。
- Sidecar：`ready` 改為只要 STT 可用即為真；`selectedTts` 為 `null` 時，TTS 請求由前端退回系統語音。
- 信任檔與 digest **不變**（只是少綁而已，綁的部分仍逐項比對）。

**方案 2：維持現狀，只靠 A、B**
- 不改核心。缺 Kokoro 時畫面清楚告知，使用者必須先裝完兩個模型。最安全，但辨識仍被朗讀卡住。

**方案 3：安裝時強制成套**
- 設定頁把 Kokoro 標為辨識的前置條件，辨識模型安裝完成前先一起安裝。不碰核心，但不解決「已存在的半裝狀態」。

## 5. 方案 1 的變更清單

1. `main.cjs`：`required` 改為「STT 必備 + 已安裝的 TTS」；產生 `launchedBindings` 時略過未安裝的 TTS role；`hybridBoundModelIds`／`hybridActiveModelIds` 只記實際綁定者。
2. `managed-asset-lease.cjs`：`prepareHybridVoiceAssets()` 接受部分 binding（以 role 集合驅動，而不是固定全部）；`trustedVoice` 只為已綁 role 產生路徑；對「沒綁的 role」的環境變數不得從父行程繼承（確認 `sidecar-environment.cjs` 會清除）。
3. `sidecar-environment.cjs`：預期環境變數與實際一致，缺 TTS 時不出現 `VOICE_KOKORO_ONNX_*`；`VOICE_TTS_BACKEND` 的處理見 D3。
4. `backend_registry.py`：`ready` 語意（見 D2）；`degradedReason` 在 TTS 缺席時要能區分（例如 `TTS_UNAVAILABLE`）而不是 `BACKEND_UNAVAILABLE`。
5. `runtime-contract.js`：若 D2 選「新增欄位」，需把欄位加進 `CAPABILITY_FIELDS` 並更新正規化與測試。
6. `native-voice-readiness.js`：`blockerMessage` 的「必要模型」改為只含辨識模型；缺 Kokoro 改為提示性文字（可繼續使用，朗讀用系統語音）。
7. 不動：`bundled-voice-trust.cjs` 與 digest、`models:install`。

## 6. 必須保持的不變條件（實作時逐條對照）

- I1：sidecar 只拿得到已通過 digest 驗證、且已綁定的模型路徑。
- I2：快照只含實際綁定的模型，其他 STT 包不複製、不暴露給子行程（現有註解：Only the selected STT choice … are snapshotted）。
- I3：語音流程順序「LLM 回覆 → 朗讀播放完成 → 才啟動辨識」在**系統語音**路徑下仍成立（`useSystemSpeech` 的完成事件必須被等待）。目前未驗證，需補測試。
- I4：載入後狀態與啟動時一致：啟動後才裝好的模型仍須重啟（`restartRequired`），不熱載入。
- I5：外部文字一律 `textContent`。

## 7. 測試計畫

新增
- 缺 Kokoro、STT 已裝：main 能啟動 sidecar，快照不含 Kokoro，環境變數不含 `VOICE_KOKORO_ONNX_*`。
- 缺 STT：仍丟 `NATIVE_MODELS_NOT_INSTALLED`（STT 必備不變）。
- Kokoro 與 STT 都在：行為與現在完全相同（回歸）。
- Sidecar：只有 STT 可用時 `ready` 與 `degradedReason` 符合 D2。
- 前端：STT-only 時辨識走 native、朗讀回 `useSystemSpeech`；順序不變條件 I3。
- 惡意情境：父行程環境變數注入 `VOICE_KOKORO_ONNX_MODEL` 時不得被採用。

需更新（現有 19 個測試檔涉及 binding／環境／readiness）：
`bundled-runtime-only`、`hybrid-managed-assets`、`managed-asset-lease`、`sidecar-environment`、`macos-model-catalog`、`main-runtime-health`、`test_backend_registry.py`、`test_runtime_capabilities.py` 等；實作前先逐一分類「語意改變」與「應維持」。

## 8. 風險與回滾

- 風險：`ready` 語意改變會影響 Windows 與既有健康檢查；快照與環境變數是安全邊界，改動需獨立審查（不由實作者自審）。
- 回滾：改動集中在上列 6 處，單一 commit 可還原；信任檔不動，所以不需重新簽章。

## 9. 待決策（逐項）

- **D1 方案**：1（兩段式）／2（只靠 A、B）／3（強制成套）？
- **D2 `ready` 語意**：(a) 改成「STT 可用即 ready」；(b) 保留 `ready`，新增 `sttReady`／`ttsReady` 欄位。(b) 較不破壞舊行為，但要改 capability 合約與白名單。
- **D3 `VOICE_TTS_BACKEND`**：缺 TTS 時是否仍傳 `kokoro-onnx`（由 sidecar 因檔案缺席而自行降級），或改傳空值？
- **D4 熱升級**：STT-only 啟動後裝好 Kokoro，是維持「必須重啟」，還是允許重啟 sidecar？建議維持重啟（I4）。
- **D5 範圍**：只改 macOS，或 Windows 一起（Windows 走同一個 `launchPackagedRuntime`）？
- **D6 UX**：缺 Kokoro 時，畫面是否在常駐位置顯示「朗讀使用系統語音」標示？
- **D7 發版**：修在 `release/v0.3.0-beta.3` 之上，還是另開 beta.4？重新打包與安裝前再問你。
- **D8 審查**：改動涉及安全邊界，是否找獨立 reviewer 審方向後才實作？
