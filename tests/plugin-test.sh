#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

if command -v omarchy-plugin-validate >/dev/null 2>&1; then
  omarchy-plugin-validate "$ROOT" || fail "plugin passes omarchy-plugin-validate"
  pass "plugin passes omarchy-plugin-validate"
else
  skip "omarchy-plugin-validate not installed on this host"
fi

bash -n "$ROOT/hotspot.sh" || fail "hotspot.sh has valid bash syntax"
pass "hotspot.sh has valid bash syntax"

run_node_test <<'JS'
const fs = require('fs')
const network = requireFromRoot('Model.js')
const panelSource = fs.readFileSync(path.join(root, 'Panel.qml'), 'utf8')
const manifest = JSON.parse(fs.readFileSync(path.join(root, 'manifest.json'), 'utf8'))
const catalog = JSON.parse(fs.readFileSync(path.join(root, 'i18n/en.json'), 'utf8'))

// Manifest checks
assertEqual(manifest.schemaVersion, 1, 'manifest uses schemaVersion 1')
assertEqual(manifest.id, 'ujo4eva.network', 'manifest id is ujo4eva.network')
assertEqual(manifest.omarchy && manifest.omarchy.clonedFrom, 'omarchy.network', 'manifest declares clonedFrom omarchy.network for automatic swap/restore')
assertEqual(manifest.entryPoints && manifest.entryPoints.barWidget, 'Panel.qml', 'manifest points barWidget at Panel.qml')

// Panel wiring checks
assert(/moduleName:\s*"omarchy\.network"/.test(panelSource), 'Panel.qml keeps omarchy.network moduleName for IPC routing via clonedFrom')
assert(/Qt\.resolvedUrl\("hotspot\.sh"\)/.test(panelSource), 'Panel.qml resolves bundled hotspot.sh relative to itself')
assert(/Commons\.Translations\s*\{\s*id:\s*hotspotStrings;\s*directory:\s*Qt\.resolvedUrl\("i18n"\)\s*\}/.test(panelSource), 'Panel.qml loads hotspot strings from bundled i18n/')
assert(!/readonly property string hotspotCommand:\s*"omarchy-hotspot"/.test(panelSource), 'Panel.qml does not depend on omarchy-hotspot being on PATH')

// Verify every hotspotStrings.t / tn key exists in i18n/en.json
const usedKeys = new Set()
for (const m of panelSource.matchAll(/hotspotStrings\.tn?\("([^"]+)"/g)) {
  usedKeys.add(m[1])
}
assert(usedKeys.size >= 40, 'Panel.qml uses bundled hotspotStrings catalog')
for (const key of usedKeys) {
  assert(Object.prototype.hasOwnProperty.call(catalog, key), `i18n/en.json defines ${key}`)
}

// Verify UI safety: every Text element in Panel.qml sets PlainText
const textBlocks = panelSource.match(/\bText\s*\{[\s\S]*?\n\s*\}/g) || []
assert(textBlocks.length > 0, 'Panel.qml contains Text elements')
const unsafeText = textBlocks.filter(b => !/textFormat:\s*Text\.PlainText/.test(b))
assertEqual(unsafeText.length, 0, 'every Text element in Panel.qml uses Text.PlainText')

