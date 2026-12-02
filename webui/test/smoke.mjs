// Headless smoke test for the built WebUI bundle.
//
// The bundle is plain JS that talks to the KernelSU manager through the
// `ksu` global. We run it inside linkedom with a fake bridge and assert
// that the cards render the expected text. This catches the class of
// regressions that only show up inside the manager's WebView (a broken
// bridge overload, a truncated command, a mis-parsed status line).
//
// Several renders are covered: a running daemon with a connected transport,
// off mode (`udp (off)`), a stopped daemon (no transport line at all), one
// running render per remaining transport state plus the paren-less
// `transport: unknown` form, and the two optional status lines from the
// runtime-observability work: `last error:` and a stale `heartbeat: <N>s ago`
// (with and without the daemon's own WARN line, and one age below the stale
// threshold).
//
// Usage: node test/smoke.mjs [path/to/app.js] [en|zh]

import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseHTML } from 'linkedom';

const HERE = dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const isLang = (v) => v === 'en' || v === 'zh' || v === 'auto';
const BUNDLE = resolve(
    isLang(argv[0]) || argv[0] === undefined
        ? resolve(HERE, '..', '..', 'webroot', 'app.js')
        : argv[0],
);
const LANG = (isLang(argv[0]) ? argv[0] : argv[1]) ?? 'en';

const PREFIX = '2026-11-14T20:00:00+0800 INFO  wg-user: ';
const RUNNING = `${PREFIX}wg-user: running (pid 123)`;

const STATUS_RUNNING = [
    RUNNING,
    `${PREFIX}last log: DEBUG: keepalive`,
    `${PREFIX}transport: 127.0.0.1:51820 (connected)`,
    '',
].join('\n');

// `wg-user status` prints this and exits 1; the bundle appends `|| true`, so
// the bridge callback still reports success (code 0) with the output.
const STATUS_STOPPED = [`${PREFIX}wg-user: stopped`, ''].join('\n');

// off mode: the daemon runs but has no transport, so it reports `off`.
const STATUS_OFF_MODE = [RUNNING, `${PREFIX}transport: udp (off)`, ''].join('\n');

// `status` writes through log_info/log_warn, so a WARN line carries its own
// level and spacing.
const WARN_PREFIX = '2026-11-14T20:00:00+0800 WARN  wg-user: ';

// A failing transport plus a heartbeat that is older than the daemon's
// WGU_HEARTBEAT_TIMEOUT (45 s): the card must surface both facts.
const STATUS_STALE = [
    RUNNING,
    `${PREFIX}transport: wss://example.com:443 (reconnecting)`,
    `${PREFIX}last error: wstunnel: dial: i/o timeout`,
    `${PREFIX}heartbeat: 47s ago`,
    '',
].join('\n');

// The same, as the daemon actually prints it once the age passes the
// threshold: the extra spaces after the colons pin the parsers' whitespace
// tolerance, and the WARN line must not reach the DOM raw.
const STATUS_WEDGED = [
    RUNNING,
    `${PREFIX}transport: wss://example.com:443 (reconnecting)`,
    `${PREFIX}last error:  wstunnel: dial: i/o timeout`,
    `${PREFIX}heartbeat:  47s ago`,
    `${WARN_PREFIX}daemon heartbeat is 47s old; it may be frozen or wedged`,
    '',
].join('\n');

// Healthy: a heartbeat that is fresh. It must not render the stale line, and
// the raw heartbeat line must not leak into the meta text.
const STATUS_FRESH = [
    RUNNING,
    `${PREFIX}transport: 127.0.0.1:51820 (connected)`,
    `${PREFIX}heartbeat: 3s ago`,
    '',
].join('\n');

// Older than a fresh heartbeat but younger than the daemon's
// WGU_HEARTBEAT_TIMEOUT (45 s): the card must stay quiet. This fixture pins
// the threshold itself — a threshold of 30 s (or lower) would render the
// stale line here.
const STATUS_NEAR_STALE = [
    RUNNING,
    `${PREFIX}transport: 127.0.0.1:51820 (connected)`,
    `${PREFIX}heartbeat: 40s ago`,
    '',
].join('\n');

const statusFor = (transportLine) => [RUNNING, `${PREFIX}${transportLine}`, ''].join('\n');

