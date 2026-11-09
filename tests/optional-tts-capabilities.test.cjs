'use strict';
// Recognition must not wait for the optional synthesis pack. Pure contract/adapter controls.
const test = require('node:test');
const assert = require('node:assert/strict');
const { normalizeRuntimeCapabilities } = require('../apps/web/runtime/runtime-contract.js');
const { ElectronRuntime } = require('../apps/web/runtime/electron-runtime.js');
const { createRuntime } = require('../apps/web/runtime/create-runtime.js');

const base = {
  protocol: 1, platform: 'darwin', arch: 'arm64', sttBackends: ['mlx-whisper'], ttsBackends: [],
  selectedStt: 'mlx-whisper', selectedTts: null, degradedReason: 'BACKEND_UNAVAILABLE', executionProvider: null,
};
const sttOnly = { ...base, ready: false, sttReady: true, ttsReady: false };
const both = { ...base, ttsBackends: ['kokoro-onnx'], selectedTts: 'kokoro-onnx', degradedReason: null, ready: true, sttReady: true, ttsReady: true };

test('OT01 recognition-only capabilities normalise with per-capability flags and ready=false', () => {
  const caps = normalizeRuntimeCapabilities(sttOnly);
  assert.equal(caps.ready, false);
  assert.equal(caps.sttReady, true);
  assert.equal(caps.ttsReady, false);
  assert.ok(Object.isFrozen(caps));
});

test('OT02 a sidecar that predates the flags keeps its meaning: ready implies both', () => {
  const { sttReady, ttsReady, ...legacy } = both;
  const caps = normalizeRuntimeCapabilities(legacy);
  assert.equal(caps.sttReady, true);
  assert.equal(caps.ttsReady, true);
  const notReady = normalizeRuntimeCapabilities({ ...base, ready: false });
  assert.equal(notReady.sttReady, false);
  assert.equal(notReady.ttsReady, false);
});

test('OT03 a flag can never claim more than the selected backend or the ready field', () => {
  for (const raw of [
    { ...sttOnly, selectedStt: null, sttBackends: [] },          // sttReady without a selected STT
    { ...sttOnly, ttsReady: true },                              // ttsReady without a selected TTS
    { ...both, sttReady: false },                                // ready contradicts its own flags
    { ...both, ttsReady: false },
  ]) {
    const caps = normalizeRuntimeCapabilities(raw);
    assert.equal(caps.ready, false);
    assert.equal(caps.sttReady, false);
    assert.equal(caps.ttsReady, false);
    assert.match(caps.degradedReason, /INCONSISTENT_READINESS|MISSING_SELECTED_BACKEND/);
  }
});

test('OT04 flags must be booleans and unknown extra fields are still refused', () => {
  assert.equal(normalizeRuntimeCapabilities({ ...sttOnly, sttReady: 'yes' }).degradedReason, 'INVALID_CAPABILITY_RESPONSE');
  assert.equal(normalizeRuntimeCapabilities({ ...sttOnly, extra: true }).degradedReason, 'INVALID_CAPABILITY_RESPONSE');
});

function api(calls) {
  const revoked = new Set();
  return {
    voiceOperationRevoke: async ({ requestIds }) => { requestIds.forEach(id => revoked.add(id)); return { version: 1, type: 'revoked', requestIds }; },
    voiceOperationState: async () => ({ version: 1, type: 'state', knowledge: 'retired' }),
    transcribeAudio: async payload => { calls.push('stt'); return { text: 'hello', requestId: payload.requestId }; },
    synthKokoro: async payload => { calls.push('tts'); return { audio: 'AAAA', requestId: payload.requestId }; },
  };
}

test('OT05 recognition-only: recognition is attempted natively, synthesis falls back to system speech', async () => {
  const calls = [];
  const runtime = new ElectronRuntime({ api: api(calls), capabilities: normalizeRuntimeCapabilities(sttOnly), fallback: null });
  const speech = await runtime.synthesize({ text: 'hi' });
  assert.deepEqual(speech, { useSystemSpeech: true, backend: 'system-speech' });
  assert.deepEqual(calls, [], 'no native synthesis call without a ready synthesis backend');
  await assert.rejects(() => runtime.transcribe({ buffer: new ArrayBuffer(8), mimeType: 'audio/webm' }), error => {
    // Reaches the native recognition path (and fails there on this tiny fake input), instead of being refused up front.
    return !/STT_BACKEND_UNAVAILABLE/.test(String(error?.message || error));
  });
});

test('OT06 with nothing ready, recognition is refused (no browser fallback in Electron)', async () => {
  const calls = [];
  const runtime = new ElectronRuntime({ api: api(calls), capabilities: normalizeRuntimeCapabilities({ ...base, ready: false, selectedStt: null, sttBackends: [] }), fallback: null });
  await assert.rejects(() => runtime.transcribe({ buffer: new ArrayBuffer(8), mimeType: 'audio/webm' }), /STT_BACKEND_UNAVAILABLE/);
  assert.deepEqual(calls, []);
});

test('OT07 createRuntime wires recognition-only health into a native-capable ElectronRuntime', async () => {
  const runtime = await createRuntime({ electronAPI: { ...api([]), runtimeHealth: async () => sttOnly }, browser: {} });
  assert.equal(runtime.kind, 'electron');
  const caps = await runtime.capabilities();
  assert.equal(caps.sttReady, true);
  assert.equal(caps.ttsReady, false);
});

test('OT08 fully ready runtime is unchanged (regression)', async () => {
  const runtime = await createRuntime({ electronAPI: { ...api([]), runtimeHealth: async () => both }, browser: {} });
  const caps = await runtime.capabilities();
  assert.equal(caps.ready, true);
  assert.equal(caps.sttReady && caps.ttsReady, true);
});
