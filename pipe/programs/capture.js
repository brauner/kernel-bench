// SPDX-License-Identifier: GPL-2.0
// capture.js N SIZE COMMAND ARG...: child_process.execFileSync(), N times, how Node
// programs get at what a child prints. COMMAND prints SIZE bytes (0: any number). For
// usecase.sh.
const { execFileSync } = require('child_process');
const [n, size, command, ...args] = process.argv.slice(2);
for (let i = 0; i < Number(n); i++) {
	const out = execFileSync(command, args, { maxBuffer: 1 << 30, stdio: ['ignore', 'pipe', 'ignore'] });
	if (Number(size) && out.length !== Number(size)) {
		console.error(`${out.length} bytes instead of ${size}`);
		process.exit(1);
	}
}
