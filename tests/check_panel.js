// Fails if the panel or server script has a syntax error.
const fs = require('fs');
const vm = require('vm');
const html = fs.readFileSync('apps-script/index.html', 'utf8');
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map(m => m[1]);
if (!scripts.length) throw new Error('no script found in index.html');
scripts.forEach(s => new vm.Script(s, { filename: 'index.html' }));
new vm.Script(fs.readFileSync('apps-script/Code.gs', 'utf8'), { filename: 'Code.gs' });
console.log('OK panel scripts');
