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
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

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
	if (!token) return; // not configured → inert

	let ws: WebSocket | null = null;
	let meta: Record<string, unknown> | null = null;
	let history: unknown[] = [];
	let reconnectDelay = 1000;
	let stopped = false;

	const send = (obj: unknown) => {
		if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(obj));
	};

	const register = () => {
		send({ type: "register", role: "extension", token, session: meta, history, status: "idle" });
	};

	const connect = () => {
		if (stopped) return;
		try {
			ws = new WebSocket(url);
		} catch {
			scheduleReconnect();
			return;
		}
		ws.onopen = () => {
			reconnectDelay = 1000;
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
		ws.onclose = () => scheduleReconnect();
		ws.onerror = () => {
			try {
				ws?.close();
			} catch {}
		};
	};

	const scheduleReconnect = () => {
		if (stopped) return;
		setTimeout(connect, reconnectDelay);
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
		}
	};

	pi.on("session_start", async (_event, ctx) => {
		const sm = ctx.sessionManager;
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
		connect();
	});

	for (const name of FORWARDED_EVENTS) {
		pi.on(name as any, async (event: unknown) => {
			if (!meta) return;
			send({ type: "event", sessionID: (meta as any).id, event });
		});
	}

	pi.on("session_shutdown" as any, async () => {
		stopped = true;
		try {
			ws?.close();
		} catch {}
	});
}