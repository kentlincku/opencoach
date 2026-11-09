(function exposeNativeVoiceReadiness(root, factory) {
  const common = typeof module === 'object' && module.exports;
  const exports = factory();
  if (common) module.exports = exports;
  if (root) root.VoiceNativeReadiness = Object.freeze(exports);
}(typeof globalThis !== 'undefined' ? globalThis : this, function createNativeVoiceReadiness() {
  'use strict';

  // Pure, read-only helpers. They never start, stop or configure the native runtime;
  // they only turn the already-exposed model overview and capability snapshot into
  // text the user can act on. All returned text is rendered with textContent.

  const SETTINGS_HINT = '請到「設定 → 語音模型」安裝';
  const RESTART_HINT = '請完全結束 App（Cmd+Q）後重新開啟';
  const TYPE_HINT = '也可以直接在下方打字練習';

  function modelLabel(model) {
    const name = typeof model?.name === 'string' && model.name ? model.name : model?.modelId;
    return String(name || '未知模型');
  }

  // Which models must be active for native speech to launch: the selected STT pack, plus
  // every TTS pack except on macOS, where synthesis is optional (system speech stands in).
  // Returns null when this check does not apply.
  function assessNativeModels(overview) {
    if (!overview || typeof overview !== 'object' || overview.mode !== 'runtime-only'
        || !Array.isArray(overview.models)) return null;
    const selectedStt = overview.stt?.selectedModelId ?? null;
    const ttsOptional = overview.platform === 'darwin';
    const required = overview.models.filter(model => model && ((model.kind === 'tts' && !ttsOptional)
      || (model.kind === 'stt' && selectedStt !== null && model.modelId === selectedStt)));
    const missing = [], restart = [];
    for (const model of required) {
      if (model.state === 'active') continue;
      (model.state === 'installed' ? restart : missing).push(model);
    }
    return Object.freeze({ required, missing: Object.freeze(missing), restart: Object.freeze(restart) });
  }

  // Message to show BEFORE a voice session starts, or null when nothing blocks it.
  // Recognition readiness, tolerating capability snapshots that predate per-capability flags.
  function recognitionReady(capabilities) {
    return Boolean(capabilities && (capabilities.sttReady ?? capabilities.ready) === true);
  }

  // A runtime whose recognition is already ready is never blocked, whatever the overview says.
  function blockerMessage({ overview = null, capabilities = null } = {}) {
    if (recognitionReady(capabilities)) return null;
    const assessment = assessNativeModels(overview);
    if (!assessment) return null;
    if (assessment.missing.length) {
      return `⚠️ 語音模型尚未安裝：${assessment.missing.map(modelLabel).join('、')}。${SETTINGS_HINT}，完成後${RESTART_HINT}。${TYPE_HINT}。`;
    }
    if (assessment.restart.length) {
      return `⚠️ 語音模型已安裝，但要重新啟動才會生效。${RESTART_HINT}。${TYPE_HINT}。`;
    }
    return null;
  }

  // Message for a finished-but-empty or failed transcription. `empty` is a real
  // "recognised nothing" result; anything else is a failure the user must not mistake
  // for silence.
  function transcriptionFailureMessage({ runtimeKind = null, capabilities = null, overview = null, failed = false } = {}) {
    if (runtimeKind === 'electron' && capabilities && !recognitionReady(capabilities)) {
      const blocked = blockerMessage({ overview, capabilities });
      if (blocked) return blocked;
      return `⚠️ 原生語音辨識尚未就緒。${RESTART_HINT}；若仍無法使用，${TYPE_HINT}。`;
    }
    if (failed) return `⚠️ 語音辨識發生錯誤，請再試一次；若持續發生，${RESTART_HINT}。${TYPE_HINT}。`;
    return '💡 未辨識到聲音，請再說一次或直接在下方打字！';
  }

  return Object.freeze({ assessNativeModels, blockerMessage, transcriptionFailureMessage });
}));
