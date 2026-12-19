// Export only data. No browser or JS runtime is embedded in the application.
const fs = require('node:fs');
const vm = require('node:vm');
const profiles = require('../web/runtime/coach-profiles.js');
const html = fs.readFileSync('apps/web/index.html','utf8');
const array = html.match(/const DEFAULT_LESSONS = (\[[\s\S]*?\n\]);/);
if (!array) throw Error('Lesson declaration changed');
const lessons = vm.runInNewContext(array[1], {}, {timeout: 500, contextCodeGeneration:{strings:false, wasm:false}});
const coaches = Object.values(profiles.DEFAULTS).map(coach => ({
  ...coach, prompt: profiles.systemPrompt(coach),
  names: profiles.DEVICE_VOICE_PREFERENCES[coach.id].names
}));
if (!lessons.length || !coaches.length) throw Error('Empty catalog');
fs.writeFileSync(process.argv[2], JSON.stringify({lessons, coaches}));