// One fixture per state the daemon can publish, with the label it must render.
// `closed` is an Off transport; `unknown` is the paren-less form that `status`
// prints when the state file is missing or belongs to another pid.
const STATE_FIXTURES = [
    {
        name: 'closed',
        status: statusFor('transport: wss://example.com:443 (closed)'),
        label: /Off|未启用/,
        detail: 'wss://example.com:443',
    },
    {
        name: 'connecting',
        status: statusFor('transport: wss://example.com:443 (connecting)'),
        label: /Connecting|连接中/,
        detail: 'wss://example.com:443',
    },
    {
        name: 'reconnecting',
        status: statusFor('transport: wss://example.com:443 (reconnecting)'),
        label: /Reconnecting|重连中/,
        detail: 'wss://example.com:443',
    },
    {
        name: 'unknown',
        status: statusFor('transport: unknown'),
        label: /Unknown|未知/,
        detail: '',
    },
];

const respond = (cmd, status) => {
    if (/wg-user status/.test(cmd)) return status;
    if (/wg-user log/.test(cmd)) return 'DEBUG: handshake ok\nDEBUG: keepalive\n';
    if (/cat .*wireproxy\.conf/.test(cmd)) return 'BindAddress = 127.0.0.1:1080\n[WireGuard]\n';
    return '';
};

const code = readFileSync(BUNDLE, 'utf8');

// Mount the bundle into a fresh document with a fake KSU bridge and return the
// rendered HTML plus the commands the app issued.
//
// The bundle resolves `window` at call time, so an interval left running by an
// earlier render would tick against this render's bridge. Track the ids the
// bundle creates and clear them before returning.
const render = async (status) => {
    const { window, document } = parseHTML(
        '<!doctype html><html><body><div id="app"></div></body></html>',
    );

    const store = new Map();
    Object.defineProperty(window, 'localStorage', {
        value: {
            getItem: (k) => (store.has(k) ? store.get(k) : null),
            setItem: (k, v) => store.set(k, String(v)),
        },
    });
    if (LANG !== 'auto') store.set('wg-user.lang', LANG);

    const calls = [];
    window.ksu = {
        exec(cmd, opts, cb) {
            calls.push(cmd);
            // KernelSU 3.x: exec(cmd, optionsJson, callbackName)
            if (typeof cb !== 'string') throw new Error('expected the 3-argument exec overload');
            setTimeout(() => window[cb](0, respond(cmd, status), ''), 1);
        },
        toast() {},
    };

    globalThis.window = window;
    globalThis.document = document;

    const realSetInterval = globalThis.setInterval;
    const timers = new Set();
    globalThis.setInterval = (fn, ms, ...rest) => {
        const id = realSetInterval(fn, ms, ...rest);
        timers.add(id);
        return id;
    };
    try {
        new Function(code)();
        await new Promise((r) => setTimeout(r, 150));
    } finally {
        globalThis.setInterval = realSetInterval;
        for (const id of timers) globalThis.clearInterval(id);
    }
    return { html: document.getElementById('app').innerHTML, calls };
};

// The status card's Transport row: from its label to the end of the row's div.
const transportRow = (html) => {
    const at = html.search(/>(Transport|传输)<\/span>/);
    if (at < 0) return '';
    return html.slice(at, html.indexOf('</div>', at));
};

const running = await render(STATUS_RUNNING);
const offMode = await render(STATUS_OFF_MODE);
const stopped = await render(STATUS_STOPPED);
const stale = await render(STATUS_STALE);
const wedged = await render(STATUS_WEDGED);
const fresh = await render(STATUS_FRESH);
const nearStale = await render(STATUS_NEAR_STALE);

const states = [];
for (const fixture of STATE_FIXTURES) {
    const { html, calls } = await render(fixture.status);
    states.push({ ...fixture, row: transportRow(html), calls: calls.length });
}

