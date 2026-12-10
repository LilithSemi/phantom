import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const app = new URL('../', import.meta.url);
const args = process.argv.slice(2);
if (args.length && (args.length !== 1 || args[0] !== '--update')) {
  throw new Error('Usage: node examples/app/visual-tests/native.mjs [--update]');
}

const step = args.length ? 'native-visual-update' : 'native-visual-capture';
execFileSync('zig', ['build', step, '-Dgpu-drivers=software'], {
  cwd: fileURLToPath(app),
  stdio: 'inherit',
});
