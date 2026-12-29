import Foundation

/// Built-in JavaScript breakpoint-RPC scripts executed inside `JavaScriptCore` on TXM devices.
///
/// Both scripts follow the standard iOS 26/27 ARM64 `brk` RPC protocol:
/// - `universal.js`: handles `brk #0xf00d` (`x16 = 0` detach, `x16 = 1` prepare/allocate RX region,
///   `x16 = 2` eval custom JS from guest memory), `brk #0x68` dynamic JS eval, and `brk #0x69` legacy marker.
/// - `legacy.js`: handles a single `brk #0x69` trap with `(addr = x0, len = x1)` followed by detach.
public enum JITBundledScripts {
    public static let universal: String = #"""
const CMD_DETACH = 0n;
const CMD_PREPARE_REGION = 1n;
const CMD_NEW_BREAKPOINTS = 2n;

const commands = {
    0: handleDetach,
    1: handlePrepareRegion,
    2: handleLoadInlineScript
};

const legacyCommands = {
    0x68: handleLoadInlineScript,
    0x69: handleLegacy0x69,
    0xf00d: handleUniversalBrk
};

const LOG_INFO = 1;
const LOG_VERBOSE = 2;
let logLevel = LOG_INFO;

function log_verbose(msg) {
    if (logLevel >= LOG_VERBOSE) {
        log(msg);
    }
}

let tid = null;
let x0 = 0n;
let x1 = 0n;
let x16 = 0n;
let pc = 0n;
let detached = false;
let continuesWithSignal = true;

function littleEndianHexStringToNumber(hexStr) {
    const bytes = [];
    for (let i = 0; i < hexStr.length; i += 2) {
        bytes.push(parseInt(hexStr.slice(i, i + 2), 16));
    }
    // ARM64 user virtual addresses use up to 40-48 bits; 5 bytes covers standard iOS VA space.
    let value = 0n;
    const upper = Math.min(bytes.length - 1, 7);
    for (let i = upper; i >= 0; i--) {
        value = (value << 8n) | BigInt(bytes[i]);
    }
    return value;
}

function numberToLittleEndianHexString(num) {
    let remaining = BigInt(num);
    const bytes = [];
    for (let i = 0; i < 8; i++) {
        bytes.push(Number(remaining & 0xFFn));
        remaining >>= 8n;
    }
    return bytes.map(b => b.toString(16).padStart(2, '0')).join('');
}

function littleEndianHexToU32(hexStr) {
    const pairs = hexStr.match(/../g);
    if (!pairs || pairs.length < 4) return 0;
    return parseInt(pairs.slice(0, 4).reverse().join(''), 16) >>> 0;
}

function extractBrkImmediate(u32) {
    return (u32 >>> 5) & 0xFFFF;
}

function hexToAscii(hexStr) {
    let out = '';
    for (let i = 0; i + 1 < hexStr.length; i += 2) {
        const byte = parseInt(hexStr.slice(i, i + 2), 16);
        if (byte === 0) break;
        out += String.fromCharCode(byte);
    }
    return out;
}

function runScriptAndCapture(scriptText) {
    try {
        const value = eval(scriptText);
        return { ok: true, value: value };
    } catch (err) {
        return {
            ok: false,
            name: err && err.name,
            message: err && err.message,
            stack: err && err.stack
        };
    }
}

function handleDetach() {
    const resp = send_command('D');
    log_verbose(`detachResponse = ${resp}`);
    detached = true;
}

function handleLoadInlineScript() {
    const memHex = send_command(`m${x0.toString(16)},${x1}`);
    const scriptText = hexToAscii(memHex);
    log_verbose(`Loaded inline script (${scriptText.length} chars)`);
    const result = runScriptAndCapture(scriptText);
    if (result.ok) {
        log(`Inline script evaluated successfully`);
    } else {
        log(`Inline script failed: ${result.name}: ${result.message}`);
    }
}

function handleLegacy0x69() {
    log('Legacy brk #0x69 encountered without custom handler; returning 0xE0000069.');
    send_command(`P0=690000e000000000;thread:${tid};`);
}

function handleUniversalBrk(stopPacket) {
    const selector = Number(x16);
    const handler = commands[selector] || commands[x16];
    if (typeof handler !== 'function') {
        log(`Unknown universal JIT command x16=0x${x16.toString(16)}`);
        return;
    }
    log(`Dispatching JIT command 0x${x16.toString(16)}`);
    handler(stopPacket);
}

function handlePrepareRegion() {
    if (x0 === 0n && x1 === 0n) {
        return;
    }

    let regionAddress = x0;
    if (regionAddress === 0n) {
        const allocResp = send_command(`_M${x1.toString(16)},rx`);
        log_verbose(`_M response = ${allocResp}`);
        if (!allocResp || allocResp.length === 0 || allocResp.startsWith('E')) {
            log(`Failed to allocate RX region of length 0x${x1.toString(16)}: ${allocResp}`);
            return;
        }
        regionAddress = BigInt(`0x${allocResp}`);
        log(`Allocated RX region at 0x${regionAddress.toString(16)}`);
    }

    const ok = prepare_memory_region(regionAddress, x1);
    log(`prepare_memory_region(0x${regionAddress.toString(16)}, 0x${x1.toString(16)}) = ${ok}`);

    const writeResp = send_command(`P0=${numberToLittleEndianHexString(regionAddress)};thread:${tid};`);
    log_verbose(`writeX0Response = ${writeResp}`);
}

const pid = get_pid();
log(`Attaching to PID ${pid}`);
const attachResp = send_command(`vAttach;${pid.toString(16)}`);
log(`vAttach response = ${attachResp}`);

let signalCount = 0;
while (!detached) {
    signalCount++;
    const stopPacket = send_command('c');
    if (!stopPacket || stopPacket.length === 0) {
        log('Debug proxy closed or cancelled while waiting for stop packet.');
        break;
    }
    if (stopPacket.startsWith('W') || stopPacket.startsWith('X')) {
        log(`Target exited (${stopPacket}).`);
        detached = true;
        break;
    }

    const tidMatch = /T[0-9a-fA-F]+thread:([0-9a-fA-F]+);/.exec(stopPacket);
    const pcMatch = /20:([0-9a-fA-F]{16});/.exec(stopPacket);
    const x16Match = /10:([0-9a-fA-F]{16});/.exec(stopPacket);
    tid = tidMatch ? tidMatch[1] : null;
    const pcHex = pcMatch ? pcMatch[1] : null;
    const x16Hex = x16Match ? x16Match[1] : null;

    if (!tid || !pcHex || !x16Hex) {
        log(`Stop #${signalCount}: missing thread/pc/x16 registers in packet`);
        continue;
    }

    pc = littleEndianHexStringToNumber(pcHex);
    x16 = littleEndianHexStringToNumber(x16Hex);

    const instrHex = send_command(`m${pc.toString(16)},4`);
    const instrU32 = littleEndianHexToU32(instrHex);

    // ARM64 BRK encoding: 1101 0100 001 imm16 00000 -> (instr & 0xFFE0001F) == 0xD4200000
    if (((instrU32 & 0xFFE0001F) >>> 0) !== 0xD4200000) {
        log_verbose(`Stop #${signalCount}: non-BRK instruction 0x${instrU32.toString(16)}`);
        if (continuesWithSignal) {
            const sigMatch = /^T([0-9a-fA-F]{2})/.exec(stopPacket);
            if (sigMatch) {
                send_command(`vCont;S${sigMatch[1]}:${tid}`);
            }
        }
        continue;
    }

    const brkImm = extractBrkImmediate(instrU32);
    const handler = legacyCommands[brkImm];
    if (typeof handler !== 'function') {
        log(`Unhandled brk #0x${brkImm.toString(16)}; continuing`);
        continue;
    }

    const x0Match = /00:([0-9a-fA-F]{16});/.exec(stopPacket);
    const x1Match = /01:([0-9a-fA-F]{16});/.exec(stopPacket);
    if (!x0Match || !x1Match) {
        log(`Stop #${signalCount}: missing x0/x1 registers for brk #0x${brkImm.toString(16)}`);
        continue;
    }

    x0 = littleEndianHexStringToNumber(x0Match[1]);
    x1 = littleEndianHexStringToNumber(x1Match[1]);

    // Advance PC past the 4-byte BRK instruction before running the handler.
    const nextPC = numberToLittleEndianHexString(pc + 4n);
    send_command(`P20=${nextPC};thread:${tid};`);

    handler(stopPacket);
}
"""#

    public static let legacy: String = #"""
function littleEndianHexStringToNumber(hexStr) {
    const bytes = [];
    for (let i = 0; i < hexStr.length; i += 2) {
        bytes.push(parseInt(hexStr.slice(i, i + 2), 16));
    }
    let value = 0n;
    const upper = Math.min(bytes.length - 1, 7);
    for (let i = upper; i >= 0; i--) {
        value = (value << 8n) | BigInt(bytes[i]);
    }
    return value;
}

function numberToLittleEndianHexString(num) {
    let remaining = BigInt(num);
    const bytes = [];
    for (let i = 0; i < 8; i++) {
        bytes.push(Number(remaining & 0xFFn));
        remaining >>= 8n;
    }
    return bytes.map(b => b.toString(16).padStart(2, '0')).join('');
}

function littleEndianHexToU32(hexStr) {
    const pairs = hexStr.match(/../g);
    if (!pairs || pairs.length < 4) return 0;
    return parseInt(pairs.slice(0, 4).reverse().join(''), 16) >>> 0;
}

function extractBrkImmediate(u32) {
    return (u32 >>> 5) & 0xFFFF;
}

function runLegacyAttach(expectedBreakpoints) {
    const pid = get_pid();
    log(`Attaching (legacy) to PID ${pid}`);
    const attachResp = send_command(`vAttach;${pid.toString(16)}`);
    log(`vAttach response = ${attachResp}`);

    let handled = 0;
    while (handled < expectedBreakpoints) {
        const stopPacket = send_command('c');
        if (!stopPacket || stopPacket.length === 0) {
            log('Debug proxy closed while waiting for legacy brk #0x69.');
            return;
        }
        if (stopPacket.startsWith('W') || stopPacket.startsWith('X')) {
            log(`Target exited (${stopPacket}).`);
            return;
        }

        const tidMatch = /T[0-9a-fA-F]+thread:([0-9a-fA-F]+);/.exec(stopPacket);
        const pcMatch = /20:([0-9a-fA-F]{16});/.exec(stopPacket);
        const x0Match = /00:([0-9a-fA-F]{16});/.exec(stopPacket);
        const x1Match = /01:([0-9a-fA-F]{16});/.exec(stopPacket);
        if (!tidMatch || !pcMatch || !x0Match || !x1Match) {
            continue;
        }

        const tid = tidMatch[1];
        const pc = littleEndianHexStringToNumber(pcMatch[1]);
        const x0 = littleEndianHexStringToNumber(x0Match[1]);
        const x1 = littleEndianHexStringToNumber(x1Match[1]);

        const instrHex = send_command(`m${pc.toString(16)},4`);
        const instrU32 = littleEndianHexToU32(instrHex);
        const brkImm = extractBrkImmediate(instrU32);
        if (((instrU32 & 0xFFE0001F) >>> 0) !== 0xD4200000 || brkImm !== 0x69) {
            continue;
        }

        const ok = prepare_memory_region(x0, x1);
        log(`Prepared legacy region 0x${x0.toString(16)} (len 0x${x1.toString(16)}) = ${ok}`);

        const nextPC = numberToLittleEndianHexString(pc + 4n);
        send_command(`P20=${nextPC};thread:${tid};`);
        handled++;
    }

    const detachResp = send_command('D');
    log(`Detach response = ${detachResp}`);
}

runLegacyAttach(1);
"""#
}