const checks = [
    ['green status dot', running.html.includes('bg-emerald-400')],
    ['status label', /Running|运行中/.test(running.html)],
    ['status detail', running.html.includes('wg-user: running (pid 123)')],
    ['transport row shows the detail', running.html.includes('127.0.0.1:51820')],
    ['transport row shows the state', /Connected|已连接/.test(transportRow(running.html))],
    [
        'status detail does not repeat the transport line',
        !running.html.includes('transport: 127.0.0.1:51820'),
    ],
    ['status detail hides the log tail', !running.html.includes('last log:')],
    ['no tunnel leftovers in rendered UI', !/tunnel/i.test(running.html)],
    ['log card has content', running.html.includes('DEBUG: handshake ok')],
    ['the 3-arg exec overload is used', running.calls.length > 0],
    [
        'commands use the absolute module path',
        running.calls.every((c) => c.startsWith('/data/adb/modules/wg-user/')),
    ],

    ['stopped: red status dot', stopped.html.includes('bg-rose-400')],
    ['stopped: status label', /Stopped|已停止/.test(stopped.html)],
    ['stopped: meta shows the status line', stopped.html.includes('wg-user: stopped')],
    ['stopped: transport row shows off', /Off|未启用/.test(transportRow(stopped.html))],
    ['stopped: transport is not unknown', !/Unknown|未知/.test(transportRow(stopped.html))],
    [
        'stopped: commands use the absolute module path',
        stopped.calls.every((c) => c.startsWith('/data/adb/modules/wg-user/')),
    ],

    ['off mode: status label', /Running|运行中/.test(offMode.html)],
    ['off mode: transport row shows off', /Off|未启用/.test(transportRow(offMode.html))],
    ['off mode: transport is not unknown', !/Unknown|未知/.test(transportRow(offMode.html))],

    // The last transport error and a stale heartbeat, rendered under the
    // transport row (runtime-observability §4.9).
    [
        'stale: last error is rendered',
        /Last error: wstunnel: dial: i\/o timeout|最近错误：wstunnel: dial: i\/o timeout/.test(
            stale.html,
        ),
    ],
    ['stale: heartbeat age is rendered', /No heartbeat for 47s|47s 无心跳/.test(stale.html)],
    ['stale: both extra lines are rose', (stale.html.match(/text-rose-400/g) ?? []).length >= 2],
    ['stale: raw last error line stays out of the meta', !stale.html.includes('last error: wstunnel')],
    ['stale: raw heartbeat line stays out of the meta', !stale.html.includes('heartbeat:')],
    [
        'wedged: the translated stale line is rendered',
        /No heartbeat for 47s|47s 无心跳/.test(wedged.html),
    ],
    ['wedged: the raw WARN line is not rendered', !wedged.html.includes('daemon heartbeat is')],
    ['fresh: no last error is invented', !/Last error|最近错误/.test(fresh.html)],
    ['fresh: a fresh heartbeat is not stale', !/No heartbeat|无心跳/.test(fresh.html)],
    ['fresh: raw heartbeat line stays out of the meta', !fresh.html.includes('heartbeat:')],
    [
        'near-stale: 40s is below the 45s threshold and renders no stale line',
        !/No heartbeat|无心跳/.test(nearStale.html),
    ],
    [
        'running: absent error and heartbeat render nothing',
        !/Last error|最近错误/.test(running.html) && !/No heartbeat|无心跳/.test(running.html),
    ],
    [
        'stopped: absent error and heartbeat render nothing',
        !/Last error|最近错误/.test(stopped.html) && !/No heartbeat|无心跳/.test(stopped.html),
    ],

    // One fixture per transport state: a wrong or missing mapping shows up as
    // Unknown here (or as a raw state string).
    ...states.flatMap(({ name, label, detail, row }) => {
        const rows = [[`state ${name}: row label`, label.test(row)]];
        if (detail) rows.push([`state ${name}: row keeps the detail`, row.includes(detail)]);
        if (name !== 'unknown') rows.push([`state ${name}: row is not unknown`, !/Unknown|未知/.test(row)]);
        return rows;
    }),
];

let failed = 0;
for (const [name, ok] of checks) {
    if (!ok) failed++;
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}`);
}
const callCount =
    running.calls.length + offMode.calls.length + stopped.calls.length +
    stale.calls.length + wedged.calls.length + fresh.calls.length +
    nearStale.calls.length +
    states.reduce((n, s) => n + s.calls, 0);
console.log(`--- ${callCount} exec calls over ${7 + states.length} renders, lang=${LANG}`);

if (failed) {
    console.log(`\n--- running render ---\n${running.html.slice(0, 2000)}`);
    console.log(`\n--- off-mode render ---\n${offMode.html.slice(0, 2000)}`);
    console.log(`\n--- stopped render ---\n${stopped.html.slice(0, 2000)}`);
    console.log(`\n--- stale render ---\n${stale.html.slice(0, 2000)}`);
    console.log(`\n--- wedged render ---\n${wedged.html.slice(0, 2000)}`);
    console.log(`\n--- fresh render ---\n${fresh.html.slice(0, 2000)}`);
    console.log(`\n--- near-stale render ---\n${nearStale.html.slice(0, 2000)}`);
    for (const { name, row } of states) console.log(`\n--- ${name} transport row ---\n${row}`);
}
process.exit(failed ? 1 : 0);
