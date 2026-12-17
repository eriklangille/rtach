import { describe, test, expect, beforeEach, afterEach } from "bun:test";
import { chmodSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import {
  uniqueSocketPath,
  cleanupAll,
  startDetachedMaster,
  connectRawSocketWithUpgrade,
  sendAttachPacket,
  MessageType,
  ResponseType,
  type RawRtachConnection,
} from "./helpers";

/**
 * Answers to a program's queries
 *
 * Every client getting output gets a query, and its terminal answers it. The
 * program reads one answer; the others were left in its input, and showed up at
 * the prompt after it exited ("^[[25;3R"). Only one client's answers go through.
 */

// Asks for the cursor position twice, 0.3s apart, and prints how many answers came
const ASK_SCRIPT = `#!/bin/sh
stty -icanon -echo min 0 time 1
sleep 1
for n in 1 2; do
  printf 'ASK%s\\033[6n' $n
  sleep 0.3
  got=$(dd bs=1024 count=1 2>/dev/null)
  echo "ANSWERS$n $(printf %s "$got" | tr -cd R | wc -c | tr -d ' ')"
done
sleep 30
`;

describe("query answers", () => {
  let socketPath: string;

  beforeEach(async () => {
    socketPath = uniqueSocketPath();
    const script = join(tmpdir(), `rtach-ask-${process.pid}-${Date.now()}.sh`);
    writeFileSync(script, ASK_SCRIPT);
    chmodSync(script, 0o755);
    await startDetachedMaster(socketPath, script);
    await Bun.sleep(100);
  });

  afterEach(async () => {
    await cleanupAll();
  });

  function send(conn: RawRtachConnection, type: number, payload: Buffer = Buffer.alloc(0)): void {
    const packet = Buffer.alloc(2 + payload.length);
    packet[0] = type;
    packet[1] = payload.length;
    payload.copy(packet, 2);
    conn.socket.write(packet);
  }

  /** A client whose terminal answers every cursor position query it gets */
  async function client(id: string, onAnswer?: (n: number) => void) {
    const conn = await connectRawSocketWithUpgrade(socketPath);
    sendAttachPacket(conn, id);
    const state = { conn, text: "", answered: 0 };
    const poll = setInterval(() => {
      while (conn.dataBuffer.length >= 5) {
        const len = conn.dataBuffer.readUInt32LE(1);
        if (conn.dataBuffer.length < 5 + len) break;
        if (conn.dataBuffer[0] === ResponseType.TERMINAL_DATA) {
          const chunk = conn.dataBuffer.subarray(5, 5 + len).toString();
          state.text += chunk;
          for (const _ of chunk.matchAll(/\x1b\[6n/g)) {
            send(conn, MessageType.PUSH, Buffer.from("\x1b[5;1R"));
            state.answered += 1;
            onAnswer?.(state.answered);
          }
        }
        conn.dataBuffer = conn.dataBuffer.subarray(5 + len);
      }
    }, 5);
    clients.push(poll);
    return state;
  }

  const clients: ReturnType<typeof setInterval>[] = [];
  afterEach(() => clients.splice(0).forEach(clearInterval));

  async function answers(text: () => string, n: number): Promise<string | undefined> {
    for (let i = 0; i < 60; i++) {
      const m = text().match(new RegExp(`ANSWERS${n} (\\d+)`));
      if (m) return m[1];
      await Bun.sleep(50);
    }
    return undefined;
  }

  test("two clients answering: the program gets one answer", async () => {
    const a = await client("aaaaaaaa-answers");
    const b = await client("bbbbbbbb-answers");
    expect(await answers(() => a.text, 1)).toBe("1");
    expect(await answers(() => a.text, 2)).toBe("1");
    // Both terminals did answer, each time
    expect(a.answered).toBe(2);
    expect(b.answered).toBe(2);
  });

  test("the answering client pauses: the other's answers go through", async () => {
    let a: Awaited<ReturnType<typeof client>>;
    a = await client("aaaaaaaa-answers", () => send(a.conn, MessageType.PAUSE));
    const b = await client("bbbbbbbb-answers");
    expect(await answers(() => b.text, 1)).toBe("1");
    // The second query is within a second of a's answer, and only b gets it
    expect(await answers(() => b.text, 2)).toBe("1");
    expect(a.answered).toBe(1);
  });
});