// Hotspot model unit checks across all 6 features
assertDeepEqual(
  network.parseHotspotStatus('ap_capable\t1\nap_bands\t2.4,5\nactive\t1\nssid\tMy Net\nsecurity\twpa3\nsave_data\talways\nmax_clients\t5\nclients\t[{"mac":"aa:bb:cc","signal":-42,"hostname":"phone","alias":"My Phone"}]\n'),
  {
    ap_capable: '1',
    ap_bands: '2.4,5',
    active: '1',
    ssid: 'My Net',
    security: 'wpa3',
    save_data: 'always',
    max_clients: '5',
    clients: '[{"mac":"aa:bb:cc","signal":-42,"hostname":"phone","alias":"My Phone"}]'
  },
  'Model parses full hotspot status output'
)
assertDeepEqual(network.hotspotBands({ ap_bands: '2.4,5' }), ['2.4', '5'], 'Model parses AP bands')
assertEqual(network.hotspotSecurity({ security: 'wpa3' }), 'wpa3', 'Model reads WPA3 security mode')
assertEqual(network.hotspotSecurity({ security: 'bogus' }), 'mixed', 'Model falls back to mixed security mode')
assertEqual(network.hotspotSaveData({ save_data: 'always' }), 'always', 'Model reads save-data choice')
assertEqual(network.hotspotSaveData({ save_data: 'bogus' }), 'auto', 'Model falls back to auto save-data')
assertEqual(network.hotspotMaxClients({ max_clients: '10' }), '10', 'Model reads participant limit')
assertEqual(network.hotspotMaxClients({ max_clients: '999' }), '', 'Model ignores out-of-range participant limit')
assertEqual(network.hotspotAtCapacity({ max_clients: '2', client_count: '2' }), true, 'Model flags hotspot at capacity')
assertEqual(
  network.hotspotClientLabel({ mac: 'aa:bb:cc:dd:ee:01', alias: '<b>Laptop</b>', hostname: 'host', signal: -50 }),
  '<b>Laptop</b> · AA:BB:CC:DD:EE:01 · -50 dBm',
  'Model formats client alias with MAC and signal (rendered via Text.PlainText)'
)
assertEqual(
  network.hotspotClientLabel({ mac: 'aa:bb:cc:dd:ee:01', hostname: 'pixel', signal: -60 }),
  'pixel · AA:BB:CC:DD:EE:01 · -60 dBm',
  'Model falls back to neighbour hostname when no alias is set'
)
assertEqual(network.hotspotCredentialsError('', '12345678'), 'Enter a hotspot name', 'Model validates empty SSID')
assertEqual(network.hotspotCredentialsError('Bad\nName', '12345678'), 'Hotspot name must be 1-32 bytes without control characters', 'Model rejects control characters in SSID')
assertEqual(network.hotspotCredentialsError('a'.repeat(33), '12345678'), 'Hotspot name must be 1-32 bytes without control characters', 'Model rejects SSID over 32 bytes')
assertEqual(network.hotspotCredentialsError('é'.repeat(17), '12345678'), 'Hotspot name must be 1-32 bytes without control characters', 'Model counts UTF-8 byte length for SSID limit')
assertEqual(network.hotspotCredentialsError('é'.repeat(16), '12345678'), '', 'Model accepts 32-byte UTF-8 SSID')
assertEqual(network.hotspotCredentialsError('Net', 'short'), 'Password needs 8+ characters', 'Model validates short password')
assertEqual(network.hotspotCredentialsError('Net', 'a'.repeat(64)), "Password can't exceed 63 characters", 'Model validates long password')
assertEqual(network.hotspotCredentialsError('Net', 'pass\tword12'), 'Password must use printable ASCII characters', 'Model rejects control chars in password')
assertEqual(network.hotspotCredentialsError('Net', 'passwörd12'), 'Password must use printable ASCII characters', 'Model rejects non-ASCII in password')
assertEqual(network.hotspotCredentialsError('Net', '-my "pass" \\ 123'), '', 'Model accepts printable ASCII passwords with spaces, quotes, backslashes, and leading dash')
assertEqual(network.hotspotCredentialsError('Net', '12345678'), '', 'Model accepts valid hotspot credentials')

// Panel hardening checks (M1, M2)
assert(!/if \(next\.ap_capable !== "1" && hotspot\.ap_capable === "1"\)/.test(panelSource), 'Panel.qml does not keep ap_capable sticky')
assert(/id:\s*hotspotActionTimeout[\s\S]*?interval:\s*35000/.test(panelSource), 'Panel.qml enforces a 35s timeout on hotspotActionProc')
assert(/hotspotActionProc\.signal\(15\)/.test(panelSource), 'Panel.qml signals hotspotActionProc on timeout/cancel')
assert(/hotspotErr\.text[\s\S]*?\.slice\(0,\s*500\)/.test(panelSource), 'Panel.qml slices hotspot action stderr to 500 characters')
assert(/payload\.ssid\s*=\s*hotspot\.ssid/.test(panelSource) && !/payload\.ssid\s*=\s*hotspotSsid/.test(panelSource), 'Panel.qml passes on-air hotspot.ssid (not unsaved draft) to QR')
assert(/\[hotspotCommand,\s*"secret"\]/.test(panelSource) && !/next\.password/.test(panelSource), 'Panel.qml fetches PSK via dedicated secret subcommand instead of status polling')
assert(/onHotspotAvailableChanged:/.test(panelSource), 'Panel.qml evacuates cursor when hotspotAvailable becomes false')
assert(/id:\s*hotspotStatusLine[\s\S]*?anchors\.left:\s*hotspotHeader\.right/.test(panelSource), 'Panel.qml constrains hotspotStatusLine width so elide prevents overlap')
assert(/id:\s*hotspotPwField[\s\S]*?onAccepted:\s*root\.applyHotspot\(\)/.test(panelSource), 'Panel.qml submits hotspot credentials on Enter in password field')
assert(/hotspotPendingAction\s*=\s*"toggle"/.test(panelSource), 'Panel.qml defers IPC toggleHotspot until initial hotspot status loads')
JS
