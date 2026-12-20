#!/usr/bin/env node
// Exercise the bundled JIT script on synthetic stop packets without a debugger.
const { strict: assert } = require("node:assert");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const vm = require("node:vm");
const script = new vm.Script(readFileSync(join(__dirname, "../../app/Madeira/madeira-jit.js"), "utf8"));

function le64(number) {
    const bytes = Buffer.alloc(8);
    bytes.writeBigUInt64LE(BigInt(number));
    return bytes.toString("hex");
}

function run(commands, allocation = "148000000", prepare = "OK", immediate = 0xf00d) {
    const prepared = [], results = [], logs = [], requests = [];
    let index = 0;
    const instruction = Buffer.alloc(4);
    instruction.writeUInt32LE(0xd4200000 + immediate * 32);
    script.runInNewContext({
        get_pid: () => 1,
        log: text => logs.push(text),
        send_command(packet) {
            requests.push(packet);
            if (packet === "c") {
                if (index >= commands.length) return "W00";
                const [command, addr = 0] = commands[index++];
                return "T05thread:1;20:" + le64(0x1000) + ";10:" + le64(command)
                    + ";00:" + le64(addr) + ";01:" + le64(0x4000) + ";";
            }
            if (packet === "m1000,4") return instruction.toString("hex");
            if (packet === "_M4000,rx") return allocation;
            if (packet.startsWith("P0=")) results.push(packet);
            return "OK";
        },
        prepare_memory_region(addr, size) {
            prepared.push([addr, size]);
            return prepare;
        }
    }, { timeout: 2000 });
    return { prepared, results, requests, logs };
}

const failed = "P0=" + le64(0) + ";thread:1;";
const succeeded = "P0=" + le64(0x148000000) + ";thread:1;";
for (const reply of ["E08", "eFa", "garbage", "", null, "0", "10000000000000000"]) {
    const attempt = run([[1]], reply);
    assert.deepEqual(attempt.results, [failed]);
    assert.deepEqual(attempt.prepared, []);
}
for (const reply of ["", false, null, "E03"]) {
    const attempt = run([[1], [1, 0x148000000]], "148000000", reply);
    assert.deepEqual(attempt.results, [failed, failed]);
    assert.deepEqual(attempt.prepared, [[0x148000000n, 0x4000n], [0x148000000n, 0x4000n]]);
}
const mixed = run([[99, 1], [99, 123], [1], [1, 0x148000000], [0]]);
assert.deepEqual(mixed.results, [failed, failed, succeeded, succeeded]);
assert.equal(mixed.logs.filter(s => s.includes("unknown x16")).length, 1);
assert.equal(mixed.requests.filter(s => s.startsWith("_M")).length, 1);
assert.equal(mixed.requests.at(-1), "D");
const legacy = run([[1, 0x148000000]], "", "OK", 0x69);
assert.deepEqual(legacy.prepared, [[0x148000000n, 0x4000n]]);
assert.deepEqual(legacy.results, [succeeded]);
console.log("PASS: JIT allocation, preparation, unknown commands, success, legacy size and detach");
