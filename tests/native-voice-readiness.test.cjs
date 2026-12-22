'use strict';
// Pure UI-text policy: a missing or not-yet-active native model must never be reported
// as "heard nothing", and a ready runtime must never be blocked.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { assessNativeModels, blockerMessage, transcriptionFailureMessage } = require('../apps/web/runtime/native-voice-readiness.js');
const { loadRuntimeScripts } = require('./fixtures/browser-runtime-scripts.cjs');

const root = path.resolve(__dirname, '..');
const model = (modelId, kind, state, extra = {}) => ({ modelId, name: modelId, kind, state, ...extra });
const overview = (models, selectedModelId = 'whisper-small-en-mlx', platform = 'win32') => ({
  version: 1, mode: 'runtime-only', platform, models, stt: { selectedModelId },
});
const ready = { ready: true, selectedStt: 'mlx-whisper', selectedTts: 'kokoro-onnx' };
const unready = { ready: false, selectedStt: null, selectedTts: null, degradedReason: 'INVALID_CAPABILITY_RESPONSE' };

test('NV01 missing TTS pack blocks voice and names the model and the settings path', () => {
  const message = blockerMessage({
    overview: overview([model('whisper-small-en-mlx', 'stt', 'active'), model('kokoro-v1-fp16', 'tts', 'missing')]),
    capabilities: unready,
  });
  assert.match(message, /kokoro-v1-fp16/);
  assert.match(message, /語音模型/);
  assert.doesNotMatch(message, /未辨識到聲音/);
});

test('NV02 only the selected STT pack is required, not every STT pack', () => {
  const result = assessNativeModels(overview([
    model('whisper-small-en-mlx', 'stt', 'active'),
    model('whisper-tiny-en-mlx', 'stt', 'missing'),
    model('whisper-large-v3-turbo-mlx', 'stt', 'missing'),
    model('kokoro-v1-fp16', 'tts', 'active'),
  ]));
  assert.equal(result.missing.length, 0);
  assert.equal(result.restart.length, 0);
  assert.equal(blockerMessage({ overview: overview([model('whisper-small-en-mlx', 'stt', 'active'),
    model('whisper-tiny-en-mlx', 'stt', 'missing'), model('kokoro-v1-fp16', 'tts', 'active')]), capabilities: unready }), null);
});

test('NV03 installed-but-not-active asks for a restart instead of reinstall', () => {
  const message = blockerMessage({
    overview: overview([model('whisper-small-en-mlx', 'stt', 'active'), model('kokoro-v1-fp16', 'tts', 'installed')]),
    capabilities: unready,
  });
  assert.match(message, /重新啟動/);
  assert.doesNotMatch(message, /尚未安裝/);
});

test('NV04 a ready runtime is never blocked, whatever the overview says', () => {
  assert.equal(blockerMessage({
    overview: overview([model('whisper-small-en-mlx', 'stt', 'installed'), model('kokoro-v1-fp16', 'tts', 'missing')]),
    capabilities: ready,
  }), null);
});

test('NV05 non runtime-only modes and malformed input never block', () => {
  for (const value of [null, undefined, {}, { mode: 'managed', models: [] }, { mode: 'runtime-only' }, { mode: 'runtime-only', models: 'x' }]) {
    assert.equal(blockerMessage({ overview: value, capabilities: unready }), null);
  }
  assert.equal(blockerMessage(), null);
});

test('NV06 transcription: genuine empty result keeps the silence wording', () => {
  assert.match(transcriptionFailureMessage({ runtimeKind: 'electron', capabilities: ready, failed: false }), /未辨識到聲音/);
  assert.match(transcriptionFailureMessage({ runtimeKind: 'browser' }), /未辨識到聲音/);
});

test('NV07 transcription: thrown error with a ready runtime is reported as a failure, not silence', () => {
  const message = transcriptionFailureMessage({ runtimeKind: 'electron', capabilities: ready, failed: true });
  assert.match(message, /發生錯誤/);
  assert.doesNotMatch(message, /未辨識到聲音/);
});

test('NV08 transcription: native runtime not ready explains the missing model', () => {
  const message = transcriptionFailureMessage({
    runtimeKind: 'electron', capabilities: unready, failed: false,
    overview: overview([model('whisper-small-en-mlx', 'stt', 'active'), model('kokoro-v1-fp16', 'tts', 'missing')]),
  });
  assert.match(message, /kokoro-v1-fp16/);
  assert.doesNotMatch(message, /未辨識到聲音/);
});

test('NV09 transcription: native runtime not ready without model info still says so', () => {
  const message = transcriptionFailureMessage({ runtimeKind: 'electron', capabilities: unready, failed: false, overview: null });
  assert.match(message, /尚未就緒/);
  assert.doesNotMatch(message, /未辨識到聲音/);
});

test('NV10 packaged page loads the helper before inline UI code and exposes it', () => {
  const html = fs.readFileSync(path.join(root, 'apps/web/index.html'), 'utf8');
  const context = vm.createContext({ console, setTimeout, clearTimeout, AbortController, URL, TextEncoder, TextDecoder });
  loadRuntimeScripts(context, html, root, {});
  assert.equal(vm.runInContext('typeof VoiceNativeReadiness.blockerMessage', context), 'function');
  assert.equal(vm.runInContext('Object.isFrozen(VoiceNativeReadiness)', context), true);
});

test('NV11 UI uses the helper and renders its text with textContent only', () => {
  const html = fs.readFileSync(path.join(root, 'apps/web/index.html'), 'utf8');
  assert.match(html, /VoiceNativeReadiness\.blockerMessage/);
  assert.match(html, /VoiceNativeReadiness\.transcriptionFailureMessage/);
  assert.match(html, /getElementById\("micNotice"\)\.textContent = blocker/);
  assert.match(html, /getElementById\("micNotice"\)\.textContent = notice/);
});

test('NV12 macOS: a missing TTS pack does not block voice (system speech stands in)', () => {
  const mac = overview([model('whisper-small-en-mlx', 'stt', 'active'), model('kokoro-v1-fp16', 'tts', 'missing')],
    'whisper-small-en-mlx', 'darwin');
  assert.equal(assessNativeModels(mac).missing.length, 0);
  assert.equal(blockerMessage({ overview: mac, capabilities: unready }), null);
});

test('NV13 macOS: a missing STT pack still blocks, and names only the STT model', () => {
  const message = blockerMessage({
    overview: overview([model('whisper-small-en-mlx', 'stt', 'missing'), model('kokoro-v1-fp16', 'tts', 'missing')],
      'whisper-small-en-mlx', 'darwin'),
    capabilities: unready,
  });
  assert.match(message, /whisper-small-en-mlx/);
  assert.doesNotMatch(message, /kokoro/);
});

test('NV14 other platforms keep requiring the TTS pack', () => {
  const win = overview([model('whisper-small-en-mlx', 'stt', 'active'), model('kokoro-v1-fp16', 'tts', 'missing')],
    'whisper-small-en-mlx', 'win32');
  assert.match(blockerMessage({ overview: win, capabilities: unready }), /kokoro-v1-fp16/);
});

test('NV15 recognition-only readiness is not blocked and is not reported as failure', () => {
  const sttOnly = { ready: false, sttReady: true, ttsReady: false, selectedStt: 'mlx-whisper', selectedTts: null };
  assert.equal(blockerMessage({ overview: overview([model('whisper-small-en-mlx', 'stt', 'installed')]), capabilities: sttOnly }), null);
  assert.match(transcriptionFailureMessage({ runtimeKind: 'electron', capabilities: sttOnly, failed: false }), /未辨識到聲音/);
});
