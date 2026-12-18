/**
 * pi-mux — bridges a live pi session to mux-bridge.
 *
 * Runs inside the pi process. Registers the session with the bridge, streams
 * pi events upstream, and applies remote prompts/steer/abort from iOS downstream.
 *
 * Config (env): MUX_BRIDGE_URL (default ws://127.0.0.1:7777/ws), MUX_BRIDGE_TOKEN.
 * Without a token the extension is inert.
 */
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { readFileSync, appendFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const LOG = join(homedir(), ".mux-bridge", "pi-mux.log");
function log(...args: unknown[]) {
	try {
		appendFileSync(LOG, `${new Date().toISOString()} ${args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))).join(" ")}\n`);
	} catch { /* ignore */ }
}

// Read shared bridge config (~/.mux-bridge/config.json) so any pi session
// connects without needing env vars. Env vars override the file.
function readBridgeConfig(): { token?: string; url?: string } {
	try {
		const raw = readFileSync(join(homedir(), ".mux-bridge", "config.json"), "utf8");
		const cfg = JSON.parse(raw);
		return { token: cfg.token, url: cfg.url };
	} catch {
		return {};
	}
}

const FORWARDED_EVENTS = [
	"message_start",
	"message_update",
	"message_end",
	"tool_execution_start",
	"tool_execution_update",
	"tool_execution_end",
	"agent_start",
	"agent_end",
	"agent_settled",
	"turn_start",
	"turn_end",
] as const;

export default function (pi: ExtensionAPI) {
	const fileCfg = readBridgeConfig();
	const url = process.env.MUX_BRIDGE_URL ?? fileCfg.url ?? "ws://127.0.0.1:7777/ws";
	const token = process.env.MUX_BRIDGE_TOKEN ?? fileCfg.token;
	log("factory loaded; token:", token ? "yes" : "NO", "url:", url);
	if (!token) return; // not configured → inert

	let ws: WebSocket | null = null;
	let meta: Record<string, unknown> | null = null;
	let history: unknown[] = [];
	let reconnectDelay = 1000;
	let stopped = false;
	let switching = false;
	let sessionManager: any = null;
	let retryTimer: ReturnType<typeof setTimeout> | null = null;

	const send = (obj: unknown) => {
		if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(obj));
	};

	// toolResult entries are execution detail the chat UI never renders; they
	// dominate long sessions (file contents / command output). Drop them so the
	// history payload stays small. Thinking blocks are replaced with a truncated
	// stub (chars only); the client fetches full thinking on demand via get_thinking.
	const clientHistory = (entries: unknown[]): unknown[] =>
		entries
			.filter((e: any) => e?.message?.role !== "toolResult" && e?.type !== "toolResult")
			.map((e: any) => {
				if (e?.message?.role === "assistant" && Array.isArray(e.message.content)) {
					const content = e.message.content.map((b: any) => {
						if (b?.type === "thinking" && typeof b.thinking === "string" && b.thinking.length > 0) {
							return { type: "thinking", truncated: true, chars: b.thinking.length };
						}
						return b;
					});
					return { ...e, message: { ...e.message, content } };
				}
				return e;
			});

	const register = () => {
		send({ type: "register", role: "extension", token, session: meta, history: clientHistory(history), status: "idle" });
	};

	const connect = () => {
		if (stopped) return;
		log("connect attempt →", url);
		try {
			ws = new WebSocket(url);
		} catch (e) {
			log("WS create failed:", String(e));
			scheduleReconnect();
			return;
		}
		ws.onopen = () => {
			reconnectDelay = 1000;
			log("WS open; registering", (meta as any)?.id);
			register();
		};
		ws.onmessage = (ev) => {
			let msg: any;
			try {
				msg = JSON.parse(typeof ev.data === "string" ? ev.data : ev.data.toString());
			} catch {
				return;
			}
			handleDownstream(msg);
		};
		ws.onclose = () => { log("WS closed; reconnect in", reconnectDelay); scheduleReconnect(); };
		ws.onerror = () => {
			try {
				ws?.close();
			} catch {}
		};
	};

	const scheduleReconnect = () => {
		if (stopped || switching || retryTimer) return;
		retryTimer = setTimeout(() => { retryTimer = null; connect(); }, reconnectDelay);
		reconnectDelay = Math.min(reconnectDelay * 2, 15000);
	};

	const handleDownstream = (msg: any) => {
		switch (msg.type) {
			case "prompt":
				if (typeof msg.message === "string") void pi.sendUserMessage(msg.message);
				break;
			case "steer":
				if (typeof msg.message === "string") void pi.sendUserMessage(msg.message, { deliverAs: "steer" });
				break;
			case "abort":
				pi.abort();
				break;
			case "get_history": {
				if (!sessionManager || !meta) break;
				let entries: unknown[] = [];
				try { entries = sessionManager.getBranch(); } catch { entries = []; }
				entries = clientHistory(entries);
				log("get_history →", entries.length, "entries");
				send({ type: "history", sessionID: (meta as any).id, entries });
				break;
			}
			case "get_thinking": {
				if (!sessionManager || !meta) break;
				let entries: any[] = [];
				try { entries = sessionManager.getBranch(); } catch { entries = []; }
				const entry = entries.find((e) => e?.id === msg.entryId);
				let thinking = "";
				const content = entry?.message?.content;
				if (Array.isArray(content)) {
					thinking = content.filter((b: any) => b?.type === "thinking").map((b: any) => b.thinking).join("\n");
				}
				log("get_thinking", msg.entryId, "→", thinking.length, "chars");
				send({ type: "thinking", sessionID: (meta as any).id, entryId: msg.entryId, thinking });
				break;
			}
		}
	};

	pi.on("session_start", async (_event, ctx) => {
		log("session_start reason:", (_event as any)?.reason);
		stopped = false; // reset on (re)start so resume/new/reload reconnect
		switching = false;
		if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
		try {
			const sm = ctx.sessionManager;
			sessionManager = sm;
			meta = {
				id: sm.getSessionId(),
				name: sm.getSessionName() ?? undefined,
				cwd: sm.getCwd(),
				sessionFile: sm.getSessionFile() ?? undefined,
			};
			try {
				history = sm.getBranch();
			} catch {
				history = [];
			}
			log("session meta id:", (meta as any).id);
			connect();
		} catch (e) {
			log("session_start handler failed:", String(e));
		}
	});

	for (const name of FORWARDED_EVENTS) {
		pi.on(name as any, async (event: unknown) => {
			if (!meta) return;
			send({ type: "event", sessionID: (meta as any).id, event });
		});
	}

	pi.on("session_shutdown" as any, async (_event: any) => {
		const reason = _event?.reason;
		log("session_shutdown reason:", reason);
		// Only a real quit permanently stops us; resume/new/reload/fork will
		// fire session_start again and must reconnect.
		if (reason === "quit") stopped = true;
		else switching = true; // suppress auto-reconnect until next session_start
		if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
		try {
			ws?.close();
		} catch {}
		ws = null;
	});
}